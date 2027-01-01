#requires -Version 5.1
# Exercise just the orchestration with in-memory doubles. No WinRT objects or sockets.
$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..\win'
. (Join-Path $root 'Common.ps1')
. (Join-Path $root 'Diagnostics.ps1')
. (Join-Path $root 'Upstream.ps1')
. (Join-Path $root 'Wireless.ps1')
if ('DshDhcp' -as [type]) { throw 'Use a fresh process for this suite' }
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public enum DummyPublisherState { Created, Started, Stopped, Aborted }
public class DummyPublisher {
    public string Mode;
    public DummyPublisherState Status = DummyPublisherState.Created;
    public int StartCalls, StopCalls;
    public void Start() {
        StartCalls++;
        if (Mode == "StartFailed")
            throw new COMException("test start failure", unchecked((int)0x80070005));
        Status = Mode == "Aborted" ? DummyPublisherState.Aborted : DummyPublisherState.Started;
    }
    public void Stop() {
        StopCalls++;
        if (Status != DummyPublisherState.Started)
            throw new InvalidOperationException("Stop called outside Started");
        if (Mode == "StopFailed" || Mode == "BothFailed")
            throw new COMException("test stop failure", unchecked((int)0x8007000E));
        if (Mode == "StopDelayed") return;
        Status = DummyPublisherState.Stopped;
        if (Mode == "StopThrewAfterSuccess")
            throw new COMException("already stopped", unchecked((int)0x80000013));
    }
}
public static class DshDhcp {
    public static bool IsRunning;
    public static string Mode, LastError, LastDns;
    public static int LastMtu;
    public static void CheckLeaseFile(string dir) {
        if (Mode == "EmptyRecent") throw new InvalidOperationException("lease-empty-recent");
    }
    public static void Start(string dir, int index, int mtu, string[] dns) {
        if(index != 73) throw new InvalidOperationException("Invalid DHCP interface");
        LastDns = String.Join(",", dns);
        LastMtu = mtu;
        if (Mode == "Locked") throw new InvalidOperationException("lease-unavailable");
        if (Mode == "Corrupt") throw new InvalidOperationException("lease-invalid");
        LastError = Mode == "WriteFailed" ? "lease-write-failed" : "SocketException";
        IsRunning = Mode != "DhcpFailed" && Mode != "WriteFailed";
    }
    public static void Stop() { IsRunning = false; }
}
public static class DshDnsFwd {
    public static bool IsRunning;
    public static string LastDns;
    public static void Start(string bind, string[] servers) {
        if (bind != "192.168.137.1") throw new Exception("Unexpected relay address");
        LastDns = String.Join(",", servers);
        if (DshDhcp.Mode == "DnsFailed") throw new Exception("test relay failure");
        IsRunning = DshDhcp.Mode != "DnsExited";
    }
    public static void Stop() { IsRunning = false; }
}
public static class DshProxy {
    public static bool IsRunning;
    public static void Start(string bind, int port) {
        if (port != 8080 || bind != "192.168.137.1") throw new Exception("Unexpected proxy address");
        IsRunning = DshDhcp.Mode != "ProxyExited";
    }
    public static void Stop() { IsRunning = false; }
}
"@
function Start-Sleep {
    param($Milliseconds, $Seconds)
    # A successful Stop can return before the publisher changes its status.
    if ($script:ap.Mode -eq 'StopDelayed' -and $script:ap.StopCalls -gt 0) {
        $script:ap.Status = [DummyPublisherState]::Stopped
    }
}
# Monotonic simulated time lets the loop recheck a running share without
# elapsed wall time, real sleeps, or polling the user's network.
function Get-Date {
    $script:tick = $script:tick.AddSeconds(5)
    return $script:tick
}
function Test-HostStop([switch]$Immediate) {
    if ($Immediate) { $script:immediateChecks++ }
    if ($script:cancelled -or ($script:ap.Mode -eq 'CancelAfterDns' -and [DshDnsFwd]::IsRunning)) { return $true }
    if ($script:phase -ne 'Running') { return $false }
    if ($script:ap.Mode -in 'DnsDrift','MtuDrift','NoRuntimeDns','TransientDns','ManualDrift','RuleLostLater') {
        return ($script:checks -ge 6)
    }
    return $true
}
function Set-HostStatus($Phase, $Message) {
    $script:phase = $Phase
    if ($Phase -eq 'Starting') {
        $script:StartingMessage = $Message
        $script:NextStarting = $script:tick.AddSeconds(10)
        $script:starts += $script:Step
    }
    if ($Phase -eq 'Running') { $script:ready = $true }
}
function Assert-HotspotRadio {}
function Get-HotspotWlanFailureCode([datetime]$Since, [string]$Ssid) {
    if ($script:ap.Mode -eq 'Aborted') { return '0x80342002' }
    return ''
}
function Get-ActiveWfd {
    if ($script:ap.Mode -eq 'SlowStart' -and $script:ap.Status -eq 'Started' -and ++$script:poll -lt 4) { return }
    if ($script:ap.Status -eq 'Started') { [pscustomobject]@{ifIndex=73; InterfaceGuid=$script:guid} }
}
function Test-HotspotAdapter($State,[switch]$RequireUp) { return ($RequireUp -and $script:ap.Mode -ne 'Unplugged') }
function New-HotspotPublisher($Options) { return $script:ap }
function Get-HotspotUplink([string]$Alias) {
    $script:checks++
    if ($script:checks -eq 3 -and $script:ap.Mode -eq 'Drop') { throw 'disconnected' }
    if ($script:checks -eq 2 -and $script:ap.Mode -eq 'DropAtSetup') { throw 'disconnected' }
    $sample = $script:line.PSObject.Copy()
    if ($script:ap.Mode -in 'LateValues','RelayValues','ManualValues') {
        $sample.Dns = if ($script:checks -eq 1) { '203.0.113.52' } else { '203.0.113.53' }
        $sample.Mtu = if ($script:checks -eq 1) { 1410 } else { 1400 }
        return $sample
    }
    if ($script:checks -eq 2 -and $script:ap.Mode -eq 'ChangedAtSetup') {
        $sample.InterfaceGuid = [guid]::NewGuid().ToString('B')
        return $sample
    }
    if ($script:checks -eq 2 -and $script:ap.Mode -eq 'NoSetupDns') {
        $sample.Dns = @()
        return $sample
    }
    if ($script:checks -ge 4) {
        if ($script:ap.Mode -eq 'MtuDrift') { $sample.Mtu = 1400 }
        if ($script:ap.Mode -eq 'NoRuntimeDns') { $sample.Dns = @() }
        if ($script:ap.Mode -in 'DnsDrift','ManualDrift' -or
            ($script:ap.Mode -eq 'TransientDns' -and $script:checks -eq 4)) {
            $sample.Dns = @('203.0.113.53')
        }
        return $sample
    }
    if ($script:checks -eq 1 -and $script:ap.Mode -in 'PppReplaced','VerifyMissing','OriginalMissing') {
        $verified = $script:line.PSObject.Copy()
        $verified.InterfaceGuid = if ($script:ap.Mode -eq 'VerifyMissing') { '' } else { [guid]::NewGuid().ToString('B') }
        return $verified
    }
    return $script:line
}
function New-HotspotNetworkState($HotspotIndex,$UpstreamIndex) {
    if ($HotspotIndex -ne 73 -or $UpstreamIndex -ne 54) { throw 'Incorrect interface' }
    # The NAT is named from the first 40 bits. Keep the full ID for the session.
    [pscustomobject]@{
        HotspotGuid=''; UpstreamAlias=''; UpstreamGuid=''; Restored=$false
        Id='00443214da634adf9f0673dac3d8bca2'; NatName='HSABCDEFG2'; NatInstance='session-instance'
        HotspotIndex=73; HotspotAlias='AP'; UpstreamIndex=54; NetLuid='37'; Program='test'
        Services=@('DHCP')
    }
}
function Enable-HotspotNetwork($State,[switch]$EnableDns,[switch]$EnableProxy,[switch]$AllowIcsPause,[scriptblock]$ConfirmIcsPause,[scriptblock]$ShouldStop,[scriptblock]$OnProgress) {
    if (!$ShouldStop -or (& $ShouldStop) -or !$script:immediateChecks) { throw 'Missing or unexpected cancellation' }
    if ($script:ap.Mode -eq 'SlowStart') { 1..4 | ForEach-Object { & $OnProgress } }
    if ($EnableDns) { $State.Services+='DNS' }
    if ($EnableProxy) { $State.Services+='Proxy' }
    if ($script:ap.Mode -in 'CancelDuringNetwork','CancelCleanupError') {
        $script:cancelled = $true
        if (!(& $ShouldStop)) { throw 'Cancel signal was lost' }
        throw [OperationCanceledException]::new('Cancel network setup')
    }
    if ($State.HotspotGuid -ne $script:guid) { throw 'Expected Wi-Fi Direct identity missing' }
    if ($State.UpstreamAlias -cne $script:line.Name) { throw 'Verified PPP alias missing' }
    $expected = if ($script:ap.Mode -eq 'VerifyMissing') { '' } else { $script:line.InterfaceGuid }
    if ($State.UpstreamGuid -cne $expected) { throw 'Verified PPP identity missing or replaced' }
    if ([bool]$EnableProxy -ne $script:proxy -or $AllowIcsPause -or [bool]$EnableDns -ne $script:relay) { throw 'Unexpected switch state' }
    if ($script:ap.Mode -eq 'BothFailed') { throw 'test network setup failure' }
}
function Get-NetIPInterface($InterfaceIndex,$AddressFamily,$PolicyStore,$ErrorAction) {
    if (($InterfaceIndex -join ',') -ne '73,54' -or $AddressFamily -ne 'IPv4' -or $PolicyStore -ne 'ActiveStore') { throw 'Unexpected forwarding lookup' }
    foreach ($index in $InterfaceIndex) {
        $forwarding = 'Enabled'
        if (($index -eq 73 -and $script:ap.Mode -eq 'ApForwardOff') -or
            ($index -eq 54 -and $script:ap.Mode -eq 'PppForwardOff')) { $forwarding = 'Disabled' }
        $name = if ($index -eq 73) { 'AP' } else { 'Test' }
        [pscustomobject]@{InterfaceIndex=$index; InterfaceAlias=$name; Forwarding=$forwarding; ConnectionState='Connected'}
    }
}
function Get-HotspotRecoveryRules($Id,$Services,$Alias,$Program,$NetLuid) {
    if ($Id -cne '00443214da634adf9f0673dac3d8bca2' -or $Alias -ne 'AP' -or $Program -ne 'test' -or $NetLuid -ne '37') { throw 'Wrong firewall ownership check' }
    if ($script:ap.Mode -eq 'RuleChanged') { throw 'Rule settings changed' }
    if ($script:ap.Mode -eq 'RuleMissing' -or ($script:ap.Mode -eq 'RuleLostLater' -and $script:natChecks -gt 1)) { return }
    $script:ruleNames = @($Services | ForEach-Object { "DSH-$Id-$_" })
    foreach ($name in $script:ruleNames) { [pscustomobject]@{Name=$name} }
}
function Get-NetFirewallRule($PolicyStore,$Name,$ErrorAction) {
    if ($PolicyStore -ne 'ActiveStore' -or $Name -cne 'DSH-00443214da634adf9f0673dac3d8bca2-*') { throw 'Unexpected effective policy lookup' }
    foreach ($id in $script:ruleNames) {
        [pscustomobject]@{Name=$id; Enabled=($script:ap.Mode -ne 'RuleInactive'); Direction='Inbound'; Action='Allow'}
    }
}
function Get-NetIPAddress($InterfaceIndex,$AddressFamily,$ErrorAction) {
    [pscustomobject]@{IPAddress='192.168.137.1'; PrefixLength=24; AddressState='Preferred'}
}
function Get-NetNat($Name,$ErrorAction) {
    if ($Name -cne 'HSABCDEFG2') { throw 'Monitor must query the exact short NAT name for this session' }
    $script:natChecks++
    $instance = if ($script:ap.Mode -eq 'NatReplaced') { 'replacement-instance' } else { 'session-instance' }
    [pscustomobject]@{Name=$Name; Active=$true; InstanceID=$instance; InternalIPInterfaceAddressPrefix='192.168.137.0/24'}
}
function Restore-HotspotNetwork($State) {
    if ([DshDhcp]::IsRunning -or [DshProxy]::IsRunning -or [DshDnsFwd]::IsRunning -or $script:ap.Status -ne 'Started') { throw 'Invalid rollback order' }
    $script:restored=$true
    if ($script:ap.Mode -eq 'CancelCleanupError') { throw 'test cleanup failure' }
    $State.Restored=$true
}
$tokens=$null
$errors=$null
$tree=[Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Activate-Hotspot.ps1'),[ref]$tokens,[ref]$errors)
foreach ($fnName in 'Invoke-SharingSession','Assert-RunningHotspotNetwork') {
    $fn = $tree.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $fnName},$false)
    if (!$fn -or $errors.Count) { throw "Cannot load isolated function $fnName" }
    . ([scriptblock]::Create($fn.Extent.Text))
}
$script:line=[pscustomobject]@{Name='Test'; InterfaceGuid=''; Index=54; Address='192.0.2.9'; Mtu=1492; Dns=@('192.0.2.53','198.51.100.53')}
$modes = 'Normal','SlowStart','Drop','NatReplaced','DnsFailed','StartFailed','Aborted','StopThrewAfterSuccess','StopDelayed','StopFailed','BothFailed'
$modes += 'Unplugged','Optional','Locked','EmptyRecent','Corrupt','DhcpFailed','WriteFailed','DnsExited','ProxyExited'
$modes += 'PppReplaced','VerifyMissing','OriginalMissing','DropAtSetup','ChangedAtSetup','NoSetupDns'
$modes += 'CancelDuringNetwork','CancelCleanupError','CancelAfterDns','LateValues','RelayValues','ManualValues'
$modes += 'DnsDrift','MtuDrift','NoRuntimeDns','TransientDns','ManualDrift'
$modes += 'ApForwardOff','PppForwardOff','RuleChanged','RuleMissing','RuleInactive','RuleLostLater'
$script:guid = [guid]::NewGuid()
$script:Cycle = 0
$script:Session = [Guid]::NewGuid().ToString('N')
foreach ($mode in $modes) {
    $script:line.InterfaceGuid = if ($mode -eq 'OriginalMissing') { '' } else { [guid]::NewGuid().ToString('B') }
    $previousCycle = $script:Cycle
    $script:checks = 0
    $script:natChecks = 0
    $script:ap = New-Object DummyPublisher
    $script:ap.Mode = $mode
    $script:phase = 'Starting'
    $script:ready = $false
    $script:restored = $false
    $script:drop = $mode -in 'Drop','DropAtSetup','ChangedAtSetup'
    $script:tick = [datetime]::UtcNow
    $script:poll = 0
    $script:starts = @()
    $script:cancelled = $false
    $script:immediateChecks = 0
    $script:ruleNames = @()
    [DshDhcp]::Mode = $mode
    [DshDhcp]::LastDns = [DshDnsFwd]::LastDns = ''
    [DshDhcp]::LastMtu = 0
    $script:relay = $mode -in 'DnsFailed','Optional','DnsExited','RelayValues','CancelAfterDns'
    $script:proxy = $mode -in 'Optional','ProxyExited'
    $settings = Get-HotspotSettings -Fresh
    $settings.DnsRelay = $script:relay
    $settings.Proxy = $script:proxy
    if ($mode -in 'ManualValues','ManualDrift') { $settings.Dns = '198.51.100.80' }
    $retry = $null
    $failure = ''
    try {
        $retry = Invoke-SharingSession $script:line $settings
    } catch {
        $failure = $_.Exception.Message
    }
    if ($script:Cycle -ne $previousCycle + 1) { throw 'New share must invalidate old diagnosis even inside the same host' }
    $beforeNetwork = $mode -in @('StartFailed','Aborted','EmptyRecent')
    $stopFailed = $mode -in @('StopFailed','BothFailed')
    $expectedReady = $mode -in @('Normal','SlowStart','Optional','StopThrewAfterSuccess','StopDelayed','StopFailed','VerifyMissing','OriginalMissing')
    $expectedReady = $expectedReady -or $mode -in 'LateValues','RelayValues','ManualValues','DnsDrift','MtuDrift','NoRuntimeDns','TransientDns','ManualDrift','RuleLostLater'
    if ($script:ap.StartCalls -ne [int]($mode -ne 'EmptyRecent') -or [DshDhcp]::IsRunning -or [DshDnsFwd]::IsRunning -or [DshProxy]::IsRunning -or
        $script:restored -eq ($beforeNetwork -or $mode -eq 'PppReplaced') -or $script:ready -ne $expectedReady) {
        throw "Session cleanup or readiness failure in $mode. $failure"
    }
    if ($mode -in 'DropAtSetup','ChangedAtSetup','NoSetupDns','CancelDuringNetwork','CancelCleanupError','CancelAfterDns' -and [DshDhcp]::LastDns) {
        throw "Started DHCP despite setup interruption in $mode"
    }
    # Capture, rather than constrain, actual values received by the services.
    $newValues = $mode -in 'LateValues','RelayValues','ManualValues'
    $expectedMtu = if ($newValues) { 1400 } else { 1492 }
    $expectedDns = if ($settings.Dns) { $settings.Dns } elseif ($newValues) { '203.0.113.53' } else { '192.0.2.53,198.51.100.53' }
    if ($script:relay) {
        if ([DshDnsFwd]::LastDns -cne $expectedDns) { throw "Incorrect relay DNS in $mode" }
        $expectedDns = '192.168.137.1'
    }
    if (($expectedReady -or [DshDhcp]::LastDns) -and
        ([DshDhcp]::LastDns -cne $expectedDns -or [DshDhcp]::LastMtu -ne $expectedMtu)) {
        throw "Incorrect DHCP DNS or MTU in $mode"
    }
    if ($mode -in 'TransientDns','ManualDrift' -and $script:checks -lt 6) { throw "Runtime reads skipped in $mode" }
    if ($mode -eq 'SlowStart' -and ($script:starts -join ',') -cne 'WiFiDirect,WiFiDirect,WiFiDirect,Network,Network,Network') {
        throw 'Expected two throttled heartbeats in each startup wait'
    }
    if (($expectedReady -or $mode -eq 'NatReplaced') -and $script:natChecks -lt 1) {
        throw "Missing NAT monitoring in $mode"
    }
    if ($beforeNetwork) {
        $expected = if ($mode -eq 'Aborted') { 'Aborted' } else { 'Created' }
        if ($script:ap.StopCalls -ne 0 -or $script:ap.Status -ne $expected) {
            throw "Stop must not be called on $expected. $failure"
        }
    } elseif ($script:ap.StopCalls -lt 1 -or ($stopFailed -and $script:ap.Status -ne 'Started') -or
              (!$stopFailed -and $script:ap.Status -ne 'Stopped')) {
        throw "Unexpected publisher cleanup in $mode. $failure"
    }
    if (!$stopFailed -and !$beforeNetwork -and $script:ap.StopCalls -ne 1) { throw "Redundant stop in $mode" }
    switch ($mode) {
        'CancelCleanupError' {
            if ($failure -notlike '*test cleanup failure*' -or $failure -like '*Cancel network setup*') { throw "Lost cleanup failure. $failure" }
        }
        'NoSetupDns' { if ($script:Step -ne 'DnsConfig' -or $failure -notmatch 'DNS') { throw "Accepted missing DNS. $failure" } }
        {$_ -in 'DnsDrift','MtuDrift','NoRuntimeDns'} {
            if ($script:Step -ne 'DnsConfig' -or $script:checks -ne 5 -or $failure -notmatch 'DNS 或 MTU') { throw "Unconfirmed change of network parameters. $failure" }
        }
        {$_ -in 'ApForwardOff','PppForwardOff'} {
            if ($failure -notmatch 'IPv4 转发') { throw "Missed forwarding loss. $failure" }
        }
        {$_ -in 'RuleMissing','RuleInactive','RuleChanged','RuleLostLater'} {
            if ($failure -notmatch '防火墙规则') { throw "Missed firewall change. $failure" }
        }
        'PppReplaced' { if ($failure -notmatch '宽带已变化' -or $script:Step -ne 'Route') { throw 'Reused PPP index and alias went undetected' } }
        'Unplugged' { if ($failure -notmatch '网卡') { throw "Adapter removal missed. $failure" } }
        'Locked' { if ($failure -notmatch '读取地址记录' -or $script:Step -ne 'Dhcp') { throw $failure } }
        'EmptyRecent' { if ($failure -notmatch '一小时' -or $script:Step -ne 'Dhcp') { throw $failure } }
        'Corrupt' { if ($failure -notmatch '地址记录损坏' -or $script:Step -ne 'Dhcp') { throw $failure } }
        'WriteFailed' { if ($failure -notmatch '保存地址记录' -or $script:Step -ne 'Dhcp') { throw $failure } }
        'DhcpFailed' { if ($failure -notmatch '地址分配' -or $script:Step -ne 'Dhcp') { throw $failure } }
        'DnsExited' { if ($failure -notmatch 'DNS 转发' -or $script:Step -ne 'DnsRelay') { throw $failure } }
        'ProxyExited' { if ($failure -notmatch 'HTTP 代理' -or $script:Step -ne 'Proxy') { throw $failure } }
        'StartFailed' {
            if ($failure -notmatch '0x80070005' -or $script:FailureCode -ne '0x80070005' -or $script:Step -ne 'WiFiDirect') {
                throw "Missing original COM start error. $failure"
            }
        }
        'Aborted' {
            if ($failure -notmatch '0x80342002' -or $script:FailureCode -ne '0x80342002' -or $script:Step -ne 'WiFiDirect') {
                throw "Missing WLAN abort reason. $failure"
            }
        }
        'NatReplaced' {
            if ($failure -notmatch 'NAT' -or $script:ready) { throw "Same-name replacement must prevent readiness. $failure" }
        }
        'DnsFailed' {
            if ($failure -notlike '*test relay failure*') { throw "Missing DNS error. $failure" }
        }
        'StopFailed' {
            if ($failure -notmatch 'test stop failure|0x8007000E') { throw "Missing stop error. $failure" }
        }
        'BothFailed' {
            if ($failure -notlike '*test network setup failure*' -or $failure -notmatch 'test stop failure|0x8007000E' -or
                $script:Step -ne 'Network' -or $script:FailureCode) {
                throw "Both setup and cleanup errors must survive. $failure"
            }
        }
        default {
            if ($failure -or $retry -isnot [bool] -or $retry -ne $script:drop) { throw "Unexpected result in $mode. $failure" }
        }
    }
}
# Use the real cancellation check but never read the user's stop file.
& {
    $fn = $tree.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-HostStop'},$false)
    . ([scriptblock]::Create($fn.Extent.Text))
    $script:Deadline = [datetime]::MaxValue
    function Read-HotspotJson { throw 'Unexpected retrying read' }
    function Read-ImmediateStopSignal {
        $script:reads++
        switch ($signal) {
            'Absent' { throw [IO.FileNotFoundException]::new() }
            'Locked' { throw [IO.IOException]::new() }
            'Invalid' { return '{bad' }
            'Old' { return (@{Session=('0'*32)} | ConvertTo-Json) }
            'Current' { return (@{Session=$script:Session} | ConvertTo-Json) }
        }
    }
    foreach ($signal in 'Absent','Locked','Invalid','Old','Current') {
        $script:reads = 0
        $failed = $false
        $stopped = $false
        try { $stopped = Test-HostStop -Immediate } catch {
            if ($_.Exception.Message -notmatch '核对取消请求') { throw }
            $failed = $true
        }
        if ($script:reads -ne 1 -or $failed -ne ($signal -in 'Locked','Invalid') -or $stopped -ne ($signal -eq 'Current')) {
            throw "Unexpected pre-write stop signal result for $signal"
        }
    }
}
# Exercise the real heartbeat writer with a fake JSON sink and no local log.
$writer = $tree.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Set-HostStatus'},$false)
. ([scriptblock]::Create($writer.Extent.Text))
function Write-HotspotJson($Name,$Value) { if ($Name -eq 'state.json') { $script:beat = $Value } }
$script:activeConfigId = 'f' * 64
$RequestId = [guid]::NewGuid().ToString('N')
foreach ($phaseName in 'Waiting','Running') {
    $script:Step = if ($phaseName -eq 'Running') { 'Monitor' } else { 'Reconnect' }
    $script:LastStatus = "$phaseName/$script:Step"
    Set-HostStatus $phaseName 'test'
    if ($script:beat.Phase -ne $phaseName -or $script:beat.Session -ne $script:Session -or
        $script:beat.Cycle -ne $modes.Count -or !$script:beat.Time -or $script:beat.RequestId -cne $RequestId -or
        $script:beat.ConfigId -cne $script:activeConfigId) { throw 'Incomplete heartbeat' }
}
foreach ($RecoverOnly in $true,$false) {
    $script:Step = 'Recovery'
    $script:LastStatus = 'Starting/Recovery'
    Set-HostStatus 'Starting' 'test'
    if ($script:StartingMessage -cne 'test' -or $script:NextStarting -ne $script:tick.AddSeconds(10)) { throw 'Invalid starting heartbeat' }
    if ($script:beat.RecoverOnly -isnot [bool] -or $script:beat.RecoverOnly -ne $RecoverOnly) { throw 'Recovery status flag lost' }
}
# Parse the alternate command line entry point without running its elevation
# or first-run UI path. Use the same status sequences as the real host.
$cli = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'hotspot_launch.ps1'),[ref]$tokens,[ref]$errors)
$wait = $cli.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Wait-HotspotLaunch'},$false)
if (!$wait -or $errors.Count) { throw 'Cannot load launch status observer' }
. ([scriptblock]::Create($wait.Extent.Text))
function Get-HotspotHostPresence { return $script:presence }
function Get-HotspotSession {
    $script:poll++
    $phase = $script:timeline[[Math]::Min($script:poll-1,$script:timeline.Count-1)]
    if ($phase -eq 'Missing') { return }
    if ($phase -eq 'Old') { return $script:previous }
    $record = @{
        Session=$script:cliSession; RequestId=$script:cliRequest; Phase=$phase; Message=$phase
        Time=[datetime]::UtcNow.ToString('o')
    }
    switch ($phase) {
        'Replaced' { $record.Session='d'*32; $record.Phase='Running' }
        'ForeignRequest' { $record.RequestId='e'*32; $record.Phase='Running' }
        'Recovering' { $record.RecoverOnly=$true; $record.Phase='Starting' }
        'Stale' { $record.Phase='Running'; $record.Time=[datetime]::UtcNow.AddMinutes(-1).ToString('o') }
    }
    return $record
}
$script:cliRequest = 'a'*32
$script:cliSession = 'b'*32
$script:previous = @{Session='c'*32; Phase='Stopped'}
$cases = @(
    @{States='Starting,Stopping,Error'; Code=1}
    @{States='Missing,Old,Starting,Running'; Code=0}
    @{States='Starting,Stopping,Waiting,Running'; Code=0}
    @{States='Stopping,Stopped'; Code=4}
    @{States='Starting,Replaced'; Code=3}
    @{States='ForeignRequest'; Code=3}
    @{States='Starting,ForeignRequest'; Code=3}
    @{States='Recovering'; Code=3}
    @{States='Starting'; Code=2}
    @{States='Stale'; Code=2}
    @{States='Running'; Code=2; Unknown=$true}
    @{States='Stopping,Error'; Code=1; Existing=$true}
    @{States='Running'; Code=0; Existing=$true}
)
foreach ($case in $cases) {
    $script:poll = 0
    $script:timeline = $case.States.Split(',')
    $script:presence = if ($case.Unknown) { 'Unknown' } else { 'Present' }
    $result = if ($case.Existing) {
        Wait-HotspotLaunch @{Session=$script:cliSession; RequestId=$script:cliRequest} ''
    } else { Wait-HotspotLaunch $script:previous $script:cliRequest }
    $polls = if ($case.Code -eq 2) { 90 } else { $script:timeline.Count }
    if ($script:poll -ne $polls -or $result.Code -ne $case.Code -or
        ($case.Code -in 0,1,4 -and $result.Message -cne $script:timeline[-1])) {
        throw "Incorrect startup outcome for $($case.States) at poll $script:poll ($($result.Code))"
    }
}
Write-Output "Session offline checks passed ($($modes.Count) sharing, 5 stop signals and $($cases.Count) command line scenarios)."
