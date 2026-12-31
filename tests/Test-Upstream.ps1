#Requires -Version 5.1
# Synthetic links, routes and DNS only. No adapters, credentials or settings files are read.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\win\Common.ps1')
. (Join-Path $PSScriptRoot '..\win\Upstream.ps1')

$script:checks = 0
function Assert-UpstreamCheck([bool]$Passed, [string]$Label) {
    if (!$Passed) { throw "Upstream check failed: $Label" }
    $script:checks++
}
function Assert-UpstreamError([scriptblock]$Test, [string]$Expected) {
    try { $null = & $Test }
    catch {
        $message = $_.Exception.Message
        Assert-UpstreamCheck ($message.Contains($Expected)) "expected '$Expected', got '$message'"
        return
    }
    throw "Expected an error containing '$Expected'"
}
function New-FakeRoute([int]$Index, [long]$Metric, [string]$Prefix = '0.0.0.0/0', [string]$State = 'Alive') {
    [pscustomobject]@{ InterfaceIndex=$Index; RouteMetric=$Metric; DestinationPrefix=$Prefix; State=$State }
}

# Interface metric and route metric both contribute to the selected default.
$wifi = [pscustomobject]@{ Name='Wi-Fi'; Index=1; Metric=35; Ppp=$false }
$line = [pscustomobject]@{ Name='Test PPP'; Index=2; Metric=10; Ppp=$true }
$extra = [pscustomobject]@{ Name='Other PPP'; Index=3; Metric=50; Ppp=$true }
$links = @($wifi, $line)
$default = New-FakeRoute 2 20
$routes = @((New-FakeRoute 1 1), $default)
Assert-UpstreamCheck ((Select-HotspotUplink $links $routes).Index -eq 2) 'combined metric beats first profile'
Assert-UpstreamCheck ((Select-HotspotUplink ($links + $extra) $routes 'Test PPP').Index -eq 2) 'explicit PPP alias'
Assert-UpstreamCheck ((Select-HotspotUplink $links @((New-FakeRoute 2 80), $default, (New-FakeRoute 1 1))).Index -eq 2) 'best same-interface route'
Assert-UpstreamCheck ((Select-HotspotUplink $links ($routes + (New-FakeRoute 2 1 '0.0.0.0/1'))).Index -eq 2) 'own wide route'
Assert-UpstreamCheck ((Select-HotspotUplink $links ($routes + (New-FakeRoute 1 1 '0.0.0.0/1' 'Dead'))).Index -eq 2) 'dead route ignored'
Assert-UpstreamCheck ((Select-HotspotUplink $links ($routes + (New-FakeRoute 98 1 '192.0.2.0/24'))).Index -eq 2) 'unrelated narrow route'
Assert-UpstreamError { Select-HotspotUplink @($wifi) $routes } '未找到'
Assert-UpstreamError { Select-HotspotUplink $links $routes 'Wi-Fi' } '未找到'
Assert-UpstreamError { Select-HotspotUplink $links $routes 'Test*' } '未找到'
Assert-UpstreamError { Select-HotspotUplink ($links + $extra) $routes } '多条'
Assert-UpstreamError { Select-HotspotUplink $links @() } '没有 IPv4 默认路由'
Assert-UpstreamError { Select-HotspotUplink $links @((New-FakeRoute 2 1 -State 'Dead')) } '没有 IPv4 默认路由'
Assert-UpstreamError { Select-HotspotUplink $links ($routes + (New-FakeRoute 98 2)) } '接口不一致'
Assert-UpstreamError { Select-HotspotUplink $links @((New-FakeRoute 2 26), (New-FakeRoute 1 1)) } '优先级'
Assert-UpstreamError { Select-HotspotUplink $links @((New-FakeRoute 2 27), (New-FakeRoute 1 1)) } '优先级'
foreach ($prefix in '0.0.0.0/1','128.0.0.0/1') {
    Assert-UpstreamError { Select-HotspotUplink $links ($routes + (New-FakeRoute 1 1 $prefix)) } '大范围路由'
}

foreach ($mtu in 576,1280,1480,1492,1500) {
    Assert-UpstreamCheck ((Get-HotspotMtu $mtu) -eq $mtu) "accept MTU $mtu"
}
foreach ($mtu in -1,0,575,1501,9000,4294967295) {
    Assert-UpstreamCheck ((Get-HotspotMtu $mtu) -eq 0) "omit invalid MTU $mtu"
}

