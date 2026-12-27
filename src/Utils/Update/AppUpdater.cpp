#include "AppUpdater.h"

#include "OpenSteamToolBuildInfo.h"
#include "OSTPlatform/include/DynamicLibrary.h"
#include "OSTPlatform/include/Hash.h"
#include "OSTPlatform/include/Process.h"
#include "Utils/Logging/Log.h"
#include "Utils/SteamMetadata/Mirror.h"

#include <toml++/toml.hpp>

#include <windows.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <optional>
#include <string>
#include <string_view>
#include <system_error>

namespace AppUpdater {

namespace {
    // Bounds for a sane framework DLL payload — guards against a truncated or hostile
    // response being written to disk. Neko.dll is ~1 MB.
    constexpr size_t kMinDllBytes = 200 * 1024;
    constexpr size_t kMaxDllBytes = 8 * 1024 * 1024;

    constexpr const char* kPointerPath = "neko/latest.toml";

    // Exported so the compiler keeps the identity in every published Neko DLL.
    constexpr std::string_view kBuildIdentity = "Neko.Update.Format.1";

    bool IsNekoDll(std::string_view body)
    {
        if (body.size() < sizeof(IMAGE_NT_HEADERS64)) return false;
        IMAGE_DOS_HEADER dos{};
        std::memcpy(&dos, body.data(), sizeof(dos));
        if (dos.e_magic != IMAGE_DOS_SIGNATURE || dos.e_lfanew < 0) return false;
        const size_t peOffset = static_cast<size_t>(dos.e_lfanew);
        if (peOffset > body.size() - sizeof(IMAGE_NT_HEADERS64)) return false;
        IMAGE_NT_HEADERS64 pe{};
        std::memcpy(&pe, body.data() + peOffset, sizeof(pe));
        return pe.Signature == IMAGE_NT_SIGNATURE &&
            pe.FileHeader.Machine == IMAGE_FILE_MACHINE_AMD64 &&
            (pe.FileHeader.Characteristics & IMAGE_FILE_DLL) != 0 &&
            pe.OptionalHeader.Magic == IMAGE_NT_OPTIONAL_HDR64_MAGIC &&
            body.find(kBuildIdentity) != std::string_view::npos &&
            body.find("\\Neko.dll") != std::string_view::npos &&
            body.find("\\Neko.toml") != std::string_view::npos;
    }

    bool EqualsIgnoreCase(std::string_view a, std::string_view b)
    {
        if (a.size() != b.size()) return false;
        for (size_t i = 0; i < a.size(); ++i) {
            if (std::tolower(static_cast<unsigned char>(a[i])) !=
                std::tolower(static_cast<unsigned char>(b[i])))
                return false;
        }
        return true;
    }

