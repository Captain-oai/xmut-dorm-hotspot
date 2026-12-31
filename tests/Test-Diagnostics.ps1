#requires -Version 5.1
# Only in-memory evidence, settings and process doubles. No network or WPF.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\win\Diagnostics.ps1')
$script:cases = 0
function Assert-Case([bool]$Condition,[string]$Label) {
    if (!$Condition) { throw "Diagnostic regression: $Label" }
    $script:cases++
}
$session = [Guid]::NewGuid().ToString('N')
$now = [datetime]::UtcNow
$state = @{Session=$session; Phase='Running'; Cycle=1; Step='Monitor'; Time=$now.ToString('o'); Code=''}
$panel = @{Session=$session; Cycle=1; Phase='Running'; Busy=$true; Revision=11}
$live = Get-DiagnosticContext $state Present $panel $now
$result = New-DiagnosticResult $live 2
Assert-Case ($live.Mode -eq 'Active' -and $result.ActionId -eq 'Qr') 'current host only'
Assert-Case (Test-DiagnosticAction $result $live 2) 'current QR'
$missingConfig = $panel.Clone()
$missingConfig.CredentialsUnavailable = $true
$locked = Get-DiagnosticContext $state Present $missingConfig $now
Assert-Case ((New-DiagnosticResult $locked 2).ActionId -eq 'None' -and
    !(Test-DiagnosticAction $result $locked 2)) 'QR disabled while the configuration does not match'
Assert-Case (!(Test-DiagnosticAction $result $live 1)) 'old request'
Assert-Case (!(Test-DiagnosticAction $result $live 2 $result.CapturedAt.AddSeconds(30))) 'expired'
Assert-Case (!(Test-DiagnosticAction $result $live 2 $result.CapturedAt.AddMinutes(-1))) 'clock rollback'
foreach ($field in 'Session','Phase','Cycle','Time','Step') {
    $bad = $state.Clone()
    $bad.Remove($field)
    Assert-Case ((Get-DiagnosticContext $bad Present $panel $now).Mode -eq 'Unknown') "missing $field"
}
foreach ($value in 'bad',$now.ToString('HH:mm:ss'),$now.AddSeconds(-30).ToString('o'),$now.AddSeconds(5).ToString('o')) {
    $bad = $state.Clone()
    $bad.Time = $value
    Assert-Case ((Get-DiagnosticContext $bad Present $panel $now).Mode -eq 'Unknown') 'invalid heartbeat'
}
foreach ($presence in 'Absent','Unknown') {
    Assert-Case ((Get-DiagnosticContext $state $presence $panel $now).Mode -eq 'Unknown') "host $presence"
}
foreach ($changed in 'Session','Phase','Cycle','Busy') {
    $other = $panel.Clone()
    $other[$changed] = $null
    Assert-Case ((Get-DiagnosticContext $state Present $other $now).Mode -eq 'Unknown') "different panel $changed"
}
$panel.Cycle = $state.Cycle = 2
$reconnected = Get-DiagnosticContext $state Present $panel $now
Assert-Case ($reconnected.Mode -eq 'Active' -and !(Test-DiagnosticAction $result $reconnected 2)) 'redial within session'
foreach ($phase in 'Opening','Starting','Stopping','IcsConsent','Waiting','Legacy','Future') {
    $panel.Phase = $state.Phase = $phase
    $state.Step='Reconnect'
    $next = Get-DiagnosticContext $state Present $panel $now
    $item = New-DiagnosticResult $next 3
    $expected = if ($phase -eq 'Waiting') { 'Dial' } else { 'None' }
    Assert-Case ($item.ActionId -eq $expected -and $next.Mode -ne 'Idle') $phase
    Assert-Case (!(Test-DiagnosticAction $result $next 2)) "invalidate QR in $phase"
}
$panel = @{Revision=5; Phase='Stopped'; Busy=$false}
$empty = Get-DiagnosticContext $null Absent $panel
$bad = $state.Clone()
$bad.Phase='Stopped'
$bad.Step='bogus'
Assert-Case ((Get-DiagnosticContext $bad Absent $panel).Mode -eq 'Unknown') 'unknown stopped step'
$bad.Step='Idle'
Assert-Case ((Get-DiagnosticContext $bad Absent $panel).Mode -eq 'Idle') 'completed stop'
Assert-Case ($empty.Mode -eq 'Idle') 'first launch'
foreach ($presence in 'Present','Unknown') {
    Assert-Case ((Get-DiagnosticContext $null $presence $panel).Mode -eq 'Unknown') 'missing state and possible host'
}
$evidence = @{Phase='Available'; ReasonCode='Ready'; Wifi='On'; Broadband='Connected'}
foreach ($reason in 'UplinkIdentity','ProxyPort') {
    $item=New-DiagnosticResult $empty 4 @{Phase='Recheck'; ReasonCode=$reason; Wifi='On'; Broadband='Connected'}
    Assert-Case ($item.ReasonCode -ceq $reason -and $item.ActionId -in 'Advanced','Dial') "preserve advisory $reason"
}
$ready = New-DiagnosticResult $empty 4 $evidence
Assert-Case ($ready.ActionId -eq 'Start' -and (Test-DiagnosticAction $ready $empty 4)) 'only validated startup'
Assert-Case (!(Test-DiagnosticAction $ready $live 4)) 'never stop a subsequent session'
foreach ($flag in 'Pending','StopPending','Legacy','Busy') {
    $other = $panel.Clone()
    $other[$flag] = $true
    $progress = Get-DiagnosticContext $null Absent $other
    Assert-Case ($progress.Mode -ne 'Idle' -and !(Test-DiagnosticAction $ready $progress 4)) "local $flag"
}
# A validated snapshot with no host is advisory only, even if an old preflight
# result would otherwise offer Start or a last-running snapshot contained a QR.
$orphan = @{Session=$session; Phase='Running'; Cycle=1; Step='Monitor'; Time=$now.AddDays(-1).ToString('o')}
$blocked = Get-DiagnosticContext $orphan Absent $panel $now
$hint = New-DiagnosticResult $blocked 5 $evidence
Assert-Case ($blocked.Mode -eq 'Blocked' -and $hint.ReasonCode -eq 'Interrupted' -and $hint.ActionId -eq 'None') 'orphan hint only'
Assert-Case (!(Test-DiagnosticAction $hint $blocked 5) -and !(Test-DiagnosticAction $ready $blocked 4) -and
    !(Test-DiagnosticAction $result $blocked 2)) 'no action from interrupted snapshot or stale success'
