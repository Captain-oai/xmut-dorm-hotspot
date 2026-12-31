#requires -Version 5.1
param([switch]$ProbeWorker)

# No credentials or session contents cross this boundary. The worker cannot
# initiate sharing. A stalled provider can be abandoned without stopping WPF.
if ($ProbeWorker) {
    $ErrorActionPreference = 'Stop'
    try {
        $bytes = [Convert]::FromBase64String([Console]::ReadLine())
        $options = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
        foreach ($file in 'Common','Wireless','NetworkState','RecoveryRules','Recovery','Upstream','Preflight') {
            . (Join-Path $PSScriptRoot "$file.ps1")
        }
        $answer = Get-HotspotPreflight -Alias $options.Alias -Resolver $options.Dns -DnsRelay:$options.Relay -Proxy:$options.Proxy
        [Console]::WriteLine((@($answer.Phase,$answer.ReasonCode,$answer.Wifi,$answer.Broadband) -join '|'))
    } catch { [Console]::WriteLine('Unverified|Unknown|Unknown|Unknown') }
    return
}

function Start-DiagnosticWorker($Request, [string]$Alias, [string]$Dns, [bool]$Relay, [bool]$Proxy) {
    if ($Alias.Length -gt 256 -or $Dns.Length -gt 15) { throw 'Invalid options' }
    $payload = @{Alias=$Alias; Dns=$Dns; Relay=$Relay; Proxy=$Proxy} | ConvertTo-Json -Compress
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $info.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + (Join-Path $PSScriptRoot 'Diagnostics.ps1') + '" -ProbeWorker'
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.WindowStyle = 'Hidden'
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $job = @{Request=$Request; Clock=[Diagnostics.Stopwatch]::StartNew(); Cancelled=$false; Closed=$false}
    $job.Process = [Diagnostics.Process]::Start($info)
    try {
        $job.Output = $job.Process.StandardOutput.ReadToEndAsync()
        $job.Errors = $job.Process.StandardError.ReadToEndAsync()
        $job.Process.StandardInput.WriteLine([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($payload)))
        $job.Process.StandardInput.Close()
    } catch { Stop-DiagnosticWorker $job; $job.Failed = $true }
    return $job
}

function Stop-DiagnosticWorker($Job, [switch]$Closing) {
    if (!$Job -or $Job.Closed) { return }
    $Job.Cancelled = $true
    # Kill signals only this disposable child, never another user process or
    # the elevated host. No WaitForExit/EndInvoke on the dispatcher thread.
    try {
        if (!$Job.Process.HasExited -and !$Job.Signalled) {
            $Job.Process.Kill()
            $Job.Signalled = $true
        }
    } catch { }
    if ($Closing -or $Job.Process.HasExited) {
        $Job.Process.Dispose()
        $Job.Closed = $true
    }
}

function Receive-DiagnosticWorker($Job) {
    if (!$Job -or $Job.Closed) { return }
    if ($Job.Cancelled) { Stop-DiagnosticWorker $Job; return }
    # Check the deadline before consuming output, including a late success.
    if ($Job.Clock.Elapsed.TotalSeconds -ge 12) {
        Stop-DiagnosticWorker $Job
        return @{ReasonCode='Timeout'}
    }
    if (!$Job.Process.HasExited -or !$Job.Output.IsCompleted) { return }
    try {
        if (!$Job.Process.ExitCode -and $Job.Output.Status -eq 'RanToCompletion' -and
            $Job.Output.Result.Trim() -cmatch '\A([A-Za-z]+)\|([A-Za-z]+)\|([A-Za-z]+)\|([A-Za-z]+)\z') {
            return @{Phase=$Matches[1]; ReasonCode=$Matches[2]; Wifi=$Matches[3]; Broadband=$Matches[4]}
        }
        return @{ReasonCode='Unknown'}
    } finally { Stop-DiagnosticWorker $Job }
}

