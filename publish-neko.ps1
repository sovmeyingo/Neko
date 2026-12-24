param([switch]$Force, [switch]$DryRun, [string]$DepsDirectory)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$root = $PSScriptRoot
Set-Location -LiteralPath $root
$repository = $env:GITHUB_REPOSITORY
if ($repository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -and !$DryRun) {
    throw 'GITHUB_REPOSITORY must identify the Neko repository.'
}
if ($DryRun -and $repository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
    $repository = 'sovmeyingo/Neko'
}
if (!$DepsDirectory) { $DepsDirectory = Join-Path $root '.deps' }

function Invoke-Native {
    param([string]$Program, [Parameter(ValueFromRemainingArguments)][string[]]$Arguments)
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Program failed with exit code $LASTEXITCODE" }
}

$headers = @{ 'User-Agent' = 'Neko-release-builder' }
$upstream = Invoke-RestMethod 'https://api.github.com/repos/OpenSteam001/OpenSteamTool/releases/latest' -Headers $headers
$upstreamVersion = $upstream.tag_name
if ($upstreamVersion -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { throw 'Invalid upstream release tag.' }
$patchHash = (Get-FileHash -LiteralPath (Join-Path $root 'neko.patch') -Algorithm SHA256).Hash
$builderHash = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash
$revisionBytes = [Text.Encoding]::UTF8.GetBytes($patchHash + $builderHash)
$revision = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($revisionBytes)).ToLower().Substring(0, 12)
$version = "$upstreamVersion-neko.$revision"

if (!$Force -and !$DryRun) {
    try {
        $published = Invoke-WebRequest "https://raw.githubusercontent.com/$repository/updates/neko/latest.toml" -Headers $headers
        if ($published.Content.Contains('version = "' + $version + '"')) {
            Write-Output "Neko is current: $version"
            exit 0
        }
    } catch {
        if ($_.Exception.Response.StatusCode.value__ -ne 404) { throw }
    }
}

$workName = if ($DryRun) { '_neko-work-dryrun-' + (Get-Date -Format 'yyyyMMdd-HHmmss') } else { '_neko-work' }
$work = Join-Path $root $workName
if (Test-Path -LiteralPath $work) { throw 'Build workspace already exists. Use a fresh checkout.' }
New-Item -ItemType Directory -Path $work | Out-Null
$source = Join-Path $work 'source'
Invoke-Native git @('clone', '--depth', '1', '--branch', $upstreamVersion,
    'https://github.com/OpenSteam001/OpenSteamTool.git', $source)
$upstreamCommit = (& git -C $source rev-parse HEAD).Trim()
# Fail closed when an upstream change conflicts with the reviewed Neko patch.
# The upstream repository has inconsistent CRLF attributes, hence the whitespace flag.
Invoke-Native git @('-C', $source, 'apply', '--check', '--ignore-whitespace', (Join-Path $root 'neko.patch'))
Invoke-Native git @('-C', $source, 'apply', '--ignore-whitespace', (Join-Path $root 'neko.patch'))
$build = Join-Path $work 'build'
$generatorArgs = if (Get-Command ninja -ErrorAction SilentlyContinue) {
    @('-G', 'Ninja Multi-Config')
} else {
    @('-G', 'Visual Studio 17 2022', '-A', 'x64')
}
$cmakeArgs = @('-S', (Join-Path $source 'src'), '-B', $build) + $generatorArgs + @(
    "-DOPENSTEAMTOOL_VERSION=$version", "-DNEKO_UPDATE_REPOSITORY=$repository",
    "-DOST_DEPS_DIR=$DepsDirectory")
Invoke-Native cmake @cmakeArgs
Invoke-Native cmake @('--build', $build, '--config', 'Release', '--parallel', '4',
    '--target', 'OpenSteamTool', 'dwmapi', 'xinput1_4')

$tests = Join-Path $work 'tests'
New-Item -ItemType Directory -Path $tests | Out-Null
Invoke-Native pwsh @('-NoProfile', '-File', (Join-Path $root 'verify-neko-official.ps1'),
    '-BuildDirectory', (Join-Path $build 'Release'), '-Version', $version)

$package = Join-Path $work 'Neko'
New-Item -ItemType Directory -Path $package | Out-Null
foreach ($name in @('Neko.dll', 'dwmapi.dll', 'xinput1_4.dll')) {
    Copy-Item -LiteralPath "$build/Release/$name" -Destination (Join-Path $package $name)
}
foreach ($name in @('Neko.example.toml', 'LICENSE', 'NEKO.md')) {
    Copy-Item -LiteralPath (Join-Path $source $name) -Destination (Join-Path $package $name)
}
Copy-Item -LiteralPath (Join-Path $source 'NEKO.md') -Destination (Join-Path $package 'README.md')
Copy-Item -LiteralPath (Join-Path $source 'README.md') -Destination (Join-Path $package 'UPSTREAM-README.md')
Copy-Item -LiteralPath (Join-Path $package 'Neko.example.toml') -Destination (Join-Path $package 'Neko.toml')
$archive = Join-Path $work "Neko-$version.zip"
Compress-Archive -Path "$package/*" -DestinationPath $archive
$sourceArchive = Join-Path $work "Neko-$version-source.zip"
$sourceFiles = @(Get-ChildItem -LiteralPath $source -Force | Where-Object Name -ne '.git')
Compress-Archive -LiteralPath $sourceFiles.FullName -DestinationPath $sourceArchive
if ($DryRun) {
    Write-Output "PASS dry run: built and verified $version from $upstreamCommit"
    Write-Output "Package: $archive"
    Write-Output "Source: $sourceArchive"
    exit 0
}