$summary = Get-DiagnosticReport $hint
Assert-Case ($summary.Contains('Phase=Interrupted  Reason=Interrupted') -and !$summary.Contains($session)) 'interruption report uses enums'
Assert-Case ((Get-DiagnosticContext $orphan Absent @{Headless=$true} $now).ReasonCode -eq 'Interrupted') 'headless orphan'
foreach ($presence in 'Unknown','Present') {
    Assert-Case ((Get-DiagnosticContext $orphan $presence $panel $now).Mode -eq 'Unknown') "orphan requires absent host: $presence"
}
foreach ($key in 'Session','Phase','Step','Cycle','Time') {
    $bad=$orphan.Clone()
    $bad[$key]='invalid'
    Assert-Case ((Get-DiagnosticContext $bad Absent $panel $now).Mode -eq 'Unknown') "malformed orphan $key"
}
$bad=$orphan.Clone()
$bad.Time=$now.AddMinutes(1).ToString('o')
Assert-Case ((Get-DiagnosticContext $bad Absent $panel $now).Mode -eq 'Unknown') 'future orphan'
$bad=$orphan.Clone()
$bad.RecoverOnly=$true
Assert-Case ((Get-DiagnosticContext $bad Absent $panel $now).Mode -eq 'Unknown') 'impossible recovery in Running'
foreach ($flag in 'Pending','StopPending','Legacy') {
    $other=$panel.Clone()
    $other[$flag]=$true
    Assert-Case ((Get-DiagnosticContext $orphan Absent $other $now).Mode -eq 'Progress') "local $flag takes priority"
}
$pendingRecovery = @{Pending=$true; Recovering=$true; Busy=$true}
$pendingContext = Get-DiagnosticContext $orphan Absent $pendingRecovery $now
Assert-Case ($pendingContext.ReasonCode -eq 'Recovering' -and (New-DiagnosticResult $pendingContext 6).ActionId -eq 'None') 'pending recovery'
$recoveryPanel = @{Session=$session; Cycle=0; Phase='Recovering'; Busy=$true}
$recoveryState = @{Session=$session; Phase='Starting'; Step='Recovery'; Cycle=0; Time=$now.ToString('o'); RecoverOnly=$true}
foreach ($step in 'Preflight','Recovery') {
    $recoveryState.Step=$step
    $recovering=Get-DiagnosticContext $recoveryState Present $recoveryPanel $now
    $item=New-DiagnosticResult $recovering 7 $evidence
    Assert-Case ($recovering.Mode -eq 'Progress' -and $item.ReasonCode -eq 'Recovering' -and $item.ActionId -eq 'None') "separate recovery $step"
    Assert-Case ((Get-DiagnosticReport $item).Contains('Phase=Recovering  Reason=Recovering')) "recovery report $step"
    Assert-Case ((Get-DiagnosticContext $recoveryState Present @{Headless=$true} $now).ReasonCode -eq 'Recovering') "headless recovery $step"
}
foreach ($key in 'Session','Phase','Cycle','Busy') {
    $bad=$recoveryPanel.Clone()
    $bad[$key]=if ($key -eq 'Cycle') { 1 } else { $null }
    Assert-Case ((Get-DiagnosticContext $recoveryState Present $bad $now).Mode -eq 'Unknown') "mismatched recovery $key"
}
Assert-Case ((Get-DiagnosticContext $recoveryState Unknown $recoveryPanel $now).Mode -eq 'Unknown') 'unknown recovery host'
Assert-Case ((Get-DiagnosticContext $recoveryState Present $recoveryPanel $now.AddSeconds(30)).Mode -eq 'Unknown') 'stale recovery'
$recoveryState.RecoverOnly='true'
Assert-Case ((Get-DiagnosticContext $recoveryState Present $recoveryPanel $now).Mode -eq 'Unknown') 'invalid recover-only flag'
$recoveryState.RecoverOnly=$false
$recoveryPanel.Phase='Starting'
Assert-Case ((Get-DiagnosticContext $recoveryState Present $recoveryPanel $now).ReasonCode -eq 'Starting') 'normal startup recovery stage'
$onDisk = $panel.Clone()
$onDisk.ConfigStamp=100
Assert-Case (!(Test-DiagnosticAction $ready (Get-DiagnosticContext $null Absent $onDisk) 4)) 'saved settings changed'
$panel.Revision++
Assert-Case (!(Test-DiagnosticAction $ready (Get-DiagnosticContext $null Absent $panel) 4)) 'edited and reverted'
foreach ($key in 'Phase','ReasonCode','Wifi','Broadband') {
    $partial = $evidence.Clone()
    $partial.Remove($key)
    Assert-Case ((New-DiagnosticResult $empty 1 $partial).ActionId -eq 'None') "incomplete $key"
}
$intents = @{NoBroadband='Dial'; UplinkConflict='Dial'; NoDns='Advanced'; WifiOff='Wifi'; WifiDevice='Advice'
    Components='Advice'; Conflict='Advice'; Recovery='Advice'; SharedAccess='Advice'; Permission='None'
    Running='None'; Arbitrary='None'; Unknown='None'; Timeout='None'}
