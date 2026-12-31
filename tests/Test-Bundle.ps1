#requires -Version 5.1
# Verify on-disk artifacts independently of the packaging script and its buffers.
param(
    [Parameter(Mandatory)][string]$OutputDirectory,
    [ValidateNotNullOrEmpty()][string]$Tag
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$root = Split-Path -Parent $PSScriptRoot
$launcher = Join-Path $OutputDirectory 'pppoe-hotspot/XMUT-hotspot.exe'
$info = (Get-Item -LiteralPath $launcher).VersionInfo
if (!$Tag) { $Tag = 'v' + $info.ProductVersion }
if ($Tag -cnotmatch '\Av([0-9]+\.[0-9]+\.[0-9]+)(?:-rc\.[1-9][0-9]*)?\z' -or
    $info.ProductVersion -cne $Matches[1] -or $info.FileVersion -cne ($Matches[1] + '.0')) {
    throw "Launcher version does not match $Tag"
}
$panel = [IO.File]::ReadAllText((Join-Path $root 'win/Hotspot.xaml'))
$productTag = 'v' + $info.ProductVersion
if (!$panel.Contains('PPPoE Hotspot ' + $productTag + '"')) { throw 'Panel version mismatch' }

# Reject an invalid release tag before creating files or invoking the compiler.
$probe = Join-Path $OutputDirectory ([Guid]::NewGuid().ToString('N'))
foreach ($bad in 'v0.0.0-invalid','v0.0.0-rc.1',"$productTag-rc.0","$productTag-rc.01","$productTag-rc.1.extra","$productTag-RC.1") {
    foreach ($script in 'Build-StudentBundle.ps1','Build-Launcher.ps1') {
        try {
            & (Join-Path $root $script) $probe -Tag $bad
            throw "$script accepted $bad"
        } catch {
            if ($_.Exception.Message -notlike 'Tag mismatch:*') { throw }
        }
        if (Test-Path -LiteralPath $probe) { throw 'Tag mismatch created output' }
    }
}

function Assert-BundleHash($Entry, [string]$ExpectedPath) {
    $stream = $entry.Open()
    try { $hash = (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash }
    finally { $stream.Dispose() }
    if ($hash -cne (Get-FileHash -LiteralPath $ExpectedPath -Algorithm SHA256).Hash) {
        throw "SHA256 mismatch: $($Entry.FullName)"
    }
}

# Keep an independent allowlist. A valid checkout file in the wrong ZIP must
# fail even when the entry count and SHA256SUMS.txt have been made consistent.
$studentFiles = @(
    'Hotspot.cmd','LICENSE','README.en.md','README.md',
    'docs/client-android.md','docs/client-ios.md','docs/logo.svg','docs/cover.svg','docs/download.svg','docs/performance.md','docs/window.png',
    'win/Activate-Hotspot.ps1','win/Common.ps1','win/DhcpSrv.cs','win/Diagnostics.ps1',
    'win/Hotspot.cmd','win/Hotspot.ps1','win/Hotspot.xaml','win/NetAux.cs',
    'win/NetworkState.ps1','win/PanelInstance.ps1','win/Preflight.ps1','win/RasBroadband.cs',
    'win/Recovery.ps1','win/RecoveryRules.ps1','win/Upstream.ps1','win/WifiQr.cs',
    'win/WifiRadio.cs','win/Wireless.ps1','win/hotspot_launch.ps1','win/hotspot_toggle.ps1'
)
$sourceOnly = @(
    '.gitattributes','.gitignore','.github/ISSUE_TEMPLATE/bug_report.md',
    '.github/ISSUE_TEMPLATE/feature_request.md','.github/PULL_REQUEST_TEMPLATE.md','.github/workflows/tests.yml',
    'Build-Launcher.ps1','Build-StudentBundle.ps1','CHANGELOG.md','CONTRIBUTING.md','MAINTAINERS.md','SECURITY.md',
    'docs/logo.ico','docs/social-preview.png','win/Launcher.cs',
    'tests/Get-Compatibility.ps1','tests/Run.ps1','tests/Test-Bundle.ps1','tests/Test-Dhcp.ps1',
    'tests/Test-Diagnostics.ps1','tests/Test-Launcher.ps1','tests/Test-NetAux.ps1','tests/Test-NetworkState.ps1',
    'tests/Test-PanelLaunch.ps1','tests/Test-Preflight.ps1','tests/Test-Publisher.ps1','tests/Test-RasBroadband.ps1',
    'tests/Test-Recovery.ps1','tests/Test-RecoveryRules.ps1','tests/Test-Session.ps1','tests/Test-Settings.ps1',
    'tests/Test-Upstream.ps1','tests/Test-WfdHardware.ps1','tests/Test-WifiQr.ps1','tests/Test-WifiRadio.ps1','tests/Test-Wireless.ps1'
)

$sums = @(Get-Content -LiteralPath (Join-Path $OutputDirectory 'SHA256SUMS.txt') -Encoding ASCII)
if ($sums.Count -ne 2) { throw 'Wrong number of ZIP hashes' }
foreach ($kind in 'Windows','Source') {
    $file = "PPPoE-Hotspot-$kind.zip"
    $path = (Get-Item -LiteralPath (Join-Path $OutputDirectory $file)).FullName
    $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
    if ($sums -cnotcontains "$hash  $file") { throw "ZIP hash mismatch: $file" }
    $archive = [IO.Compression.ZipFile]::OpenRead($path)
    try {
        $exe = if ($kind -eq 'Windows') { 'XMUT-hotspot.exe' } else { 'PPPoE-Hotspot/XMUT-hotspot.exe' }
        $count = if ($kind -eq 'Windows') { 32 } else { 68 }
        $required = $studentFiles
        if ($kind -eq 'Source') { $required += $sourceOnly }
        $expected = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
        $expected.Add($exe, $launcher)
        foreach ($relative in $required) {
            $expected.Add("PPPoE-Hotspot/$relative", (Join-Path $root $relative))
        }
        if ($expected.Count -ne $count -or $archive.Entries.Count -ne $count) { throw "Unexpected layout: $file" }
        foreach ($entry in $archive.Entries) {
            $name = $entry.FullName
            if (!$expected.ContainsKey($name)) { throw "Unexpected or duplicate entry: $name" }
            Assert-BundleHash $entry $expected[$name]
            [void]$expected.Remove($name)
        }
        if ($expected.Count) { throw "Missing entries: $($expected.Keys -join ', ')" }
    } finally { $archive.Dispose() }
}
Write-Output "Bundle checks passed ($Tag, SHA256, freshly built launcher, original LICENSE and all archive entries)."
