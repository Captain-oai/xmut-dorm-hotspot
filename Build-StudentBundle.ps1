#requires -Version 5.1
# Local export only. Deliberately avoid git archive, history, hidden files and wildcards.
param(
    [string]$OutputDirectory = (Join-Path $PSScriptRoot 'dist'),
    [ValidateNotNullOrEmpty()][string]$Tag
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$base = if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'win/Hotspot.ps1')) { $PSScriptRoot } else { Join-Path $PSScriptRoot 'pppoe-hotspot' }
$OutputDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
$source = Join-Path $OutputDirectory 'pppoe-hotspot'
$zip = Join-Path $OutputDirectory 'PPPoE-Hotspot-Windows.zip'
$sourceZip = Join-Path $OutputDirectory 'PPPoE-Hotspot-Source.zip'
$manifest = Join-Path $OutputDirectory 'SHA256SUMS.txt'
$public = @(
    'XMUT-hotspot.exe','Hotspot.cmd','README.md','README.en.md','LICENSE',
    'win/Hotspot.cmd','win/Hotspot.ps1','win/Hotspot.xaml','win/Common.ps1','win/PanelInstance.ps1','win/Preflight.ps1','win/Diagnostics.ps1',
    'win/Activate-Hotspot.ps1','win/NetworkState.ps1','win/Upstream.ps1',
    'win/Wireless.ps1','win/WifiRadio.cs','win/Recovery.ps1','win/RecoveryRules.ps1',
    'win/DhcpSrv.cs','win/NetAux.cs','win/RasBroadband.cs','win/WifiQr.cs',
    'win/hotspot_launch.ps1','win/hotspot_toggle.ps1',
    'docs/client-android.md','docs/client-ios.md','docs/performance.md',
    'docs/logo.svg','docs/cover.svg','docs/download.svg','docs/window.png'
)
$extra = @(
    'Build-StudentBundle.ps1','Build-Launcher.ps1','MAINTAINERS.md','CONTRIBUTING.md','SECURITY.md','CHANGELOG.md',
    'win/Launcher.cs','docs/logo.ico',
    'docs/social-preview.png','.github/workflows/tests.yml',
    '.github/ISSUE_TEMPLATE/bug_report.md','.github/ISSUE_TEMPLATE/feature_request.md','.github/PULL_REQUEST_TEMPLATE.md',
    'tests/Test-Wireless.ps1','tests/Test-WifiRadio.ps1','tests/Test-WfdHardware.ps1',
    'tests/Test-Recovery.ps1','tests/Test-RecoveryRules.ps1','tests/Test-Launcher.ps1','tests/Test-Bundle.ps1',
    'tests/Test-Preflight.ps1','tests/Test-Diagnostics.ps1','tests/Test-Publisher.ps1','tests/Get-Compatibility.ps1','tests/Test-PanelLaunch.ps1',
    '.gitignore','.gitattributes','tests/Run.ps1','tests/Test-Dhcp.ps1',
    'tests/Test-NetAux.ps1','tests/Test-NetworkState.ps1','tests/Test-RasBroadband.ps1',
    'tests/Test-Settings.ps1','tests/Test-Upstream.ps1','tests/Test-Session.ps1','tests/Test-WifiQr.ps1'
)
$all = @($public + $extra)
if ((Test-Path -LiteralPath $manifest) -or (Test-Path -LiteralPath $zip) -or (Test-Path -LiteralPath $sourceZip) -or (Test-Path -LiteralPath $source)) {
    throw '输出已存在。请指定新的 -OutputDirectory 以保留上次打包的文件。'
}
$title = [IO.File]::ReadAllText((Join-Path $base 'win/Hotspot.xaml'))
if ($title -cnotmatch 'Title="[^"]*PPPoE Hotspot (v[0-9]+\.[0-9]+\.[0-9]+)"') { throw 'Missing panel version' }
$panelTag = $Matches[1]
if (!$Tag) { $Tag = $panelTag }
if (($Tag -creplace '-rc\.[1-9][0-9]*\z', '') -cne $panelTag) { throw "Tag mismatch: $Tag vs panel $panelTag" }
$contents = @{}
$checks = @(
    '(?i)(?:[a-z]:[\\/]+Users[\\/]|[\\/]+home[\\/]|@(?:gmail|qq|outlook)\.com)',
    '(?i)\b(?:[a-f0-9]{2}[:-]){5}[a-f0-9]{2}\b',
    '(?i)(?:gh[pousr]_|github_p[a]t_|-----BEGIN [A-Z ]*PRIVATE KEY|PAS[S]=.{4,})',
    '(?i)\b100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])(?:\.\d+){2}\b'
)
foreach ($file in $all) {
    if ($file -eq 'XMUT-hotspot.exe') { continue } # Never use a prebuilt binary.
    $path = Join-Path $base $file
    if ($file -eq 'Build-StudentBundle.ps1') { $path = $PSCommandPath }
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing file: $file" }
    if ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Unexpected link: $file" }
    $bytes = [IO.File]::ReadAllBytes($path)
    if ($file -notlike '*.png' -and $file -notlike '*.exe' -and $file -notlike '*.ico') {
        $text = [Text.Encoding]::UTF8.GetString($bytes)
        if ($file -in 'README.md','README.en.md','MAINTAINERS.md','CHANGELOG.md') {
            if ($text -cnotmatch '\bv[0-9]+\.[0-9]+\.[0-9]+\b' -or $Matches[0] -cne $panelTag) {
                throw "Version mismatch in $file (expected $panelTag)"
            }
        }
        $scan = $text
        # Only the exact synthetic fixtures and DNS wire data in these two test files.
        if ($file -in @('tests/Test-Dhcp.ps1','Build-StudentBundle.ps1')) {
            $scan = $scan.Replace('02-00-00-00-00-01','').Replace('02-00-00-00-00-02','').Replace('C0-00-02-35-C6-33-64-35','')
        }
        if ($file -in @('tests/Test-NetAux.ps1','Build-StudentBundle.ps1')) { $scan = $scan.Replace('"100.64.0.1"','') }
        foreach ($pattern in $checks) {
            if ($scan -match $pattern) { throw "Check potential private data in $file" }
        }
    }
    $contents[$file] = $bytes
}
$launcher = Join-Path $source 'XMUT-hotspot.exe'
& (Join-Path $base 'Build-Launcher.ps1') -OutputPath $launcher -Tag $Tag
$contents['XMUT-hotspot.exe'] = [IO.File]::ReadAllBytes($launcher)
foreach ($file in $all) {
    if ($file -eq 'XMUT-hotspot.exe') { continue }
    $path = Join-Path $source $file
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    [IO.File]::WriteAllBytes($path, $contents[$file])
}
function Get-EntryName([string]$File, [bool]$LauncherAtRoot) {
    if ($LauncherAtRoot -and $File -eq 'XMUT-hotspot.exe') { return $File }
    return 'PPPoE-Hotspot/' + $File
}
function Write-VerifiedBundle([string]$Path, [string[]]$Files, [switch]$LauncherAtRoot) {
    $rootLauncher = [bool]$LauncherAtRoot
    $archive = [IO.Compression.ZipFile]::Open($Path, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($file in $Files) {
            $entry = $archive.CreateEntry((Get-EntryName $file $rootLauncher))
            $entry.LastWriteTime = [DateTimeOffset]::new(2026,12,28,0,0,0,[TimeSpan]::Zero)
            $stream = $entry.Open()
            try { $stream.Write($contents[$file],0,$contents[$file].Length) } finally { $stream.Dispose() }
        }
    } finally { $archive.Dispose() }
    $archive = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        if ($archive.Entries.Count -ne $Files.Count) { throw 'Wrong ZIP entry count' }
        foreach ($file in $Files) {
            $entry = $archive.GetEntry((Get-EntryName $file $rootLauncher))
            if (!$entry) { throw "File missing from archive: $file" }
            $stream = $entry.Open()
            $mem = [IO.MemoryStream]::new()
            try {
                $stream.CopyTo($mem)
                if ([Convert]::ToBase64String($mem.ToArray()) -cne [Convert]::ToBase64String($contents[$file])) { throw "ZIP data mismatch: $file" }
            } finally { $mem.Dispose(); $stream.Dispose() }
        }
    } finally { $archive.Dispose() }
}
Write-VerifiedBundle $zip $public -LauncherAtRoot
Write-VerifiedBundle $sourceZip $all
$sums = foreach ($item in $zip,$sourceZip) {
    $hash = (Get-FileHash -LiteralPath $item -Algorithm SHA256).Hash
    "$hash  $([IO.Path]::GetFileName($item))"
}

[IO.File]::WriteAllLines($manifest, [string[]]$sums, [Text.Encoding]::ASCII)
"Verified $Tag, $($public.Count) student files and $($all.Count) source files."
"XMUT-hotspot.exe SHA256: $((Get-FileHash -LiteralPath $launcher -Algorithm SHA256).Hash)"
$sums
