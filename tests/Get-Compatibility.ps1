#requires -Version 5.1
# Local inventory for compatibility testing. No network changes, identifiers,
# network names, paths, configuration files or event log data are collected.
param([string]$WindowsZip)
$ErrorActionPreference = 'Stop'
$version = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name CurrentBuild,UBR
$arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$sha = if ($WindowsZip) { (Get-FileHash -Algorithm SHA256 -LiteralPath $WindowsZip).Hash } else { '未提供 Windows ZIP' }
$adapters = @(Get-NetAdapter -Physical -IncludeHidden -ErrorAction Stop | Where-Object {
    $_.InterfaceType -eq 71 -or $_.NdisPhysicalMedium -in 1,9
} | ForEach-Object {
    # The driver supplies DriverDescription. Do not fall back to user-editable aliases.
    [pscustomobject]@{Model=[string]$_.DriverDescription; Version=[string]$_.DriverVersion}
})
if (!$adapters.Count) { $adapters = @([pscustomobject]@{Model='未识别';Version='未知'}) }
foreach ($item in $adapters) {
    [pscustomobject]@{
        WindowsBuild = "$($version.CurrentBuild).$($version.UBR)"
        Architecture = $arch
        WirelessModel = $item.Model
        DriverVersion = $item.Version
        WindowsZipSHA256 = $sha
        HotspotTest = '未测试'
    }
}