foreach ($reason in $intents.Keys) {
    $item = New-DiagnosticResult $empty 1 @{ReasonCode=$reason; Message='开启热点'; ActionId='Start'}
    Assert-Case ($item.ActionId -eq $intents[$reason]) $reason
}
$state.Phase='Error'
$state.Step='WiFiDirect'
$state.Code='0x80342002'
$history = Get-DiagnosticContext $state Absent $panel
$item = New-DiagnosticResult $history 1 $evidence
$report = Get-DiagnosticReport $item
Assert-Case ($item.ReasonCode -eq 'Ready' -and $report.Contains('History: Step=WiFiDirect  Code=0x80342002')) 'history survives preflight'
Assert-Case ($report.Contains('Phone=NotApplicable')) 'idle cannot infer phone'
Assert-Case ((Get-DiagnosticReport $result).Contains('Phone=Unknown')) 'active cannot infer phone'
$state.Code = '0x0000007A'
$state.Step = 'WinNAT'
$natHistory = New-DiagnosticResult (Get-DiagnosticContext $state Absent $panel) 3 $evidence
Assert-Case ((Get-DiagnosticReport $natHistory).Contains('History: Step=WinNAT  Code=0x0000007A')) 'preserve known NAT code'
$private = "campus-account SSID-Synthetic CampusKey! 192.0.2.55 $session $env:USERNAME " + ('C:\' + 'Users\Fake\log.txt')
$tainted = @{Phase=$private; Step=$private; Code=$private; Mode=$private; Session=$private; Message=$private}
$sample = @{Context=$tainted; CapturedAt=$private; ReasonCode=$private; Wifi=$private; Broadband=$private; Password=$private}
$clean = Get-DiagnosticReport $sample
foreach ($token in 'campus-account','SSID-Synthetic','CampusKey!','192.0.2.55',$session,'Fake','log.txt') {
    Assert-Case (!$clean.Contains($token)) "report whitelist: $token"
}
Assert-Case ($clean.Contains('Step=Unknown  Code=Unknown') -and $clean.Contains('Reason=Unknown')) 'unknown report fields'
Assert-Case (Test-HostConsentCancelled @{Exception=[ComponentModel.Win32Exception]::new(1223)}) 'native UAC cancellation'
Assert-Case (!(Test-HostConsentCancelled @{Exception=[Exception]::new('1223 已取消')})) 'message cannot authorize cancellation'

function New-TestJob {
    $process = [pscustomobject]@{HasExited=$false; ExitCode=0; Signals=0; Disposals=0}
    $process | Add-Member ScriptMethod Kill { $this.Signals++ }
    $process | Add-Member ScriptMethod Dispose { $this.Disposals++ }
    return @{
        Clock=@{Elapsed=[timespan]::FromSeconds(12)}
        Process=$process; Request=$ready
        Output=@{IsCompleted=$true; Status='RanToCompletion'; Result='Available|Ready|On|Connected'}
    }
}
$job = New-TestJob
$timeout = Receive-DiagnosticWorker $job
Assert-Case ($timeout.ReasonCode -eq 'Timeout' -and $job.Cancelled -and !$job.Closed -and $job.Process.Signals -eq 1) 'hung provider'
Assert-Case (!(Receive-DiagnosticWorker $job) -and $job.Process.Signals -eq 1) 'no repeated cancellation'
$job.Process.HasExited = $true
Assert-Case (!(Receive-DiagnosticWorker $job) -and $job.Closed -and $job.Process.Disposals -eq 1) 'ignore late success'
$job = New-TestJob
$job.Process.HasExited = $true
Assert-Case ((Receive-DiagnosticWorker $job).ReasonCode -eq 'Timeout') 'deadline before successful read'
$job = New-TestJob
$job.Clock.Elapsed = [timespan]::FromSeconds(2)
Assert-Case (!(Receive-DiagnosticWorker $job)) 'nonblocking poll'
$job.Process.HasExited = $true
Assert-Case ((Receive-DiagnosticWorker $job).ReasonCode -eq 'Ready' -and $job.Closed) 'on-time result'
$job = New-TestJob
Stop-DiagnosticWorker $job -Closing
Assert-Case ($job.Closed -and $job.Process.Signals -eq 1 -and $job.Process.Disposals -eq 1) 'closing without wait'
Write-Output "Diagnostic offline checks passed ($script:cases cases)."
