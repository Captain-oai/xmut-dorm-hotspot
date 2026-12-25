#requires -Version 5.1
# Rebuild XMUT-hotspot.exe from win\Launcher.cs and docs\logo.ico.
param([string]$OutputPath = (Join-Path $PSScriptRoot 'XMUT-hotspot.exe'))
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
"Built $OutputPath (FileVersion $($info.FileVersion), ProductVersion $($info.ProductVersion))"
