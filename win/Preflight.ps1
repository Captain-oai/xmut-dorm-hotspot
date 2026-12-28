#requires -Version 5.1
# Read-only checks for the existing panel. Never create a publisher, bind a
# port, take the host lock, request elevation or invoke recovery here.
function Assert-HotspotComponents([switch]$Proxy) {
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction Stop
        $null = [Windows.Devices.WiFiDirect.WiFiDirectAdvertisementPublisher, Windows.Devices.WiFiDirect, ContentType = WindowsRuntime]
        $null = [Windows.Security.Credentials.PasswordCredential, Windows.Security.Credentials, ContentType = WindowsRuntime]
    } catch { throw '无法加载 Windows 无线热点组件。请检查系统组件和无线网卡驱动。' }
    $commands = @('Get-NetAdapter','Get-NetIPInterface','Get-NetIPAddress','Get-NetRoute',
        'Get-NetNat','New-NetNat','Get-NetFirewallRule','New-NetFirewallRule','Get-NetUDPEndpoint')
    if ($Proxy) { $commands += 'Get-NetTCPConnection' }
    foreach ($command in $commands) {
        if (!(Get-Command -Name $command -ErrorAction SilentlyContinue)) {
            throw "当前无法使用 Windows 网络组件（$command）。请联系管理员检查系统组件。"
        }
    }
}

function Get-HotspotRadioHint {
    $service = Get-Service -Name WlanSvc -ErrorAction Stop
    if ($service.Status -eq 'Stopped') { Assert-HotspotRadio 'ServiceStopped' }
    $radio = Get-HotspotRadioState
    if ($radio -eq 'NoAdapter') {
        # Use published interface types only. A missing or disabled device on
        # its own is inconclusive on PCs with more than one physical radio.
        $devices = @(Get-NetAdapter -Physical -IncludeHidden -ErrorAction Stop | Where-Object {
            $_.InterfaceType -eq 71 -or $_.NdisPhysicalMedium -in 1,9
        })
        if ($devices.Count -and !@($devices | Where-Object Status -ne 'Disabled').Count) {
            throw '电脑的无线网卡已禁用。请在 Windows 网络设置中启用 Wi-Fi 网卡后重试。'
        }
        if (@($devices | Where-Object Status -in 'Up','Disconnected').Count) {
            throw 'Windows 无线服务未识别到可用的无线网卡。请检查无线网卡驱动和 WLAN 服务。'
        }
    }
    Assert-HotspotRadio $radio
    if ($radio -eq 'Unknown') { return '无线开关状态暂时无法确认。' }
}

function Get-HotspotPortHint($State, [bool]$DnsRelay, [bool]$Proxy) {
    $hint = ''
    if ($Proxy) {
        $listeners = @(Get-NetTCPConnection -State Listen -ErrorAction Stop | Where-Object {
            $_.LocalPort -eq 8080 -and $_.LocalAddress -in @('0.0.0.0',$State.Gateway,'::')
        })
        if (@($listeners | Where-Object LocalAddress -ne '::').Count) {
            throw '代理端口 8080 已被占用。请关闭高级设置中的 HTTP 代理，或检查占用程序。'
        }
        # A wildcard IPv6 socket may also cover IPv4. The elevated host
        # rechecks and declines to bind while this listener is still present.
        if ($listeners.Count) { $hint = '代理端口 8080 可能冲突，建议关闭 HTTP 代理后再试。' }
    }
    $ports = @(67)
    if ($DnsRelay) { $ports += 53 }
    $busy = @(Get-HotspotBusyUdp $State $ports)
    if (!$busy.Count) { return $hint }
    $ics = Get-CimInstance -ClassName Win32_Service -Filter "Name='SharedAccess'" -ErrorAction Stop
    if ($ics.State -eq 'Running' -and $ics.ProcessId -and
        !@($busy | Where-Object { $_.OwningProcess -ne $ics.ProcessId }).Count) {
        return $hint + 'Windows 系统共享正在使用热点端口。开启时会复核，请先确认其他设备是否依赖共享。'
    }
    if (67 -in $busy.LocalPort) { throw '热点分配地址所需的端口 67 已被占用。请检查其他网络共享程序。' }
    throw '本机 DNS 转发端口 53 已被占用。请关闭高级设置中的本机 DNS 转发，或检查占用程序。'
}

