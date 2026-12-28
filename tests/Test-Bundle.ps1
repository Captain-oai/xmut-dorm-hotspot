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

# Reject a mismatched candidate before creating files or invoking the compiler.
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
        $count = if ($kind -eq 'Windows') { 29 } else { 64 }
        if ($archive.Entries.Count -ne $count -or !$archive.GetEntry($exe)) { throw "Unexpected layout: $file" }
        $required = @('LICENSE','Hotspot.cmd','win/Hotspot.cmd','win/Hotspot.ps1','win/PanelInstance.ps1','win/Hotspot.xaml','win/Preflight.ps1')
        if ($kind -eq 'Source') {
            $required += 'win/Launcher.cs','.github/workflows/tests.yml','.github/ISSUE_TEMPLATE/bug_report.md','.github/PULL_REQUEST_TEMPLATE.md'
        }
        foreach ($path in $required) {
            if (!$archive.GetEntry("PPPoE-Hotspot/$path")) { throw "Missing entry: $path" }
        }
        $seen = @{}
        foreach ($entry in $archive.Entries) {
            $name = $entry.FullName
            if ($seen.ContainsKey($name)) { throw "Duplicate entry: $name" }
            $seen[$name] = $true
            if ($name -ceq $exe) {
                Assert-BundleHash $entry $launcher
            } elseif ($name -cmatch '\APPPoE-Hotspot/([a-zA-Z0-9_./-]+)\z' -and !$name.Contains('..') -and !$name.Contains('//')) {
                Assert-BundleHash $entry (Join-Path $root $Matches[1])
            } else { throw "Unexpected entry: $name" }
        }
    } finally { $archive.Dispose() }
}
Write-Output "Bundle checks passed ($Tag, SHA256, freshly built launcher, original LICENSE and all archive entries)."