# Index 0 headline, 1 guidance, 2 intent. Only Ready can request normal startup.
$script:diagnoses = @{
    InvalidSettings = @('请检查热点设置','请核对热点名称和密码、宽带名称和 DNS 格式，再重新检测。','None')
    Ready = @('电脑已就绪，可以开启热点','宽带和 Wi-Fi 已就绪。能否发出热点，还需在开启时验证。','Start')
    NoBroadband = @('电脑宽带尚未连接','请先完成校园认证，再从 Windows 拨通宽带。返回这里会自动复查。','Dial')
    UplinkConflict = @('当前出口不符合要求','请检查宽带连接和首选出口。若有多条拨号，请在高级设置中指定连接名称。','Dial')
    UplinkIdentity = @('无法核对宽带接口身份','请断开后重新拨通宽带，再点“重新检测”。','Dial')
    ProxyPort = @('代理端口 8080 可能被占用','请在高级设置中关闭 HTTP 代理，或检查正在监听此端口的程序。','Advanced')
    NoDns = @('宽带未提供有效解析地址','请检查宽带连接。需要手动填写时，只使用运营商提供的 IPv4 DNS。','Advanced')
    WifiOff = @('电脑 Wi-Fi 尚未打开','请关闭飞行模式并打开 Wi-Fi，无需连接其他网络。返回这里会自动复查。','Wifi')
    WifiDevice = @('无线设备暂时无法使用','检查无线硬件开关、网卡驱动和 Windows 无线服务。','Advice')
    Components = @('系统网络组件暂时不可用','请确认 Windows 网络组件完整，并检查无线服务。','Advice')
    Conflict = @('与其他网络共享冲突','请检查其他热点、投屏、网络共享或 VPN。','Advice')
    SharedAccess = @('系统共享正在使用热点端口','确认其他设备是否依赖系统共享。开启热点时会再次核对。','Advice')
    Recovery = @('上次热点配置仍需核对','可点主面板的“一键恢复”检查上次的共享配置，无需拨号。','Advice')
    Recovering = @('正在处理恢复请求','请按系统提示完成授权，等待主面板显示结果。恢复不会开启热点。','None')
    Interrupted = @('上次热点意外退出','可点主面板的“一键恢复”核对残留，无需拨号，不会开启热点。','None')
    Permission = @('部分网络状态暂时无法确认','读取受限。可稍后复查，正常开启时会再次核对。','None')
    CredentialsUnavailable = @('热点正在运行，暂时无法核对密码','已暂停扫码和复制。仍可在主面板关闭热点，确认设置后再开启。','None')
    Running = @('电脑热点正在运行','手机联网尚待确认，请在手机上打开网页。','Qr')
    Waiting = @('宽带中断，等待重新拨通','两分钟内拨通后会自动尝试恢复。可在主面板取消。','Dial')
    Opening = @('正在等待启动授权','请在系统提示中确认或取消本次启动。','None')
    Starting = @('正在开启热点','启动完成后再检查，无需重复操作。','None')
    Stopping = @('正在停止并恢复网络','请等待停止完成。','None')
    IcsConsent = @('等待确认系统共享','请先查看面板上方的共享提示。','None')
    Legacy = @('旧版热点仍在运行','请先正常停止旧版热点。','None')
    Checking = @('正在检查电脑网络…','只读检查 Wi-Fi、宽带和共享状态。','None')
    Timeout = @('暂时无法确认','检查超时。请稍后重新检测，或预览故障报告。','None')
    Stale = @('检查结果已失效','设置或共享状态已变化，或检查已过期。请重新检测。','None')
    Unknown = @('暂时无法确认','请稍后重新检测。若仍无法确认，可预览并复制故障报告。','None')
}
$script:actionLabels = @{Start='开启热点'; Dial='打开宽带拨号设置'; Wifi='打开 Wi-Fi 设置'; Advanced='查看高级设置'; Advice='查看处理建议'; Qr='显示入网二维码'}
$script:advice = @{
    WifiDevice='检查设备管理器中无线网卡是否已启用、是否有警告标记。确认 WLAN 自动配置服务正常。如有硬件开关，请先打开。仍不可用时请联系设备厂商。'
    Components='请确认正在使用完整的 Windows 11，检查系统更新和无线驱动。若电脑由学校管理，请联系管理员核对网络组件及服务。'
    Conflict='先检查 Windows 移动热点、其他共享软件或无线投屏。确认无人依赖后，再自行退出冲突程序。若使用了可选代理或本机 DNS 转发，可在高级设置中取消后复查。请勿重置全局网络。'
    SharedAccess='若其他设备依赖 Windows 共享，请先保持原状。若确认可以暂停，可从主面板正常开启，按已有的共享设置和授权提示处理。'
    Recovery='在主面板点“一键恢复”，用当前 Windows 账户授权。程序只清理能确认归属的热点 NAT 和临时防火墙规则，不会开启热点。若仍有待核对项，请保留记录并请管理员协助，勿重置整个网络。'
}
$script:historySteps = @{
    Preflight='启动检查'; Recovery='恢复配置'; Radio='无线设备'; Route='宽带出口'; Components='系统组件'
    DnsConfig='宽带解析'; Dhcp='分配地址'; Adapter='无线网卡'; WiFiDirect='发出热点'; Network='网络配置'
    SharedAccess='系统共享'; WinNAT='网络共享'; DnsRelay='本机解析'; Proxy='代理服务'; Monitor='运行检查'; Reconnect='重新拨号'
}
$script:historyCodes = '0x80342001','0x80342002','0x80070005','0x80070057','0x8007000E','0x80070020','0x0000271D','0x00002740','0x0000007A','0x00000005','0x00000002','0x00000003'

