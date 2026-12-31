#requires -Version 5.1
# Read-only checks for the existing panel. Never create a publisher, bind a
# port, take the host lock, request elevation or invoke recovery here.
# Each branch records its own evidence. In particular, never infer an action
# from a provider's localized message (which may include user-controlled text).
function Stop-HotspotPreflight([hashtable]$Evidence, [string]$ReasonCode, [string]$Message) {
    if ($Evidence) { $Evidence.ReasonCode = $ReasonCode }
    throw $Message
}

function Assert-HotspotComponents([switch]$Proxy, [hashtable]$Evidence) {
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction Stop
        $null = [Windows.Devices.WiFiDirect.WiFiDirectAdvertisementPublisher, Windows.Devices.WiFiDirect, ContentType = WindowsRuntime]
        $null = [Windows.Security.Credentials.PasswordCredential, Windows.Security.Credentials, ContentType = WindowsRuntime]
    } catch { Stop-HotspotPreflight $Evidence Components '无法加载 Windows 无线热点组件。请检查系统组件和无线网卡驱动。' }
    $commands = @('Get-NetAdapter','Get-NetIPInterface','Get-NetIPAddress','Get-NetRoute',
        'Get-NetNat','New-NetNat','Get-NetFirewallRule','New-NetFirewallRule','Get-NetUDPEndpoint')
    if ($Proxy) { $commands += 'Get-NetTCPConnection' }
    foreach ($command in $commands) {
        if (!(Get-Command -Name $command -ErrorAction SilentlyContinue)) {
            Stop-HotspotPreflight $Evidence Components "当前无法使用 Windows 网络组件（$command）。请联系管理员检查系统组件。"
        }
    }
}

