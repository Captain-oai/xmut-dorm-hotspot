#requires -Version 5.1
# Every network operation in this suite is a local test double.
$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..\win'
foreach ($file in 'Common','Wireless','NetworkState','Upstream','Preflight') { . (Join-Path $root "$file.ps1") }
function Get-HotspotRecoveryHint {
    if ($case -eq 'Nat') { throw '已有其他或无法确认归属的 WinNAT 配置。' }
    if ($case -in 'Journal','JournalNoPpp') { return '上次热点记录待核对。' }
    if ($case -eq 'Limited') { return '当前权限不足，开启时将以管理员权限核对共享配置。' }
}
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
function Assert-HotspotComponents { if ($case -eq 'Missing') { throw '缺少热点所需的 Windows 组件。' } }
function Get-HotspotUplink($Alias) {
    if ($case -in 'NoPpp','JournalNoPpp') { throw '请先拨通宽带。' }
    if ($case -eq 'UplinkDenied') { throw [UnauthorizedAccessException]::new() }
    if ($case -eq 'Dns') { return @{Ppp=$true;Index=13;Address='192.0.2.1';Dns=@()} }
    return @{Ppp=$true;Index=13;Address='192.0.2.1';Dns=@('192.0.2.53')}
}
function Get-NetIPInterface { if ($case -eq 'Stale') { [pscustomobject]@{ConnectionState='Disconnected';InterfaceIndex=80} } }
function Get-NetRoute {
    if ($case -in 'Route','Stale') { [pscustomobject]@{InterfaceIndex=80;DestinationPrefix='192.168.0.0/16'} }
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
    Default='Available/待启动验证'; Stale='Available/待启动验证'; Unknown='Recheck/无线.*待启动验证'
    HardwareOff='Error/硬件开关'; SoftwareOff='Error/Wi-Fi 开关'; NoAdapter='Error/可用的无线网卡'
    ServiceStopped='Error/WLAN'; WlanStopped='Error/WLAN'; Missing='Error/组件'; Disabled='Error/禁用'
    Busy='Error/占用'; Multi='Error/多块'; NoPpp='Error/拨通宽带'; Dns='Error/DNS'
    Nat='Error/WinNAT'; Subnet='Error/网段'; Route='Error/网段'; Journal='Recheck/上次热点记录'
    Udp='Error/端口'; Ics='Recheck/系统共享'; DnsRelay='Error/53'; Proxy='Error/8080'
    Denied='Recheck/待启动验证'; RouteDenied='Recheck/待启动验证'; PortsDenied='Recheck/待启动验证'
    Limited='Error/端口'; Driver='Error/驱动'; FirewallStopped='Recheck/防火墙'
    UplinkDenied='Unverified/读取宽带'; JournalNoPpp='Error/拨通宽带.*上次热点记录'; ProxyV6='Recheck/8080'
}
foreach ($case in $cases.Keys) {
    $answer = @(Get-HotspotPreflight -DnsRelay:($case -eq 'DnsRelay') -Proxy:($case -in 'Proxy','ProxyV6'))
    $phase, $pattern = $cases[$case].Split('/')
    if ($answer.Count -ne 1 -or $answer[0].Phase -ne $phase -or $answer[0].Message -notmatch $pattern) {
        throw "$case expected $phase / $pattern. Actual: $($answer[0].Phase) $($answer[0].Message)"
    }
}
Write-Output "Preflight checks passed ($($cases.Count) simulations)."