foreach ($dns in '192.0.2.53','198.51.100.53','10.0.0.53') {
    Assert-UpstreamCheck (Test-UsableDns $dns) "accept DNS $dns"
}
foreach ($dns in '','::1','resolver.example','192.0.2','192.0.2.999','192.0.2.03','0.0.0.0',
    '127.0.0.1','169.254.1.1','192.168.137.1','192.168.137.23','224.0.0.1','255.255.255.255') {
    Assert-UpstreamCheck (!(Test-UsableDns $dns)) "reject DNS $dns"
}
$withDns = [pscustomobject]@{ Dns=@('::1','192.0.2.53','198.51.100.53','203.0.113.53') }
Assert-UpstreamCheck ((@(Get-HotspotResolvers $withDns) -join ',') -eq '192.0.2.53,198.51.100.53') 'first two usable DNS in order'
Assert-UpstreamCheck ((@(Get-HotspotResolvers $withDns '203.0.113.53') -join ',') -eq '203.0.113.53') 'explicit DNS override'
Assert-UpstreamError { Get-HotspotResolvers $withDns '127.0.0.1' } 'IPv4 DNS'
Assert-UpstreamError { Get-HotspotResolvers ([pscustomobject]@{Dns=@()}) } 'IPv4 DNS'
Assert-UpstreamError { Get-HotspotResolvers ([pscustomobject]@{Dns=@('::1','192.168.137.1')}) } 'IPv4 DNS'
$withDns.Dns = @('192.0.2.53','192.0.2.53','198.51.100.53')
Assert-UpstreamCheck ((@(Get-HotspotResolvers $withDns) -join ',') -eq '192.0.2.53,198.51.100.53') 'a duplicate must not displace the backup DNS'

# Windows may leave active-store routes when the corresponding device has gone down.
$gone = [pscustomobject]@{Name='Offline'; Index=4; Ppp=$false; Metric=0; ConnectionState='Disconnected'}
foreach ($prefix in '0.0.0.0/0','0.0.0.0/1','128.0.0.0/1') {
    $ghost = New-FakeRoute 4 0 $prefix
    Assert-UpstreamCheck ((Select-HotspotUplink ($links + $gone) ($routes + $ghost)).Index -eq 2) "offline interface $prefix"
    $ghost = New-FakeRoute 99 0 $prefix 'Unreachable'
    Assert-UpstreamCheck ((Select-HotspotUplink $links ($routes + $ghost)).Index -eq 2) "unreachable $prefix"
    $expired = New-FakeRoute 99 0 $prefix
    $expired | Add-Member -NotePropertyName ValidLifetime -NotePropertyValue ([TimeSpan]::Zero)
    Assert-UpstreamCheck ((Select-HotspotUplink $links ($routes + $expired)).Index -eq 2) "expired $prefix"
}
$lostPpp = [pscustomobject]@{Name='Offline PPP'; Index=2; Ppp=$true; Metric=0; ConnectionState='Disconnected'}
Assert-UpstreamError { Select-HotspotUplink @($lostPpp) $routes } '未找到'
$orphan = New-FakeRoute 99 0
$proof = @($default, $default)
$ambiguous = @($default,$orphan)
Assert-UpstreamError { Select-HotspotUplink $links $ambiguous '' @($default) } '接口不一致'
Assert-UpstreamError { Select-HotspotUplink $links $ambiguous '' @($default,$routes[0]) } '接口不一致'
Assert-UpstreamCheck ((Select-HotspotUplink $links $ambiguous '' $proof).Index -eq 2) 'confirmed PPP with stale orphan'
$equal = @((New-FakeRoute 2 26), (New-FakeRoute 1 1))
Assert-UpstreamCheck ((Select-HotspotUplink $links $equal '' $proof).Index -eq 2) 'OS breaks metric tie in favor of PPP'
Assert-UpstreamError { Select-HotspotUplink $links $equal '' @($default,$routes[0]) } '优先级'
$virtual = [pscustomobject]@{Name='Virtual'; Index=5; Ppp=$false; Metric=$null; ConnectionState='Connected'}
Assert-UpstreamError { Select-HotspotUplink ($links + $virtual) ($routes + (New-FakeRoute 5 0)) '' $proof } 'Virtual'

# Retry the live wrapper with scripted snapshots. Never query a real interface.
$script:seen = 0
$script:lookups = 0
function Start-Sleep { param($Milliseconds) }
# The last RAS observation, not an earlier retry, determines the result.
function Get-HotspotBroadbandNames {
    if ($script:serveLine) { return 'Test PPP' }
    $script:rasReads++
    if ($script:rasReads -eq $script:failRead) { throw 'simulated read failure' }
}
$script:rasReads = 0
$script:failRead = 1
$proof = @{}
Assert-UpstreamError { Get-HotspotUplink -Evidence $proof } '没有已连接'
Assert-UpstreamCheck ($script:rasReads -eq 3 -and $proof.ReasonCode -ceq 'NoBroadband' -and $proof.Broadband -ceq 'Disconnected') 'confirmed empty RAS list'
$script:rasReads = 0
$script:failRead = 3
Assert-UpstreamError { Get-HotspotUplink -Evidence $proof } 'simulated read failure'
Assert-UpstreamCheck ($script:rasReads -eq 3 -and $proof.ReasonCode -ceq 'Unknown' -and $proof.Broadband -ceq 'Unknown') 'discard previous RAS evidence on failed read'

