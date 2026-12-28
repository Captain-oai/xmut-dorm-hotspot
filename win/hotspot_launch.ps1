#requires -Version 5.1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')
$before = Get-HotspotSession
if ($before -and $before.Phase -notin @('Error','Stopped')) { Write-Output $before.Message; return }
if (!(Test-Path -LiteralPath (Join-Path $script:AppHome 'config.json'))) {
    Write-Output '首次使用，请在打开的窗口设置热点名称和密码。'
    & (Join-Path $PSScriptRoot 'Hotspot.ps1')
    return
}
Start-HotspotHost
for ($i=0; $i -lt 90; $i++) {
    Start-Sleep -Milliseconds 500
    $now = Get-HotspotSession
    if (!$now -or $now.Session -eq $before.Session) { continue }
    if ($now.Phase -eq 'Error') { throw $now.Message }
    if ($now.Phase -ne 'Starting') { Write-Output $now.Message; return }
}
Write-Warning '尚未确认热点就绪，请打开 XMUT-hotspot.exe 查看状态。'
