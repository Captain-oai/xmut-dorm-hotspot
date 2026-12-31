#requires -Version 5.1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')
. (Join-Path $PSScriptRoot 'Diagnostics.ps1')

# Observe only our request or the existing session. Stopping can precede
# a startup error. Never send a stop signal merely because polling timed out.
function Wait-HotspotLaunch($Before, [string]$RequestId) {
    $session = ''
    if (!$RequestId) {
        $session = $Before.Session
        $RequestId = $Before.RequestId
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    for ($i=0; $i -lt 90 -and $clock.Elapsed.TotalSeconds -lt 45; $i++) {
        Start-Sleep -Milliseconds 500
        $now = Get-HotspotSession
        if (!$now -or (!$session -and $Before -and $now.Session -ceq $Before.Session)) { continue }
        if ($now.RecoverOnly -or $now.Session -isnot [string] -or $now.Session -cnotmatch '\A[a-f0-9]{32}\z' -or
            ($session -and $now.Session -cne $session) -or
            ($RequestId -and ($now.RequestId -isnot [string] -or $now.RequestId -cne $RequestId))) {
            return @{Code=3; Message='共享会话已变化，请打开 XMUT-hotspot.exe 核对状态。'}
        }
        $session = $now.Session
        switch -Exact ($now.Phase) {
            'Running' {
                if ((Test-HotspotHeartbeat $now.Time) -and (Get-HotspotHostPresence) -eq 'Present') {
                    return @{Code=0; Message=$now.Message}
                }
            }
            'Error'   { return @{Code=1; Message=$now.Message} }
            'Stopped' { return @{Code=4; Message=$now.Message} }
        }
    }
    return @{Code=2; Message='尚未确认热点就绪，请打开 XMUT-hotspot.exe 查看状态。'}
}

$before = Get-HotspotSession
$requestId = ''
if (!$before -or $before.Phase -in 'Error','Stopped') {
    if (!(Test-Path -LiteralPath (Join-Path $script:AppHome 'config.json'))) {
        Write-Output '首次使用，请在打开的窗口设置热点名称和密码。'
        & (Join-Path $PSScriptRoot 'Hotspot.ps1')
        exit 0
    }
    $requestId = [guid]::NewGuid().ToString('N')
    Start-HotspotHost -RequestId $requestId
}
$result = Wait-HotspotLaunch $before $requestId
if ($result.Code) { Write-Warning $result.Message } else { Write-Output $result.Message }
exit $result.Code