function Get-HotspotRadioHint([hashtable]$Evidence = @{}) {
    $service = Get-Service -Name WlanSvc -ErrorAction Stop
    $radio = if ($service.Status -eq 'Stopped') { 'ServiceStopped' } else { Get-HotspotRadioState }
    if ($radio -eq 'On') { $Evidence.Wifi = 'On' }
    elseif ($radio -eq 'SoftwareOff') { $Evidence.Wifi = 'Off'; $Evidence.ReasonCode = 'WifiOff' }
    elseif ($radio -in 'NoAdapter','ServiceStopped','HardwareOff') {
        $Evidence.Wifi = 'Unavailable'
        $Evidence.ReasonCode = 'WifiDevice'
    }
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

function Get-HotspotPortHint($State, [bool]$DnsRelay, [bool]$Proxy, [hashtable]$Evidence = @{}) {
    $hint = ''
    if ($Proxy) {
        $listeners = @(Get-NetTCPConnection -State Listen -ErrorAction Stop | Where-Object {
            $_.LocalPort -eq 8080 -and $_.LocalAddress -in @('0.0.0.0',$State.Gateway,'::')
        })
        if (@($listeners | Where-Object LocalAddress -ne '::').Count) {
            Stop-HotspotPreflight $Evidence Conflict '代理端口 8080 已被占用。请关闭高级设置中的 HTTP 代理，或检查占用程序。'
        }
        # A wildcard IPv6 socket may also cover IPv4. The elevated host
        # rechecks and declines to bind while this listener is still present.
        if ($listeners.Count) {
            $Evidence.ReasonCode = 'ProxyPort'
            $hint = '代理端口 8080 可能冲突，建议关闭 HTTP 代理后再试。'
        }
    }
    $ports = @(67)
    if ($DnsRelay) { $ports += 53 }
    $busy = @(Get-HotspotBusyUdp $State $ports)
    if (!$busy.Count) { return $hint }
    $ics = Get-CimInstance -ClassName Win32_Service -Filter "Name='SharedAccess'" -ErrorAction Stop
    if ($ics.State -eq 'Running' -and $ics.ProcessId -and
        !@($busy | Where-Object { $_.OwningProcess -ne $ics.ProcessId }).Count) {
        $Evidence.ReasonCode = 'SharedAccess'
        return $hint + 'Windows 系统共享正在使用热点端口。开启时会复核，请先确认其他设备是否依赖共享。'
    }
    if (67 -in $busy.LocalPort) { Stop-HotspotPreflight $Evidence Conflict '热点分配地址所需的端口 67 已被占用。请检查其他网络共享程序。' }
    Stop-HotspotPreflight $Evidence Conflict '本机 DNS 转发端口 53 已被占用。请关闭高级设置中的本机 DNS 转发，或检查占用程序。'
}

function Get-HotspotPreflight([string]$Alias, [string]$Resolver, [switch]$DnsRelay, [switch]$Proxy) {
    $evidence = @{Phase='Error'; Message=''; ReasonCode='Unknown'; Wifi='Unknown'; Broadband='Unknown'}
    $hints = @()
    $recovery = ''
    $deferred = ''
    try {
        # Delay loading the remaining (especially firewall) cmdlet modules
        # until the earlier blocking checks have passed. Cold imports alone
        # can exceed the UI deadline on an otherwise healthy Windows PC.
        # One denied query must not hide a confirmed conflict in another check.
        foreach ($check in 'Recovery','Radio','Adapter','Uplink','Components','Subnet','Ports','Firewall') {
            $hint = ''
            $evidence.ReasonCode = 'Unknown'
            try {
                switch ($check) {
                    'Recovery' {
                        $hint = Get-HotspotRecoveryHint -Evidence $evidence
                        if ($evidence.ReasonCode -eq 'Recovery') { $recovery = $hint }
                    }
                    'Radio' { $hint = Get-HotspotRadioHint $evidence }
                    'Adapter' {
                        $cards = @(Get-ActiveWfd)
                        if ($cards.Count -gt 1) { Stop-HotspotPreflight $evidence Conflict '多块无线虚拟网卡正在使用，无法确认热点归属。请检查其他热点或投屏。' }
                        if ($cards.Count) { Stop-HotspotPreflight $evidence Conflict '无线网卡正被占用。请先关闭其他热点或无线投屏。' }
                    }
                    'Uplink' {
                        $link = Get-HotspotUplink $Alias -Evidence $evidence
                        if (!$link.Ppp -or !$link.Address) { throw '暂时无法确认宽带状态，请稍后再试。' }
                        $evidence.Broadband = 'Connected'
                        $null = @(Get-HotspotResolvers $link $Resolver -Evidence $evidence)
                        if (!$link.InterfaceGuid -and $link.Forwarding -eq 'Disabled') {
                            $evidence.ReasonCode = 'UplinkIdentity'
                            $hint = '暂时无法核对宽带接口身份，请重新拨号后再试。'
                        }
                    }
                    'Components' { Assert-HotspotComponents -Proxy:$Proxy -Evidence $evidence }
                    'Subnet' {
                        # No adapter belongs to this panel yet. Index zero must
                        # never exempt a real interface from overlap checking.
                        $state = @{HotspotIndex=0; UpstreamIndex=$link.Index; Gateway='192.168.137.1'}
                        Assert-HotspotSubnetAvailable $state -Evidence $evidence
                    }
                    'Ports' { $hint = Get-HotspotPortHint $state $DnsRelay.IsPresent $Proxy.IsPresent $evidence }
                    'Firewall' {
                        if ((Get-Service -Name MpsSvc -ErrorAction Stop).Status -eq 'Stopped') {
                            $evidence.ReasonCode = 'Components'
                            $hint = 'Windows 防火墙服务未运行，请联系管理员检查。'
                        }
                    }
                }
            } catch {
                $cause = $_.Exception.GetBaseException()
                if ($cause -is [Management.Automation.CommandNotFoundException]) {
                    $evidence.ReasonCode = 'Components'
                    throw
                }
                if ($cause -is [UnauthorizedAccessException] -or $cause -is [System.Security.SecurityException] -or
                    $_.CategoryInfo.Category -in 'PermissionDenied','SecurityError') {
                    $evidence.ReasonCode = 'Permission'
                } elseif ($cause -is [Microsoft.Management.Infrastructure.CimException]) {
                    $evidence.ReasonCode = 'Unknown'
                } elseif ($check -eq 'Subnet' -and $evidence.ReasonCode -eq 'UplinkConflict') {
                    # The adapter disconnected after the RAS snapshot.
                    $evidence.Broadband = 'Unknown'
                    throw
                } elseif ($check -eq 'Subnet' -and $evidence.ReasonCode -eq 'Conflict') {
                    throw '热点网段与其他网络冲突。请检查其他共享、虚拟网络或 VPN 的设置，程序不会自动更改它们。'
                } else { throw }
                if ($check -eq 'Uplink') {
                    $evidence.Phase = 'Unverified'
                    $evidence.Message = '暂时无法读取宽带状态，请稍后再试。热点发布能力待启动验证。'
                    return [pscustomobject]$evidence
                }
                $hint = '部分网络状态无法读取，开启时会复核。'
            }
            if ($hint) {
                if ($hint -notin $hints) { $hints += $hint }
                # Favor a specific advisory over an inconclusive read.
                if (!$deferred -or $deferred -eq 'Unknown' -or
                    ($deferred -eq 'Permission' -and $evidence.ReasonCode -ne 'Unknown')) {
                    $deferred = $evidence.ReasonCode
                }
            }
        }
        $evidence.Phase = if ($hints.Count) { 'Recheck' } else { 'Available' }
        $evidence.ReasonCode = if ($hints.Count) { $deferred } else { 'Ready' }
        $evidence.Message = '宽带已拨通。' + ($hints -join '') + '热点发布能力待启动验证。'
    } catch {
        $evidence.Message = $_.Exception.Message + $recovery
    }
    return [pscustomobject]$evidence
}