    std::string EscapeForPowerShellSingleQuoted(std::string s)
    {
        // Inside a PowerShell single-quoted string, ' is escaped by doubling it.
        for (size_t p = s.find('\''); p != std::string::npos; p = s.find('\'', p + 2))
            s.insert(p, 1, '\'');
        return s;
    }
} // namespace

extern "C" __declspec(dllexport) const char* NekoUpdateIdentity()
{
    return kBuildIdentity.data();
}

CheckResult Check()
{
    CheckResult r;
    r.oldVersion = OPENSTEAMTOOL_VERSION;

    std::optional<std::string> body = Mirror::Fetch(kPointerPath);
    if (!body) {
        LOG_WARN("AppUpdater: {} unavailable from all mirrors", kPointerPath);
        return r;
    }

    toml::table tbl;
    try {
        tbl = toml::parse(*body);
    } catch (const toml::parse_error& e) {
        LOG_WARN("AppUpdater: latest.toml parse error: {}", e.description());
        return r;
    }

    const auto version = tbl["version"].value<std::string>();
    const auto path    = tbl["path"].value<std::string>();
    const auto sha     = tbl["sha256"].value<std::string>();
    if (tbl["product"].value_or(std::string{}) != "Neko" ||
        tbl["format"].value_or<int64_t>(0) != 1 || !path ||
        !path->starts_with("neko/") || !path->ends_with("/Neko.dll") ||
        path->find("..") != std::string::npos || path->find('\\') != std::string::npos) {
        LOG_WARN("AppUpdater: update is not a supported Neko release");
        return r;
    }
    if (!version || !path || !sha || version->empty() || path->empty() || sha->empty()) {
        LOG_WARN("AppUpdater: latest.toml missing version/path/sha256");
        return r;
    }

    if (version->size() > 128 || version->find("..") != std::string::npos ||
        !std::isalnum(static_cast<unsigned char>(version->front())) ||
        !std::all_of(version->begin(), version->end(), [](unsigned char c) {
            return std::isalnum(c) || c == '.' || c == '_' || c == '-';
        }) || *path != "neko/" + *version + "/Neko.dll" || sha->size() != 64 ||
        !std::all_of(sha->begin(), sha->end(), [](unsigned char c) { return std::isxdigit(c); })) {
        LOG_WARN("AppUpdater: invalid version/path/hash in update pointer");
        return r;
    }

    r.newVersion = *version;
    r.dllRelPath = *path;
    r.sha256     = *sha;

    // latest.toml is authoritative for "newest"; build tags are not semver, so any
    // difference from the running version means there is something new to stage.
    if (r.newVersion == r.oldVersion) {
        LOG_INFO("AppUpdater: up to date (version {})", r.oldVersion);
        return r;
    }

    LOG_INFO("AppUpdater: update available {} -> {}", r.oldVersion, r.newVersion);
    r.updateAvailable = true;
    return r;
}

bool DownloadAndStage(const CheckResult& result, const std::string& selfDllPath)
{
    std::optional<std::string> download = Mirror::Fetch(result.dllRelPath);
    if (!download) {
        LOG_WARN("AppUpdater: DLL download failed for {}", result.dllRelPath);
        return false;
    }
    const std::string& body = *download;

    if (body.size() < kMinDllBytes || body.size() > kMaxDllBytes) {
        LOG_WARN("AppUpdater: rejected DLL (suspicious size {} bytes)", body.size());
        return false;
    }
    if (body.size() < 2 || body[0] != 'M' || body[1] != 'Z') {
        LOG_WARN("AppUpdater: rejected DLL (missing MZ header)");
        return false;
    }

    const std::string actual = OSTPlatform::Hash::Sha256OfBuffer(body.data(), body.size());
    if (actual.empty() || !EqualsIgnoreCase(actual, result.sha256)) {
        LOG_WARN("AppUpdater: SHA-256 mismatch (expected {}, got {})", result.sha256, actual);
        return false;
    }

    if (!IsNekoDll(body)) {
        LOG_WARN("AppUpdater: rejected DLL without compatible Neko identity and paths");
        return false;
    }

    // Prepare and verify the complete replacement before touching the loaded DLL.
    namespace fs = std::filesystem;
    const fs::path self(selfDllPath);
    fs::path pending = self;
    static std::atomic<unsigned long> sequence{0};
    pending += L".stage." + std::to_wstring(GetCurrentProcessId()) + L"." +
               std::to_wstring(sequence.fetch_add(1));
    struct PendingCleanup {
        fs::path path;
        ~PendingCleanup() { DeleteFileW(path.c_str()); }
    };
    HANDLE output = CreateFileW(pending.c_str(), GENERIC_WRITE, 0, nullptr,
                               CREATE_NEW, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_WRITE_THROUGH, nullptr);
    if (output == INVALID_HANDLE_VALUE) return false;
    PendingCleanup cleanup{pending};
    DWORD written = 0;
    const bool complete = WriteFile(output, body.data(), static_cast<DWORD>(body.size()),
                                    &written, nullptr) && written == body.size() && FlushFileBuffers(output);
    CloseHandle(output);
    if (!complete || !EqualsIgnoreCase(OSTPlatform::Hash::Sha256OfFile(pending), result.sha256)) {
        LOG_WARN("AppUpdater: staged file incomplete; current DLL retained");
        return false;
    }

    fs::path backup = self;
    backup += L".old";
    if (!MoveFileExW(self.c_str(), backup.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        LOG_WARN("AppUpdater: could not preserve current DLL (error={})", GetLastError());
        return false;
    }
    if (!MoveFileExW(pending.c_str(), self.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        if (!MoveFileExW(backup.c_str(), self.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
            LOG_WARN("AppUpdater: restoration incomplete; previous DLL retained in backup");
        return false;
    }

    LOG_INFO("AppUpdater: staged {} ({} bytes); applies on next Steam start",
             selfDllPath, body.size());
    return true;
}

void CleanupStagedBackup(const std::string& selfDllPath)
{
    const std::string backup = selfDllPath + ".old";
    std::error_code ec;
    if (std::filesystem::exists(backup, ec) && DeleteFileA(backup.c_str()))
        LOG_INFO("AppUpdater: removed stale backup {}", backup);
}

void RestartSteam()
{
    const std::filesystem::path steamExe = OSTPlatform::DynamicLibrary::GetMainExecutablePath();
    if (steamExe.empty()) {
        LOG_WARN("AppUpdater: steam.exe path unknown; cannot auto-restart");
        return;
    }

    const std::string exe = EscapeForPowerShellSingleQuoted(steamExe.string());
    // Detached, hidden PowerShell: graceful -shutdown, wait for every steam process to
    // exit (covers steamwebhelper), then relaunch.
    const std::string command =
        "powershell -NoProfile -WindowStyle Hidden -Command "
        "\"& '" + exe + "' -shutdown; "
        "Wait-Process -Name steam -Timeout 30 -ErrorAction SilentlyContinue; "
        "Start-Process '" + exe + "'\"";

    if (OSTPlatform::Process::LaunchDetachedHidden(command))
        LOG_INFO("AppUpdater: restart helper launched");
    else
        LOG_WARN("AppUpdater: restart helper failed to launch; "
                 "update applies on next manual Steam start");
}

} // namespace AppUpdater
