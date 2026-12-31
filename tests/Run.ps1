# Run every suite in a fresh Windows PowerShell process. Never run the privileged host.
#Requires -Version 5.1
param([switch]$DecodeQr, [switch]$SkipLayout)
$ErrorActionPreference = 'Stop'
$base = Split-Path -Parent $PSScriptRoot
$shell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
foreach ($path in @((Join-Path $base 'win'), $PSScriptRoot)) {
    foreach ($file in Get-ChildItem -LiteralPath $path -Filter '*.ps1' -File) {
        $tokens = $null
        $errors = $null
        $null = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
        if ($errors.Count) { throw ($file.Name + ': ' + $errors[0].Message) }
    }
}
foreach ($name in 'Settings','RasBroadband','Upstream','WifiRadio','Wireless','Preflight','Diagnostics','Publisher','Dhcp','NetAux','NetworkState','Recovery','RecoveryRules','Session','Launcher','WifiQr') {
    $extra = @()
    if ($name -eq 'WifiQr' -and !$DecodeQr) { $extra = @('-SkipDecode') }
    & $shell -NoLogo -NoProfile -NonInteractive -STA -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "Test-$name.ps1") @extra
    if ($LASTEXITCODE -ne 0) { throw "$name failed." }
}
if ($SkipLayout) { Write-Output 'Skipped WPF layout check (-SkipLayout).' } else {
    & $shell -NoLogo -NoProfile -NonInteractive -STA -ExecutionPolicy Bypass -File (Join-Path $base 'win\Hotspot.ps1') -CheckLayout
    if ($LASTEXITCODE -ne 0) { throw 'Hotspot UI check failed.' }
}
Write-Output 'All checks passed. No hotspot was started.'
