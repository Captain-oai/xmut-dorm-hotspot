#requires -Version 5.1
# Exercise just the orchestration with in-memory doubles. No WinRT objects or sockets.
$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..\win'
. (Join-Path $root 'Common.ps1')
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
    public static string Mode, LastError;
    public static void CheckLeaseFile(string dir) {
        if (Mode == "EmptyRecent") throw new InvalidOperationException("lease-empty-recent");
    }
    public static void Start(string dir, int index, int mtu, string[] dns) {
        if(index != 73 || mtu != 1492 || (Mode == "Optional" || Mode == "DnsExited" ?
            dns.Length != 1 || dns[0] != "192.168.137.1" :
            dns.Length != 2 || dns[0] != "192.0.2.53" || dns[1] != "198.51.100.53"))
            throw new InvalidOperationException("Invalid DHCP parameters");
        if (Mode == "Locked") throw new InvalidOperationException("lease-unavailable");
        if (Mode == "Corrupt") throw new InvalidOperationException("lease-invalid");
        LastError = Mode == "WriteFailed" ? "lease-write-failed" : "SocketException";
        IsRunning = Mode != "DhcpFailed" && Mode != "WriteFailed";
    }
    public static void Stop() { IsRunning = false; }
}
public static class DshDnsFwd {
    public static bool IsRunning;
    public static void Start(string bind, string[] servers) {
        if (servers.Length != 2 || servers[0] != "192.0.2.53" || servers[1] != "198.51.100.53")
            throw new Exception("Missing relay fallback");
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
function Test-HostStop { return ($script:phase -eq 'Running') }
function Set-HostStatus($Phase, $Message) {
    $script:phase = $Phase
    if ($Phase -eq 'Running') { $script:ready = $true }
}
function Assert-HotspotRadio {}
function Get-HotspotWlanFailureCode([datetime]$Since, [string]$Ssid) {
    if ($script:ap.Mode -eq 'Aborted') { return '0x80342002' }
    return ''
}
function Get-ActiveWfd {
    if ($script:ap.Status -eq 'Started') { [pscustomobject]@{ifIndex=73; InterfaceGuid=$script:guid} }
}
function Test-HotspotAdapter($State,[switch]$RequireUp) { return ($RequireUp -and $script:ap.Mode -ne 'Unplugged') }
function New-HotspotPublisher($Options) { return $script:ap }
function Get-HotspotUplink([string]$Alias) {
    $script:checks++
    if ($script:checks -eq 2 -and $script:drop) { throw 'disconnected' }
    return $script:line
}
function New-HotspotNetworkState($HotspotIndex,$UpstreamIndex) {
    if ($HotspotIndex -ne 73 -or $UpstreamIndex -ne 54) { throw 'Incorrect interface' }
    # The NAT is named from the first 40 bits. Keep the full ID for the session.
    [pscustomobject]@{ HotspotGuid=''; UpstreamAlias=''; Restored=$false; Id='00443214da634adf9f0673dac3d8bca2'; NatName='HSABCDEFG2'; NatInstance='session-instance' }
}
function Enable-HotspotNetwork($State,[switch]$EnableDns,[switch]$EnableProxy,[switch]$AllowIcsPause,[scriptblock]$ConfirmIcsPause) {
    if ($State.HotspotGuid -ne $script:guid) { throw 'Expected Wi-Fi Direct identity missing' }
    if ($State.UpstreamAlias -cne $script:line.Name) { throw 'Verified PPP identity missing' }
    if ([bool]$EnableProxy -ne $script:proxy -or $AllowIcsPause -or [bool]$EnableDns -ne $script:relay) { throw 'Unexpected switch state' }
    if ($script:ap.Mode -eq 'BothFailed') { throw 'test network setup failure' }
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
    $State.Restored=$true
    $script:restored=$true
}
$tokens=$null
$errors=$null
$tree=[Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Activate-Hotspot.ps1'),[ref]$tokens,[ref]$errors)
$fn = $tree.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-SharingSession'},$false)
if (!$fn -or $errors.Count) { throw 'Cannot load isolated session function' }
. ([scriptblock]::Create($fn.Extent.Text))
$script:line=[pscustomobject]@{Name='Test'; Index=54; Address='192.0.2.9'; Mtu=1492; Dns=@('192.0.2.53','198.51.100.53')}
$modes = 'Normal','Drop','NatReplaced','DnsFailed','StartFailed','Aborted','StopThrewAfterSuccess','StopDelayed','StopFailed','BothFailed'
$modes += 'Unplugged','Optional','Locked','EmptyRecent','Corrupt','DhcpFailed','WriteFailed','DnsExited','ProxyExited'
$script:guid = [guid]::NewGuid()
foreach ($mode in $modes) {
    $script:checks = 0
    $script:natChecks = 0
    $script:ap = New-Object DummyPublisher
    $script:ap.Mode = $mode
    $script:phase = 'Starting'
    $script:ready = $false
    $script:restored = $false
    $script:drop = $mode -eq 'Drop'
    [DshDhcp]::Mode = $mode
    $script:relay = $mode -in 'DnsFailed','Optional','DnsExited'
    $script:proxy = $mode -in 'Optional','ProxyExited'
    $settings = Get-HotspotSettings -Fresh
    $settings.DnsRelay = $script:relay
    $settings.Proxy = $script:proxy
    $retry = $null
    $failure = ''
    try {
        $retry = Invoke-SharingSession $script:line $settings
    } catch {
        $failure = $_.Exception.Message
    }
    $beforeNetwork = $mode -in @('StartFailed','Aborted','EmptyRecent')
    $stopFailed = $mode -in @('StopFailed','BothFailed')
    $expectedReady = $mode -in @('Normal','Optional','StopThrewAfterSuccess','StopDelayed','StopFailed')
    if ($script:ap.StartCalls -ne [int]($mode -ne 'EmptyRecent') -or [DshDhcp]::IsRunning -or [DshDnsFwd]::IsRunning -or
        $script:restored -eq $beforeNetwork -or $script:ready -ne $expectedReady) {
        throw "Session cleanup or readiness failure in $mode. $failure"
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
Write-Output "Session offline checks passed ($($modes.Count) scenarios)."