function Get-HotspotPreflight([string]$Alias, [string]$Resolver, [switch]$DnsRelay, [switch]$Proxy) {
    $hints = @()
    $recovery = ''
    $partial = $false
    try {
        Assert-HotspotComponents -Proxy:$Proxy
        # One denied query must not hide a confirmed conflict in another check.
        foreach ($check in 'Recovery','Radio','Adapter','Uplink','Subnet','Ports','Firewall') {
            try {
                switch ($check) {
                    'Recovery' {
                        $recovery = Get-HotspotRecoveryHint
                        if ($recovery) { $hints += $recovery }
                    }
                    'Radio' {
                        $hint = Get-HotspotRadioHint
                        if ($hint) { $hints += $hint }
                    }
                    'Adapter' {
                        $cards = @(Get-ActiveWfd)
                        if ($cards.Count -gt 1) { throw '多块无线虚拟网卡正在使用，无法确认热点归属。请检查其他热点或投屏。' }
                        if ($cards.Count) { throw '无线网卡正被占用。请先关闭其他热点或无线投屏。' }
                    }
                    'Uplink' {
                        $link = Get-HotspotUplink $Alias
                        if (!$link.Ppp -or !$link.Address) { throw '请先完成校园认证并拨通宽带，再点击“检查网络”。' }
                        $null = @(Get-HotspotResolvers $link $Resolver)
                    }
                    'Subnet' {
                        # No adapter belongs to this panel yet. Index zero must
                        # never exempt a real interface from overlap checking.
                        $state = @{HotspotIndex=0; UpstreamIndex=$link.Index; Gateway='192.168.137.1'}
                        Assert-HotspotSubnetAvailable $state
                    }
                    'Ports' {
                        $hint = Get-HotspotPortHint $state $DnsRelay.IsPresent $Proxy.IsPresent
                        if ($hint) { $hints += $hint }
                    }
                    'Firewall' {
                        if ((Get-Service -Name MpsSvc -ErrorAction Stop).Status -eq 'Stopped') {
                            $hints += 'Windows 防火墙服务未运行，请联系管理员检查。'
                        }
                    }
                }
            } catch {
                if ($_.Exception.GetBaseException() -is [UnauthorizedAccessException] -or
                    $_.Exception.GetBaseException() -is [System.Security.SecurityException] -or
                    $_.Exception.GetBaseException() -is [Microsoft.Management.Infrastructure.CimException] -or
                    $_.CategoryInfo.Category -in 'PermissionDenied','SecurityError') {
                    if ($check -eq 'Uplink') {
                        return [pscustomobject]@{Phase='Unverified'; Message='暂时无法读取宽带状态，请稍后再试。热点发布能力待启动验证。'}
                    }
                    $partial = $true
                    continue
                }
                if ($check -eq 'Subnet' -and $_.Exception.Message -match '网段.*冲突') {
                    throw '热点网段与其他网络冲突。请检查其他共享、虚拟网络或 VPN 的设置，程序不会自动更改它们。'
                }
                throw
            }
        }
        if ($partial) { $hints += '部分网络状态无法读取，开启时会复核。' }
        $phase = if ($hints.Count) { 'Recheck' } else { 'Available' }
        return [pscustomobject]@{Phase=$phase; Message=('宽带已拨通。' + ($hints -join '') + '热点发布能力待启动验证。')}
    } catch {
        $message = $_.Exception.Message
        if ($recovery -like '*上次热点*') { $message += $recovery }
        return [pscustomobject]@{Phase='Error'; Message=$message}
    }
}