function Test-HotspotHeartbeat($Time, [datetime]$Now=[datetime]::UtcNow) {
    if ($Time -isnot [string] -or $Time -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{7}Z\z') { return $false }
    try { $stamp = ([DateTimeOffset]$Time).UtcDateTime } catch { return $false }
    return $stamp -le $Now.AddSeconds(2) -and ($Now - $stamp).TotalSeconds -lt 30
}

function Get-DiagnosticContext($State, [string]$Presence, $Local, [datetime]$Now=[DateTime]::UtcNow) {
    $ctx = @{Mode='Unknown'; Phase='Unknown'; ReasonCode='Unknown'; Session=''; Cycle=0; Revision=$Local.Revision; ConfigStamp=$Local.ConfigStamp; Step=''; Code=''; Stamp=''}
    if ($Local.Pending -or $Local.StopPending -or $Local.Legacy) {
        $phaseName = if ($Local.StopPending) { 'Stopping' }
            elseif ($Local.Pending -and $Local.Recovering) { 'Recovering' }
            elseif ($Local.Pending) { 'Opening' } else { 'Legacy' }
        $ctx.Mode='Progress'; $ctx.Phase=$phaseName; $ctx.ReasonCode=$phaseName
        return $ctx
    }
    $idlePanel = !$Local.Busy -and (!$Local.Phase -or $Local.Phase -cin 'Stopped','Error')
    if ($null -eq $State -and $idlePanel -and $Presence -ceq 'Absent' -and !$Local.Busy) {
        $ctx.Phase='Stopped'; $ctx.Mode='Idle'; $ctx.ReasonCode='Idle'
        return $ctx
    }
    if ($State.Session -isnot [string] -or $State.Session -cnotmatch '\A[0-9a-f]{32}\z' -or
        $State.Phase -isnot [string] -or $State.Step -isnot [string] -or !$State.Step -or
        $State.Time -isnot [string] -or $State.Time -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{7}Z\z') { return $ctx }
    try { $stamp = ([DateTimeOffset]$State.Time).UtcDateTime } catch { return $ctx }
    if ($stamp -gt $Now.AddSeconds(2)) { return $ctx }
    # Old hosts omit this flag. A string such as "false" must never count as true.
    if ($null -ne $State.RecoverOnly -and $State.RecoverOnly -isnot [bool]) { return $ctx }
    $ctx.Session=$State.Session
    if ($State.Phase -cin 'Error','Stopped') {
        if ($State.Phase -ceq 'Error') {
            $ctx.Step = if ($State.Step -cin $script:historySteps.Keys) { $State.Step } else { 'Unknown' }
            if ($State.Code -is [string] -and $State.Code -cin $script:historyCodes) { $ctx.Code=$State.Code }
        }
        if ($Presence -cne 'Absent' -or !$idlePanel -or
            ($State.Phase -ceq 'Stopped' -and $State.Step -cne 'Idle') -or $ctx.Step -ceq 'Unknown') { return $ctx }
        $ctx.Mode='Idle'; $ctx.ReasonCode='Idle'; $ctx.Phase=$State.Phase; $ctx.Stamp=$stamp.Ticks
        return $ctx
    }
    if (($State.Cycle -isnot [int] -and $State.Cycle -isnot [long]) -or $State.Cycle -lt 0) { return $ctx }
    $phase = $State.Phase
    if ($State.Cycle -eq 0) {
        if ($phase -cne 'Starting' -or $State.Step -cnotin 'Preflight','Recovery') { return $ctx }
        if ($State.RecoverOnly) { $phase = 'Recovering' }
    } elseif ($State.RecoverOnly -or !(
        ($phase -ceq 'Running' -and $State.Step -ceq 'Monitor') -or
        ($phase -ceq 'Waiting' -and $State.Step -ceq 'Reconnect') -or
        ($phase -ceq 'Starting' -and $State.Step -cin 'WiFiDirect','Network') -or
        ($phase -ceq 'IcsConsent' -and $State.Step -ceq 'Network') -or
        ($phase -ceq 'Stopping' -and $State.Step -cin $script:historySteps.Keys))) { return $ctx }

    # An abandoned session can be old. Only a confirmed absent host plus
    # an idle panel permits this hint. Never run preflight or offer an action.
    if ($Presence -ceq 'Absent' -and $idlePanel) {
        $ctx.Mode='Blocked'; $ctx.Phase='Interrupted'; $ctx.ReasonCode='Interrupted'
        $ctx.Cycle=$State.Cycle; $ctx.Stamp=$stamp.Ticks
        return $ctx
    }
    if ($Presence -cne 'Present' -or !(Test-HotspotHeartbeat $State.Time $Now) -or
        (!$Local.Headless -and (!$Local.Busy -or $Local.Session -cne $State.Session -or
            $Local.Phase -cne $phase -or $Local.Cycle -ne $State.Cycle))) { return $ctx }
    $ctx.Cycle=$State.Cycle
    $ctx.Mode = if ($phase -ceq 'Running') { 'Active' } else { 'Progress' }
    $ctx.Phase=$phase; $ctx.ReasonCode=$phase
    if ($phase -ceq 'Running' -and $Local.CredentialsUnavailable) { $ctx.ReasonCode='CredentialsUnavailable' }
    return $ctx
}

function Test-SameDiagnosticContext($Before, $After) {
    foreach ($key in 'Mode','Phase','Session','Cycle','Revision','ConfigStamp','Stamp','Step','Code','ReasonCode') {
        if ($Before.$key -cne $After.$key) { return $false }
    }
    return $true
}

function New-DiagnosticResult($Context, [long]$Id, $Evidence, [string]$Override) {
    $reason = $Context.ReasonCode
    $wifi = 'Unknown'
    $broadband = 'Unknown'
    if ($Override -cin 'Checking','Stale','Unknown','Timeout','InvalidSettings') { $reason = $Override }
    elseif ($Context.Mode -ceq 'Idle') {
        $reason = 'Unknown'
        if ($Evidence.Wifi -is [string] -and $Evidence.Wifi -cin 'On','Off','Unavailable') { $wifi=$Evidence.Wifi }
        if ($Evidence.Broadband -is [string] -and $Evidence.Broadband -cin 'Connected','Disconnected') { $broadband=$Evidence.Broadband }
        if ($Evidence.ReasonCode -is [string] -and $Evidence.ReasonCode -cin @('NoBroadband','UplinkConflict','NoDns','WifiOff',
            'WifiDevice','Components','Conflict','Recovery','SharedAccess','Permission','Timeout','ProxyPort','UplinkIdentity')) { $reason=$Evidence.ReasonCode }
        if ($Evidence.ReasonCode -is [string] -and $Evidence.Phase -is [string] -and
            $Evidence.ReasonCode -ceq 'Ready' -and $Evidence.Phase -ceq 'Available' -and
            $wifi -ceq 'On' -and $broadband -ceq 'Connected') { $reason='Ready' }
    }
    if ($reason -cnotin $script:diagnoses.Keys) { $reason='Unknown' }
    return [pscustomobject]@{
        Context=$Context; Id=$Id; CapturedAt=[DateTime]::UtcNow; ReasonCode=$reason
        Wifi=$wifi; Broadband=$broadband; ActionId=$script:diagnoses[$reason][2]
    }
}

function Test-DiagnosticAction($Result, $Current, [long]$Id, [datetime]$Now=[DateTime]::UtcNow) {
    if (!$Result -or $Result.Id -ne $Id -or $Result.ReasonCode -cnotin $script:diagnoses.Keys -or
        $Result.ActionId -cnotin $script:actionLabels.Keys -or $Result.ActionId -cne $script:diagnoses[$Result.ReasonCode][2] -or
        $Result.CapturedAt -gt $Now -or ($Now - $Result.CapturedAt).TotalSeconds -ge 30 -or
        !(Test-SameDiagnosticContext $Result.Context $Current)) { return $false }
    switch ($Current.Mode) {
        'Idle' { return $Result.ActionId -cin 'Start','Dial','Wifi','Advanced','Advice' }
        'Active' { return $Result.ActionId -ceq 'Qr' -and $Current.Phase -ceq 'Running' }
        'Progress' { return $Result.ActionId -ceq 'Dial' -and $Current.Phase -ceq 'Waiting' }
        default { return $false }
    }
}

function Test-HostConsentCancelled($Failure) {
    $errorObject = $Failure.Exception
    while ($errorObject) {
        if (($errorObject -is [ComponentModel.Win32Exception] -and $errorObject.NativeErrorCode -eq 1223) -or
            $errorObject.HResult -eq -2147023673) { return $true }
        $errorObject = $errorObject.InnerException
    }
    return $false
}

# Only fixed enums and normalized types are rendered. Never append a message,
# settings, session, individual device identifiers or raw exceptions.
function Get-DiagnosticField($Value, [string[]]$Allowed) {
    if ($Value -is [string]) {
        foreach ($item in $Allowed) { if ([string]::Equals($Value,$item,[StringComparison]::Ordinal)) { return $item } }
    }
    return 'Unknown'
}
function Get-DiagnosticReport($Result) {
    $ctx = $Result.Context
    $mode = Get-DiagnosticField $ctx.Mode @('Idle','Progress','Active','Blocked')
    $phase = Get-DiagnosticField $ctx.Phase @('Stopped','Opening','Starting','IcsConsent','Waiting','Running','Stopping','Legacy','Error','Recovering','Interrupted')
    $reason = Get-DiagnosticField $Result.ReasonCode @($script:diagnoses.Keys)
    $arch = Get-DiagnosticField ([Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITECTURE')) @('AMD64','ARM64','x86')
    $at = if ($Result.CapturedAt -is [DateTime]) { $Result.CapturedAt.ToUniversalTime().ToString('u',[Globalization.CultureInfo]::InvariantCulture) } else { 'Unknown' }
    $wifi = Get-DiagnosticField $Result.Wifi @('On','Off','Unavailable')
    $line = Get-DiagnosticField $Result.Broadband @('Connected','Disconnected')
    $hostState = if ($reason -cin 'Running','CredentialsUnavailable') { 'Confirmed' } elseif ($mode -ceq 'Idle') { 'NotApplicable' } else { 'Unknown' }
    $phone = if ($mode -ceq 'Idle') { 'NotApplicable' } else { 'Unknown' }
    $lines = @(
        'PPPoE Hotspot v1.1.0'
        "Windows build $([Environment]::OSVersion.Version.Build) / $arch"
        "UTC $at"
        "Mode=$mode  Phase=$phase  Reason=$reason"
        "Wi-Fi=$wifi  PPPoE=$line"
        "Hotspot=$hostState  Phone=$phone"
    )
    if ($ctx.Step) {
        $step = Get-DiagnosticField $ctx.Step @($script:historySteps.Keys)
        $code = Get-DiagnosticField $ctx.Code $script:historyCodes
        $lines += "History: Step=$step  Code=$code"
    }
    return $lines -join [Environment]::NewLine
}
