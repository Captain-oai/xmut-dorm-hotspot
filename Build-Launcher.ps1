#requires -Version 5.1
# Rebuild XMUT-hotspot.exe from win\Launcher.cs and docs\logo.ico.
param(
    [string]$OutputPath = (Join-Path $PSScriptRoot 'XMUT-hotspot.exe'),
    [ValidateNotNullOrEmpty()][string]$Tag
)
$ErrorActionPreference = 'Stop'

$csc = @(
    (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'),
    (Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $csc) { throw 'csc.exe not found. .NET Framework 4.x is required.' }

$source = Join-Path $PSScriptRoot 'win\Launcher.cs'
$icon = Join-Path $PSScriptRoot 'docs\logo.ico'
foreach ($path in $source, $icon) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing file: $path" }
}

$metadata = [IO.File]::ReadAllText($source)
if ($metadata -cnotmatch 'AssemblyInformationalVersion\("([0-9]+\.[0-9]+\.[0-9]+)"\)') {
    throw 'No launcher product version found.'
}
$version = $Matches[1]
if ($Tag -and ($Tag -creplace '-rc\.[1-9][0-9]*\z', '') -cne "v$version") { throw "Tag mismatch: $Tag vs launcher v$version" }
foreach ($field in 'AssemblyVersion','AssemblyFileVersion') {
    if (!$metadata.Contains($field + '("' + $version + '.0")')) { throw "$field mismatch: expected $version.0" }
}

$OutputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
$outDir = Split-Path -Parent $OutputPath
if (-not (Test-Path -LiteralPath $outDir)) { [void][IO.Directory]::CreateDirectory($outDir) }

$cscArgs = @(
    '/nologo', '/target:winexe', '/platform:anycpu', '/optimize+', '/codepage:65001',
    "/win32icon:$icon", '/r:System.Windows.Forms.dll', "/out:$OutputPath", $source
)
& $csc @cscArgs
if ($LASTEXITCODE -ne 0) { throw "csc failed with exit code $LASTEXITCODE" }

$info = (Get-Item -LiteralPath $OutputPath).VersionInfo
$assembly = [Reflection.AssemblyName]::GetAssemblyName($OutputPath).Version.ToString()
if ($info.FileVersion -cne "$version.0" -or $info.ProductVersion -cne $version -or $assembly -cne "$version.0") {
    throw "Compiled EXE version mismatch: expected v$version"
}
"Built $OutputPath (FileVersion $($info.FileVersion), ProductVersion $($info.ProductVersion))"