# Exercise the real snapshot builder with a controlled adapter table. Never
# combine a same-name card's GUID, address or DNS with another IPv4 index.
$script:serveLine = $true
function Get-NetIPInterface { return @{InterfaceAlias='Test PPP'; InterfaceIndex=2; ConnectionState='Connected'; Forwarding='Disabled'} }
function Get-NetRoute { return $default }
function Get-NetIPAddress { return [pscustomobject]@{IPAddress='192.0.2.7'} }
function Get-DnsClientServerAddress { return @{ServerAddresses=@('192.0.2.53')} }
function Get-HotspotInterfaceSnapshot { $script:adapters }
$props = [pscustomobject]@{Index=2; UnicastAddresses=@(@{Address=[ipaddress]'192.0.2.5'}); DnsAddresses=@([ipaddress]'192.0.2.54')}
$props | Add-Member ScriptMethod GetIPv4Properties { return @{Index=$this.Index} }
$card = [pscustomobject]@{Name='Test PPP'; OperationalStatus='Up'; Id=[guid]::NewGuid().ToString('D'); Properties=$props}
$card | Add-Member ScriptMethod GetIPProperties { return $this.Properties }
$script:adapters = @($card)
$chosen = Get-HotspotUplink
Assert-UpstreamCheck ($chosen.InterfaceGuid -ceq ([guid]$card.Id).ToString('B') -and $chosen.Address -eq '192.0.2.5' -and
    $chosen.Dns[0] -eq '192.0.2.54' -and $chosen.Forwarding -eq 'Disabled') 'capture exact PPP identity and IPv4 data'
$props.Index = 99
$chosen = Get-HotspotUplink
Assert-UpstreamCheck (!$chosen.InterfaceGuid -and $chosen.Address -eq '192.0.2.7' -and $chosen.Dns[0] -eq '192.0.2.53') 'wrong interface index'
$props.Index = 2
$script:adapters = @($card,$card)
Assert-UpstreamCheck (!(Get-HotspotUplink).InterfaceGuid) 'ambiguous network identity'
$script:adapters = @($card)
foreach ($badId in '', 'not-a-guid', [guid]::Empty) {
    $card.Id = $badId
    Assert-UpstreamCheck (!(Get-HotspotUplink).InterfaceGuid) 'missing or invalid network identity'
}

# No connection probes and no fallback to an unrequested resolver.
$noDns = @{Dns=@(); DnsUnverified=$true}
Assert-UpstreamError { Get-HotspotResolvers $noDns -Evidence $proof } '暂时无法确认'
Assert-UpstreamCheck ($proof.ReasonCode -ceq 'Unknown') 'unreadable DNS is inconclusive'
Assert-UpstreamCheck ((Get-HotspotResolvers $noDns '192.0.2.53') -eq '192.0.2.53') 'explicit override after failed DNS read'
Assert-UpstreamError { Get-HotspotResolvers $noDns '127.0.0.1' -Evidence $proof } '高级设置'
Assert-UpstreamCheck ($proof.ReasonCode -ceq 'Unknown') 'invalid manual override is not missing broadband DNS'
$noDns.DnsUnverified=$false
Assert-UpstreamError { Get-HotspotResolvers $noDns -Evidence $proof } '未提供'
Assert-UpstreamCheck ($proof.ReasonCode -ceq 'NoDns') 'verified empty resolver list'

function Get-HotspotSnapshot([hashtable]$Evidence) {
    $script:seen++
    if ($script:seen -le $script:stale) { return [pscustomobject]@{ Links=$links; Routes=$ambiguous } }
    return [pscustomobject]@{ Links=$links; Routes=$routes }
}
function Find-NetRoute($RemoteIPAddress, $ErrorAction) {
    $script:lookups++
    if ($script:split -and $RemoteIPAddress -like '192.*') { return $routes[0] }
    return $default
}
$script:stale=1
Assert-UpstreamCheck ((Get-HotspotUplink).Index -eq 2 -and $script:seen -eq 2 -and $script:lookups -eq 0) 'transient stale table resolves'
$script:seen=0
$script:stale=3
Assert-UpstreamCheck ((Get-HotspotUplink).Index -eq 2 -and $script:seen -eq 3 -and $script:lookups -eq 2) 'persistent stale route confirmed by OS'
$script:seen=0
$script:split=$true
Assert-UpstreamError { Get-HotspotUplink -Evidence $proof } '接口不一致'
Assert-UpstreamCheck ($proof.ReasonCode -ceq 'UplinkConflict') 'persistent routing conflict differs from a failed RAS query'
Write-Output "Upstream offline checks passed ($script:checks)"
