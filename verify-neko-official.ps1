param(
    [Parameter(Mandatory)][string]$BuildDirectory,
    [Parameter(Mandatory)][string]$Version
)

$ErrorActionPreference = 'Stop'
$files = @('Neko.dll', 'dwmapi.dll', 'xinput1_4.dll')
$results = @()
foreach ($name in $files) {
    $path = Join-Path $BuildDirectory $name
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing $name" }
    $bytes = [IO.File]::ReadAllBytes($path)
    if ($bytes.Length -lt 65536) { throw "$name is unexpectedly small" }
    if ($bytes[0] -ne 0x4d -or $bytes[1] -ne 0x5a) { throw "$name has no MZ header" }
    $pe = [BitConverter]::ToInt32($bytes, 0x3c)
    if ($pe -lt 0 -or $pe + 24 -ge $bytes.Length -or
        [BitConverter]::ToUInt32($bytes, $pe) -ne 0x4550) { throw "$name has no PE header" }
    $machine = [BitConverter]::ToUInt16($bytes, $pe + 4)
    $characteristics = [BitConverter]::ToUInt16($bytes, $pe + 22)
    if ($machine -ne 0x8664 -or ($characteristics -band 0x2000) -eq 0) {
        throw "$name is not an x64 DLL"
    }
    $text = [Text.Encoding]::Latin1.GetString($bytes)
    if ($text.Contains('OpenSteamTool.dll')) {
        throw "$name references the upstream DLL name"
    }
    if ($name -eq 'dwmapi.dll') {
        if (!$text.Contains('DwmSetWindowAttribute') -or !$text.Contains('dwmapi.dll')) {
            throw 'dwmapi.dll lacks the Windows DWM proxy entry points'
        }
    } elseif (!$text.Contains('Neko.dll')) {
        throw "$name does not load Neko.dll"
    }
    if ($name -eq 'Neko.dll' -and
        (!$text.Contains('Neko.Update.Format.1') -or !$text.Contains('\Neko.toml') -or
         !$text.Contains($Version))) {
        throw 'Neko.dll lacks its update identity, configuration path or release version'
    }
    $results += [pscustomobject]@{
        name = $name
        bytes = $bytes.Length
        sha256 = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLower()
    }
}
if (Test-Path -LiteralPath (Join-Path $BuildDirectory 'OpenSteamTool.dll')) {
    throw 'An upstream-named DLL is present in the release build'
}
$results | ConvertTo-Json -Depth 3