# Keep main's published source aligned with the tested binary, removing old-only files.
Invoke-Native git @('rm', '-r', '--', 'src')
Copy-Item -Path "$source/src/*" -Destination (Join-Path $root 'src') -Recurse -Force
foreach ($name in @('Neko.example.toml', 'NEKO.md', 'README.md', 'README_ES.md', 'README_ZH.md', 'LICENSE')) {
    Copy-Item -LiteralPath (Join-Path $source $name) -Destination (Join-Path $root $name) -Force
}
Invoke-Native git @('config', 'user.name', 'Neko release builder')
Invoke-Native git @('config', 'user.email', '41898282+github-actions[bot]@users.noreply.github.com')
Invoke-Native git @('add', '--', 'src', 'README.md', 'README_ES.md', 'README_ZH.md', 'Neko.example.toml', 'NEKO.md', 'LICENSE')
Invoke-Native git @('rm', '--ignore-unmatch', '--', 'opensteamtool.example.toml')
& git diff --cached --quiet
if ($LASTEXITCODE -eq 1) {
    Invoke-Native git @('commit', '-m', "Build Neko from upstream $upstreamVersion ($upstreamCommit)")
    Invoke-Native git @('push', 'origin', 'HEAD:main')
} elseif ($LASTEXITCODE -ne 0) { throw 'Could not inspect source changes.' }

$notes = Join-Path $work 'release-notes.md'
@"
Neko $version

Built from OpenSteam001/OpenSteamTool $upstreamVersion, commit $upstreamCommit.
Neko branding and update checks were applied and verified before publication.
The source archive includes the corresponding modified source and upstream GPL license.
"@ | Set-Content -LiteralPath $notes -Encoding utf8
& gh release view $version --repo $repository *> $null
if ($LASTEXITCODE -eq 0) {
    Invoke-Native gh @('release', 'upload', $version, $archive, $sourceArchive, '--clobber', '--repo', $repository)
} else {
    $target = (& git rev-parse HEAD).Trim()
    Invoke-Native gh @('release', 'create', $version, $archive, $sourceArchive, '--repo', $repository,
        '--target', $target, '--title', "Neko $version", '--notes-file', $notes)
}

# Publish the version pointer only after a branded build, tests and release succeed.
$publish = Join-Path $work 'publish'
& git ls-remote --exit-code origin refs/heads/updates *> $null
if ($LASTEXITCODE -eq 0) {
    Invoke-Native git @('fetch', 'origin', 'updates')
    Invoke-Native git @('worktree', 'add', '--detach', $publish, 'FETCH_HEAD')
} else {
    Invoke-Native git @('worktree', 'add', '--detach', $publish, 'HEAD')
    Invoke-Native git @('-C', $publish, 'switch', '--orphan', 'updates')
}
$releaseDirectory = Join-Path $publish "neko/$version"
New-Item -ItemType Directory -Path $releaseDirectory -Force | Out-Null
$runtimeFiles = @()
foreach ($name in @('Neko.dll', 'dwmapi.dll', 'xinput1_4.dll', 'Neko.toml', 'Neko.example.toml', 'LICENSE')) {
    $file = Join-Path $package $name
    Copy-Item -LiteralPath $file -Destination (Join-Path $releaseDirectory $name)
    $runtimeFiles += [ordered]@{
        name = $name
        bytes = (Get-Item -LiteralPath $file).Length
        sha256 = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLower()
    }
}
[ordered]@{ product = 'Neko'; version = $version; files = $runtimeFiles } |
    ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $releaseDirectory 'runtime-files.json') -Encoding utf8
$hash = (Get-FileHash -LiteralPath "$build/Release/Neko.dll" -Algorithm SHA256).Hash.ToLower()
@"
product = "Neko"
format = 1
version = "$version"
path = "neko/$version/Neko.dll"
sha256 = "$hash"
upstream_version = "$upstreamVersion"
upstream_commit = "$upstreamCommit"
"@ | Set-Content -LiteralPath (Join-Path $publish 'neko/latest.toml') -Encoding utf8
Invoke-Native git @('-C', $publish, 'add', '--', 'neko')
Invoke-Native git @('-C', $publish, 'commit', '-m', "Publish Neko $version")
Invoke-Native git @('-C', $publish, 'push', 'origin', 'HEAD:updates')
try {
    Invoke-WebRequest "https://purge.jsdelivr.net/gh/${repository}@updates/neko/latest.toml" -TimeoutSec 15 | Out-Null
} catch {
    Write-Warning "CDN pointer purge failed: $_"
}
Write-Output "Published Neko $version"
