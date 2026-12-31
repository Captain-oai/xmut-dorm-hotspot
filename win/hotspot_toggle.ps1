#requires -Version 5.1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')
$before = Get-HotspotSession
if (!$before -or $before.Phase -in @('Stopped','Error')) {
    & (Join-Path $PSScriptRoot 'hotspot_launch.ps1')
    exit $LASTEXITCODE
}
if ($before.RecoverOnly) { Write-Warning $before.Message; exit 3 }
Request-HotspotStop -ExpectedSession $before.Session
for ($i=0; $i -lt 60; $i++) {
    Start-Sleep -Milliseconds 500
    $state = Get-HotspotSession
    if (!$state) { continue }
    if ($state.Session -isnot [string] -or $state.Session -cne $before.Session) {
        Write-Warning '共享会话已变化，请打开 XMUT-hotspot.exe 核对状态。'
        exit 3
    }
    if ($state.Phase -eq 'Error') { throw $state.Message }
    if ($state.Phase -eq 'Stopped') { Write-Output $state.Message; exit 0 }
}
Write-Warning '尚未确认已停止，请打开 XMUT-hotspot.exe 查看状态。'
exit 2
