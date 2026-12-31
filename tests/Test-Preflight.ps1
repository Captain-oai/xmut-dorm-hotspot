#requires -Version 5.1
# Every network operation in this suite is a local test double.
$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..\win'
foreach ($file in 'Common','Wireless','NetworkState','Recovery','Upstream','Preflight') { . (Join-Path $root "$file.ps1") }
function Get-HotspotStoredValue {
    if ($case -in 'Limited','Permission') { throw [UnauthorizedAccessException]::new() }
    if ($case -eq 'SpoofJournal') { throw '上次热点未恢复，宽带未连接。' }
}
function Get-HotspotRecoveryRecord {
    if ($case -in 'Journal','JournalNoPpp') { return @{Version=1; Id='synthetic'} }
}
function Get-NetNat {
    if ($case -eq 'Nat') { return @{Name='Other'} }
}
function Get-HotspotRecoveryRules {}
function Get-HotspotRadioState {
    if ($case -in 'Unknown','SoftwareOff','HardwareOff','NoAdapter','ServiceStopped') { return $case }
    if ($case -in 'Disabled','Driver') { return 'NoAdapter' }
    return 'On'
}
function Get-NetAdapter {
    param([switch]$IncludeHidden,[switch]$Physical,$ErrorAction)
    if ($case -eq 'Denied') { throw [UnauthorizedAccessException]::new() }
    if ($case -eq 'Driver') { [pscustomobject]@{HardwareInterface=$true;InterfaceType=71;Status='Disconnected'} }
    if ($case -eq 'Disabled') { [pscustomobject]@{HardwareInterface=$true;InterfaceType=71;Status='Disabled'} }
    if ($case -in 'Busy','Multi') { [pscustomobject]@{Status='Up'; ComponentID='vwifimp_wfd'} }
    if ($case -eq 'Multi') { [pscustomobject]@{Status='Up'; PnPDeviceID='vwifimp_wfd\foo'} }
}
function Get-Service($Name,$ErrorAction) {
    if ($Name -eq 'WlanSvc' -and $case -eq 'WlanStopped') { return @{Status='Stopped'} }
    if ($Name -eq 'MpsSvc' -and $case -eq 'FirewallStopped') { return @{Status='Stopped'} }
    return @{Status='Running'}
}
function Assert-HotspotComponents([switch]$Proxy, [hashtable]$Evidence) {
    if ($case -eq 'Missing') { Stop-HotspotPreflight $Evidence Components '缺少热点所需的 Windows 组件。' }
}
function Start-Sleep { param($Milliseconds) }
function Find-NetRoute {}
function Get-HotspotSnapshot([hashtable]$Evidence) {
    if ($case -in 'NoPpp','JournalNoPpp') {
        $Evidence.Broadband = 'Disconnected'
        $Evidence.ReasonCode = 'NoBroadband'
        throw '请先拨通宽带。'
    }
    if ($case -eq 'Spoof') { throw '请先拨通宽带。' }
    if ($case -eq 'UplinkDenied') { throw [UnauthorizedAccessException]::new() }
    $Evidence.Broadband = 'Connected'
    $line = @{Ppp=$true;Name='Test';Index=13;Address='192.0.2.1';Dns=@('192.0.2.53');Metric=10}
    if ($case -in 'Dns','DnsUnreadable') { $line.Dns = @(); $line.DnsUnverified = $case -eq 'DnsUnreadable' }
    if ($case -eq 'NoIdentity') { $line.Forwarding='Disabled' }
    if ($case -eq 'NoWrite') { $line.Forwarding='Enabled' }
    if ($case -eq 'PendingIp') { $line.Ppp = $false }
    if ($case -eq 'MissingDns') { $line.Dns = $null }
    $links = @($line)
    $routes = @(@{DestinationPrefix='0.0.0.0/0';InterfaceIndex=13;RouteMetric=10})
    if ($case -in 'MultiPpp','OtherRoute') {
        $links += @{Ppp=($case -eq 'MultiPpp');Index=14;Name='Other';Metric=1}
        $routes += @{DestinationPrefix='0.0.0.0/0';InterfaceIndex=14;RouteMetric=1}
    }
    return @{Links=$links; Routes=$routes}
}
function Get-NetIPInterface {
    if ($case -eq 'Stale') { [pscustomobject]@{ConnectionState='Disconnected';InterfaceIndex=80} }
    if ($case -eq 'LostUplink') { [pscustomobject]@{ConnectionState='Disconnected';InterfaceIndex=13} }
}
function Get-NetRoute {
    if ($case -in 'Route','Stale') { [pscustomobject]@{InterfaceIndex=80;DestinationPrefix='192.168.0.0/16'} }
    if ($case -eq 'SpoofSubnet') { throw '网段冲突' }
    if ($case -eq 'RouteDenied') { throw [UnauthorizedAccessException]::new() }
}
function Get-NetIPAddress {
    if ($case -eq 'Subnet') { [pscustomobject]@{InterfaceIndex=81;IPAddress='192.168.137.2';PrefixLength=24} }
}
function Get-NetUDPEndpoint {
    if ($case -eq 'PortsDenied') { throw [UnauthorizedAccessException]::new() }
    if ($case -in 'Udp','Ics','Limited') { [pscustomobject]@{LocalPort=67;LocalAddress='0.0.0.0';OwningProcess=25} }
    if ($case -in 'Default','DnsRelay') { [pscustomobject]@{LocalPort=53;LocalAddress='192.168.137.1';OwningProcess=25} }
}
function Get-NetTCPConnection {
    if ($case -eq 'ProxyV6') { return [pscustomobject]@{LocalPort=8080;LocalAddress='::'} }
    if ($case -ne 'Proxy') { throw 'Proxy must be opt-in' }
    [pscustomobject]@{LocalPort=8080;LocalAddress='0.0.0.0'}
}
function Get-CimInstance {
    if ($case -eq 'Ics') { return @{State='Running';ProcessId=25} }
    return @{State='Stopped';ProcessId=0}
}
function New-HotspotPublisher { throw 'Publisher must never be constructed' }
function Invoke-HotspotRecovery { throw 'Recovery must never run' }
function Write-HotspotJson { throw 'Unexpected write' }
$cases = @{
    NoIdentity='Recheck/UplinkIdentity/核对宽带接口身份'; NoWrite='Available/Ready/待启动验证'
    Default='Available/Ready/待启动验证'; Stale='Available/Ready/待启动验证'; Unknown='Recheck/Unknown/无线.*待启动验证'
    HardwareOff='Error/WifiDevice/硬件开关'; SoftwareOff='Error/WifiOff/Wi-Fi 开关'; NoAdapter='Error/WifiDevice/可用的无线网卡'
    ServiceStopped='Error/WifiDevice/WLAN'; WlanStopped='Error/WifiDevice/WLAN'; Missing='Error/Components/组件'; Disabled='Error/WifiDevice/禁用'
    Busy='Error/Conflict/占用'; Multi='Error/Conflict/多块'; NoPpp='Error/NoBroadband/拨通宽带'; Dns='Error/NoDns/DNS'
    Nat='Error/Conflict/WinNAT'; Subnet='Error/Conflict/网段'; Route='Error/Conflict/网段'; Journal='Recheck/Recovery/上次热点记录'
    Udp='Error/Conflict/端口'; Ics='Recheck/SharedAccess/系统共享'; DnsRelay='Error/Conflict/53'; Proxy='Error/Conflict/8080'
    Denied='Recheck/Permission/待启动验证'; RouteDenied='Recheck/Permission/待启动验证'; PortsDenied='Recheck/Permission/待启动验证'
    Limited='Error/Conflict/端口'; Driver='Error/WifiDevice/驱动'; FirewallStopped='Recheck/Components/防火墙'
    UplinkDenied='Unverified/Permission/读取宽带'; JournalNoPpp='Error/NoBroadband/拨通宽带.*上次热点记录'; ProxyV6='Recheck/ProxyPort/8080'
    MultiPpp='Error/UplinkConflict/多条'; OtherRoute='Error/UplinkConflict/优先级'; LostUplink='Error/UplinkConflict/已断开'
    Permission='Recheck/Permission/权限'; DnsUnreadable='Error/Unknown/暂时无法确认'
    MissingDns='Error/Unknown/暂时无法确认'; PendingIp='Error/Unknown/未找到'; AliasMismatch='Error/UplinkConflict/未找到'
    Spoof='Error/Unknown/拨通宽带'; SpoofJournal='Error/Unknown/上次热点'; SpoofSubnet='Error/Unknown/网段冲突'
}
foreach ($case in $cases.Keys) {
    $target = if ($case -eq 'AliasMismatch') { 'Other' } else { '' }
    $answer = @(Get-HotspotPreflight -Alias $target -DnsRelay:($case -eq 'DnsRelay') -Proxy:($case -in 'Proxy','ProxyV6'))
    $phase, $reason, $pattern = $cases[$case].Split('/')
    if ($answer.Count -ne 1 -or $answer[0].Phase -cne $phase -or $answer[0].Message -notmatch $pattern -or
        $answer[0].ReasonCode -cne $reason) {
        throw "$case expected $phase / $reason / $pattern. Actual: $($answer[0].Phase) $($answer[0].ReasonCode) $($answer[0].Message)"
    }
    $wifi = if ($case -in 'Unknown','Nat','SpoofJournal') { 'Unknown' }
        elseif ($reason -eq 'WifiOff') { 'Off' } elseif ($reason -eq 'WifiDevice') { 'Unavailable' } else { 'On' }
    $ppp = if ($reason -eq 'NoBroadband') { 'Disconnected' }
        elseif ($case -in 'Busy','Multi','Nat','SpoofJournal','Spoof','UplinkDenied','LostUplink' -or
            $reason -in 'WifiDevice','WifiOff') { 'Unknown' } else { 'Connected' }
    if ($answer[0].Wifi -cne $wifi -or $answer[0].Broadband -cne $ppp) {
        throw "$case expected $wifi / $ppp. Actual: $($answer[0].Wifi) / $($answer[0].Broadband)"
    }
}
# Warm up the same exception path, then inject plain user-controlled text.
foreach ($case in @('Permission','SpoofJournal') * 3) {
    $expected = if ($case -eq 'Permission') { 'Permission' } else { 'Unknown' }
    if ((Get-HotspotPreflight).ReasonCode -ne $expected) { throw 'Recovery hint leaked a previous failure category' }
}
Write-Output "Preflight checks passed ($($cases.Count) simulations)."
