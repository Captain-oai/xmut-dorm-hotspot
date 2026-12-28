#requires -Version 5.1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')
$before = Get-HotspotSession
if (!$before -or $before.Phase -in @('Stopped','Error')) {
    & (Join-Path $PSScriptRoot 'hotspot_launch.ps1')
    return
}
Request-HotspotStop
for ($i=0; $i -lt 60; $i++) {
    Start-Sleep -Milliseconds 500
    $state = Get-HotspotSession
    if ($state.Phase -eq 'Error') { throw $state.Message }
    if ($state.Phase -eq 'Stopped') { Write-Output $state.Message; return }
}
Write-Warning '尚未确认已停止，请打开 XMUT-hotspot.exe 查看状态。'
