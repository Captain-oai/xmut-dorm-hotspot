# Read the same active routing compartment for both interface and route snapshots.
function Test-HotspotRouteUsable($Route) {
    if ($Route.State -in @('Dead','Unreachable','Invalid')) { return $false }
    if ($null -ne $Route.ValidLifetime -and [timespan]$Route.ValidLifetime -le [timespan]::Zero) { return $false }
    return $true
}

# Local route-table lookups only. Check both halves of IPv4 and disregard
# destination-specific overrides (for example a host route to the DNS server).
function Get-HotspotBestRoutes {
    foreach ($range in '1.0.0.1,64.0.0.1','192.0.2.1,203.0.113.1') {
        foreach ($address in $range.Split(',')) {
            $route = Find-NetRoute -RemoteIPAddress $address -ErrorAction SilentlyContinue |
                Where-Object { $_.DestinationPrefix -in @('0.0.0.0/0','0.0.0.0/1','128.0.0.0/1') -and (Test-HotspotRouteUsable $_) } |
                Select-Object -First 1
            if ($route) { $route; break }
        }
    }
}

function Select-HotspotUplink($Links, $Routes, [string]$Alias, $BestRoutes = @()) {
    $ppp = @($Links | Where-Object { $_.Ppp -and $_.ConnectionState -ne 'Disconnected' -and (!$Alias -or $_.Name -eq $Alias) })
    if ($ppp.Count -eq 0) { throw '未找到匹配的宽带 IPv4 接口。请确认拨号已完成，高级设置中的连接名称可留空。' }
    if ($ppp.Count -gt 1) { throw '检测到多条拨号连接，请在高级设置填写要共享的宽带名称。' }
    $target = $ppp[0]
    $byIndex = @{}
    foreach ($link in $Links) { $byIndex[[int]$link.Index] = $link }
    $candidates = @()
    $unresolved = @()
    foreach ($route in $Routes) {
        if ($route.DestinationPrefix -notin @('0.0.0.0/0','0.0.0.0/1','128.0.0.0/1') -or !(Test-HotspotRouteUsable $route)) { continue }
        $index = [int]$route.InterfaceIndex
        $link = $byIndex[$index]
        if ($link -and $link.ConnectionState -eq 'Disconnected') { continue }
        if (!$link -or ($route.InterfaceAlias -and $route.InterfaceAlias -ne $link.Name)) {
            $unresolved += $index
            continue
        }
        if ($route.DestinationPrefix -ne '0.0.0.0/0') {
            if ($link.Index -ne $target.Index) { throw "检测到「$($link.Name)」接管大范围路由。请确认电脑的网络出口。" }
            continue
        }
        $candidates += [pscustomobject]@{Index=$link.Index; Name=$link.Name; Cost=([long]$route.RouteMetric + [long]$link.Metric)}
    }
    $own = $candidates | Where-Object { $_.Index -eq $target.Index } | Sort-Object Cost | Select-Object -First 1
    if (!$own) { throw '拨号连接没有 IPv4 默认路由，请先完成宽带拨号。' }
    $other = $candidates | Where-Object { $_.Index -ne $target.Index -and $_.Cost -le $own.Cost } | Sort-Object Cost | Select-Object -First 1
    $confirmed = @($BestRoutes).Count -eq 2 -and @($BestRoutes | Where-Object { $_.InterfaceIndex -ne $target.Index }).Count -eq 0
    if ($other -and ($other.Cost -lt $own.Cost -or !$confirmed)) {
        throw "「$($other.Name)」的默认路由优先级更高或相同。请确认「$($target.Name)」是首选出口，再开启共享。"
    }
    if ($unresolved.Count -and !$confirmed) {
        $unknown = ($unresolved | Sort-Object -Unique) -join '、'
        throw "宽带已拨通，但路由与接口不一致（接口编号 $unknown）。无法确认出口，请检查其他网卡或虚拟网络。"
    }
    return $target
}

function Get-HotspotSnapshot {
    if (!('RasBroadband' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'RasBroadband.cs') }
    $broadband = @([RasBroadband]::GetNames())
    if (!$broadband.Count) { throw 'Windows 当前没有已连接的 PPPoE 宽带。请先完成校园认证，再从 Windows 拨号。' }
    $interfaces = @(Get-NetIPInterface -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop)
    $cards = [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()
    $links = foreach ($item in $interfaces) {
        $ppp = $item.ConnectionState -eq 'Connected' -and $broadband -contains $item.InterfaceAlias
        $ip = $null
        $dns = @()
        if ($ppp) {
            $card = $cards | Where-Object { $_.Name -eq $item.InterfaceAlias -and $_.OperationalStatus -eq 'Up' } | Select-Object -First 1
            if ($card) {
                $properties = $card.GetIPProperties()
                $ip = $properties.UnicastAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
                $dns = @($properties.DnsAddresses | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | ForEach-Object { $_.ToString() })
            }
            if (!$ip) {
                $ip = Get-NetIPAddress -InterfaceIndex $item.InterfaceIndex -AddressFamily IPv4 -AddressState Preferred -ErrorAction SilentlyContinue |
                    Select-Object -First 1 @{Name='Address';Expression={$_.IPAddress}}
            }
            if (!$dns.Count) {
                $dns = @((Get-DnsClientServerAddress -InterfaceIndex $item.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses)
            }
        }
        [pscustomobject]@{Name=$item.InterfaceAlias; Index=[int]$item.InterfaceIndex; Ppp=[bool]($ppp -and $ip); ConnectionState=$item.ConnectionState
            Address=[string]$ip.Address; Metric=[long]$item.InterfaceMetric; Mtu=[long]$item.NlMtu; Dns=$dns}
    }
    $routes = Get-NetRoute -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
    return [pscustomobject]@{Links=@($links); Routes=@($routes)}
}

function Get-HotspotUplink([string]$Alias) {
    # RAS, adapter state and route changes do not necessarily arrive together.
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        try {
            $snapshot = Get-HotspotSnapshot
            try { return Select-HotspotUplink $snapshot.Links $snapshot.Routes $Alias }
            catch {
                if ($attempt -lt 2) { throw }
                $best = @(Get-HotspotBestRoutes)
                return Select-HotspotUplink $snapshot.Links $snapshot.Routes $Alias $best
            }
        } catch {
            if ($attempt -eq 2) { throw }
            Start-Sleep -Milliseconds 400
        }
    }
}

function Get-HotspotResolvers($Link, [string]$Override) {
    if ($Override) { $servers = @($Override) } else { $servers = @($Link.Dns) }
    $usable = @($servers | Where-Object { Test-UsableDns $_ } | Select-Object -Unique | Select-Object -First 2)
    if (!$usable.Count) { throw '拨号连接未提供可用的 IPv4 DNS，请在高级设置填写宽带运营商提供的 DNS。' }
    return $usable
}

function Get-HotspotMtu([long]$Mtu) {
    if ($Mtu -ge 576 -and $Mtu -le 1500) { return [int]$Mtu }
    return 0
}
