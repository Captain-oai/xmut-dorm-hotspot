# Windows PowerShell 5.1. Dot sourcing this file does not touch the network.
# One state per run. Stop listeners before Restore-HotspotNetwork, and stop
# the Wi-Fi Direct publisher afterwards, while the interface is still present.
# Use ten ASCII characters on every host. Some WinNAT providers fail with
# ERROR_INSUFFICIENT_BUFFER (122) when given a GUID-length name. The complete
# random GUID stays in the protected recovery record and firewall rule names.
function Get-HotspotNatName([string]$Id) {
    if ($Id -cnotmatch '\A[0-9a-f]{32}\z') { throw '热点会话标识无效。' }
    $alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'
    $bits = [Convert]::ToInt64($Id.Substring(0,10),16)
    $name = 'HS'
    for ($offset = 35; $offset -ge 0; $offset -= 5) {
        $name += $alphabet[[int](($bits -shr $offset) -band 31)]
    }
    return $name
}

function New-HotspotNetworkState {
    param(
        [Parameter(Mandatory)][ValidateRange(1, 2147483647)][int]$HotspotIndex,
        [Parameter(Mandatory)][ValidateRange(1, 2147483647)][int]$UpstreamIndex
    )
    if ($HotspotIndex -eq $UpstreamIndex) { throw '热点与上联网卡不能相同。' }
    $id = [guid]::NewGuid().ToString('N')
    [pscustomobject]@{
        HotspotIndex = $HotspotIndex; UpstreamIndex = $UpstreamIndex
        Gateway = '192.168.137.1'; Subnet = '192.168.137.0/24'; NatName = (Get-HotspotNatName $id)
        Id = $id; Journaled = $false; Services = @()
        Stage = ''; JournalRaw = ''; UpstreamAlias = ''; UpstreamGuid = ''
        FailedOperation = ''; FailureCode = ''
        Program = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        Started = $false; Restored = $true; RestoreErrors = @()
        HotspotGuid = $null; HotspotAlias = $null; NetLuid = ''
        IcsPaused = $false; AddressAdded = $false; RestoreDhcp = $false
        NatCreated = $false; NatInstance = $null; ForwardingChanges = @{}; Rules = @()
    }
}

function Test-HotspotOverlap {
    param([string]$Prefix)
    $parts = $Prefix.Split('/')
    if ($parts.Count -ne 2 -or [int]$parts[1] -notin (0..32)) { throw "无法识别 IPv4 前缀 $Prefix" }
    $bits = [math]::Min([int]$parts[1], 24)
    $ip = [ipaddress]::Parse($parts[0]).GetAddressBytes()
    $network = @(192, 168, 137)
    for ($i = 0; $bits -gt 0; $i++) {
        $shift = [math]::Max(0, 8 - $bits)
        if (($ip[$i] -shr $shift) -ne ($network[$i] -shr $shift)) { return $false }
        $bits -= 8
    }
    return $true
}

function Assert-HotspotAvailable {
    param($State)
    $existing = @(Get-NetNat -ErrorAction Stop)
    if ($existing.Count) { throw "已有 WinNAT 配置 $($existing.Name -join ', ')。为避免覆盖其他共享，已停止启动。" }
    Assert-HotspotSubnetAvailable $State
}

function Assert-HotspotSubnetAvailable($State) {
    # A different, disconnected Wi-Fi Direct adapter may retain a tentative
    # gateway after the previous session. Ignore only explicitly inactive
    # interfaces. An index absent from our snapshot could be a new connection.
    $offline = @(Get-NetIPInterface -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop |
        Where-Object { $_.ConnectionState -eq 'Disconnected' })
    if ($State.UpstreamIndex -in $offline.InterfaceIndex) { throw '上联网卡已断开，请检查宽带后重新启动热点。' }
    foreach ($route in Get-NetRoute -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop) {
        if ($route.InterfaceIndex -in $offline.InterfaceIndex -or $route.State -eq 'Dead' -or
            $route.ValidLifetime -eq [TimeSpan]::Zero) { continue }
        if ($route.InterfaceIndex -ne $State.HotspotIndex -and $route.DestinationPrefix -ne '0.0.0.0/0' -and
            (Test-HotspotOverlap $route.DestinationPrefix)) {
            throw "热点网段与其他网卡的路由 $($route.DestinationPrefix) 冲突。"
        }
    }
    foreach ($ip in Get-NetIPAddress -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop) {
        # Check the selected adapter even if another snapshot called it down.
        # Do not discard tentative addresses on connected or unknown adapters.
        if ($ip.InterfaceIndex -ne $State.HotspotIndex -and
            ($ip.InterfaceIndex -in $offline.InterfaceIndex -or $ip.AddressState -in @('Invalid','Duplicate') -or
             $ip.ValidLifetime -eq [TimeSpan]::Zero)) { continue }
        if ($ip.InterfaceIndex -eq $State.HotspotIndex) {
            if ($ip.IPAddress -like '169.254.*') { continue }
            if ($ip.IPAddress -ne $State.Gateway -or $ip.PrefixLength -ne 24) {
                throw "热点网卡已有其他 IPv4 地址 $($ip.IPAddress)/$($ip.PrefixLength)，未覆盖。"
            }
        } elseif (Test-HotspotOverlap "$($ip.IPAddress)/$($ip.PrefixLength)") {
            throw "其他网卡地址 $($ip.IPAddress)/$($ip.PrefixLength) 与热点网段冲突。"
        }
    }
}

function Get-HotspotLegacyRules {
    # Legacy scripts did not set a rule ID. Only accept their exact local
    # defaults. Never disable a managed rule, a duplicate or a custom rule.
    $expected = @{
        'DSH-Hotspot-DHCP'  = @('UDP', '67')
        'DSH-Hotspot-DNS'   = @('UDP', '53')
        'DSH-Hotspot-Proxy' = @('TCP', '8080')
    }
    $seen = @{}
    $rules = Get-NetFirewallRule -PolicyStore ActiveStore -TracePolicyStore -ErrorAction Stop
    foreach ($rule in $rules) {
        $name = [string]$rule.DisplayName
        if (-not $expected.ContainsKey($name) -or $rule.Enabled -ne 'True' -or
            $rule.Action -ne 'Allow' -or $rule.Direction -ne 'Inbound') { continue }
        $reason = "存在无法确认归属的防火墙规则 $name，请先在高级防火墙中检查。"
        if ($seen.ContainsKey($name) -or $rule.PolicyStoreSourceType -ne 'Local' -or
            $rule.Name -notmatch '^\{[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}\}$' -or
            $rule.Group -or $rule.Description -or $rule.Profile -ne 'Any' -or
            $rule.EdgeTraversalPolicy -ne 'Block') { throw $reason }
        $seen[$name] = $true
        $filter = @{ AssociatedNetFirewallRule = $rule; ErrorAction = 'Stop' }
        $port = Get-NetFirewallPortFilter @filter
        $address = Get-NetFirewallAddressFilter @filter
        $iface = Get-NetFirewallInterfaceFilter @filter
        $type = Get-NetFirewallInterfaceTypeFilter @filter
        $security = Get-NetFirewallSecurityFilter @filter
        $app = Get-NetFirewallApplicationFilter @filter
        $service = Get-NetFirewallServiceFilter @filter
        if ($port.Protocol -ne $expected[$name][0] -or ($port.LocalPort -join ',') -ne $expected[$name][1] -or
            ($port.RemotePort -join ',') -ne 'Any' -or ($address.LocalAddress -join ',') -ne 'Any' -or
            ($address.RemoteAddress -join ',') -ne 'Any' -or ($iface.InterfaceAlias -join ',') -ne 'Any' -or
            $type.InterfaceType -ne 'Any' -or $security.Authentication -ne 'NotRequired' -or
            $security.Encryption -ne 'NotRequired' -or $security.LocalUser -ne 'Any' -or
            $security.RemoteUser -ne 'Any' -or $security.RemoteMachine -ne 'Any' -or
            $app.Package -or $app.Program -ne 'Any' -or $service.Service -ne 'Any') { throw $reason }
        $rule
    }
}

function Get-HotspotBusyUdp {
    param($State, [int[]]$Ports)
    Get-NetUDPEndpoint -ErrorAction Stop | Where-Object {
        $_.LocalPort -in $Ports -and $_.LocalAddress -in @('0.0.0.0', $State.Gateway)
    }
}

function Get-HotspotIcsOwner {
    param($State, [int[]]$Ports, [bool]$CheckProxy)
    if ($CheckProxy) {
        $listeners = Get-NetTCPConnection -State Listen -ErrorAction Stop | Where-Object {
            $_.LocalPort -eq 8080 -and $_.LocalAddress -in @('0.0.0.0', $State.Gateway, '::')
        }
        if ($listeners) { throw 'TCP 8080 已被其他程序使用，请关闭代理选项或解决端口冲突。' }
    }
    $busy = @(Get-HotspotBusyUdp $State $Ports)
    if (!$busy.Count) { return 0 }
    $ics = Get-CimInstance -ClassName Win32_Service -Filter "Name='SharedAccess'" -ErrorAction Stop
    if ($ics.State -ne 'Running' -or !$ics.ProcessId -or
        @($busy | Where-Object { $_.OwningProcess -ne $ics.ProcessId }).Count) {
        throw "本机 UDP 端口 $($busy.LocalPort -join ', ') 被其他程序占用。"
    }
    return $ics.ProcessId
}

# Request a normal SCM stop only after consent and fresh ownership checks.
# SharedAccess can be started again by Windows before a synchronous Stop-Service
# observes Stopped. What the hotspot actually needs is a stable free UDP port.
function Wait-HotspotIcsRelease($State, [int[]]$Ports) {
    $free = 0
    $busySamples = 0
    $deadline = [DateTime]::UtcNow.AddSeconds(9)
    for ($i = 0; $i -lt 30 -and [DateTime]::UtcNow -lt $deadline; $i++) {
        Start-Sleep -Milliseconds 300
        $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='SharedAccess'" -ErrorAction Stop
        if (!$svc) { throw '无法读取系统共享服务状态，已停止启动。' }
        if ($svc.State -in @('Start Pending','Stop Pending','StartPending','StopPending')) {
            $free = 0
            $busySamples = 0
            continue
        }
        $busy = @(Get-HotspotBusyUdp $State $Ports)
        if (!$busy.Count) {
            $busySamples = 0
            $free++
            if ($free -ge 2) { return 0 }
            continue
        }
        $free = 0
        # Endpoints can linger briefly after their process stops. Never act
        # on any new owner until the service itself is running and owns them.
        if ($svc.State -eq 'Stopped') { $busySamples = 0; continue }
        if ($svc.State -ne 'Running' -or !$svc.ProcessId -or
            @($busy | Where-Object { $_.OwningProcess -ne $svc.ProcessId }).Count) {
            throw '其他程序正在占用热点端口，未停止该程序。请检查 DHCP 或 DNS 服务。'
        }
        $busySamples++
        if ($busySamples -ge 4) { return $svc.ProcessId }
    }
    throw '系统共享仍占用热点端口或正在切换状态。请关闭 Windows 移动热点，稍后重试。'
}

function Suspend-HotspotIcs($State, [int[]]$Ports, [bool]$CheckProxy, [uint32]$ExpectedOwner, [string]$UpstreamAlias) {
    $State.FailedOperation = 'SharedAccess'
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        # Repeat all checks after a prompt or service restart. No force, no
        # change to the service startup mode, and no stop of its dependents.
        Assert-HotspotAvailable $State
        if (!(Test-HotspotAdapter $State -RequireUp)) { throw '热点网卡已变化，请重新启动热点。' }
        $current = Get-NetIPInterface -InterfaceIndex $State.UpstreamIndex -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
        if (!$current -or $current.InterfaceAlias -ne $UpstreamAlias -or $current.ConnectionState -ne 'Connected' -or
            !(Test-HotspotUplinkIdentity $State $current)) {
            throw '宽带连接已变化，请重新启动热点。'
        }
        $owner = Get-HotspotIcsOwner $State $Ports $CheckProxy
        if (!$owner) { break }
        if ($owner -ne $ExpectedOwner) { throw '系统共享服务已重新启动，请重新确认。' }
        $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='SharedAccess'" -ErrorAction Stop
        if (!$svc -or $svc.State -ne 'Running' -or $svc.ProcessId -ne $owner -or
            ($svc.Name -and $svc.Name -ne 'SharedAccess')) { throw '系统共享服务已重新启动，请重新确认。' }
        if ($svc.AcceptStop -eq $false) { throw 'Windows 暂不允许停止系统共享服务，请等待系统完成网络切换。' }
        Save-HotspotRecoveryRecord $State 'PauseIcs'
        try {
            $reply = Invoke-CimMethod -InputObject $svc -MethodName StopService -ErrorAction Stop
        } catch {
            throw ('Windows 未能处理暂停共享请求。请检查服务权限和依赖关系。' + $_.Exception.GetBaseException().Message)
        }
        if ($null -eq $reply.ReturnValue) { throw 'Windows 未返回系统共享服务的处理结果，请重试。' }
        $rc = [int]$reply.ReturnValue
        if ($rc -eq 0) {
            # Record this immediately, including when the subsequent wait fails.
            $State.IcsPaused = $true
            Save-HotspotRecoveryRecord $State 'IcsPaused'
        } elseif ($rc -ne 6) {
            $State.FailureCode = '0x{0:X8}' -f $rc
            switch ($rc) {
                2 { throw '没有暂停系统共享的权限（SharedAccess 2）。请用当前账户授予管理员权限。' }
                3 { throw '其他服务依赖系统共享（SharedAccess 3）。未强制停止，请先检查 Windows 移动热点和虚拟网络。' }
                5 { throw '系统共享正在切换状态（SharedAccess 5）。请稍后重试。' }
                default { throw "Windows 未能暂停系统共享（SharedAccess $rc）。请检查移动热点和其他共享程序。" }
            }
        }
        $again = Wait-HotspotIcsRelease $State $Ports
        if (!$again) { break }
        if ($attempt -or !$State.IcsPaused) {
            throw 'Windows 系统共享反复占用热点端口。请关闭系统移动热点，检查是否有其他共享程序正在自动启动。'
        }
        # Only SharedAccess itself, after the accepted request, is eligible
        # for one more attempt within the consented session.
        $ExpectedOwner = $again
    }
    Assert-HotspotAvailable $State
    $State.FailedOperation = ''
}

function Resume-HotspotIcs {
    # Start only if our accepted request actually left the service stopped.
    for ($i = 0; $i -lt 24; $i++) {
        $status = (Get-Service -Name SharedAccess -ErrorAction Stop).Status
        if ($status -eq 'Running') { return }
        if ($status -eq 'Stopped') {
            Start-Service -Name SharedAccess -ErrorAction Stop
            if ((Get-Service -Name SharedAccess -ErrorAction Stop).Status -eq 'Running') { return }
        } elseif ($status -notin @('StartPending','StopPending','Start Pending','Stop Pending')) {
            throw '系统共享状态已变化，未调整该服务。'
        }
        Start-Sleep -Milliseconds 250
    }
    throw '系统共享尚未恢复到运行状态，请检查 Windows 服务。'
}

function Test-HotspotAdapter {
    param($State, [switch]$RequireUp)
    $adapter = Get-NetAdapter -InterfaceIndex $State.HotspotIndex -IncludeHidden -ErrorAction Stop
    if (@($adapter).Count -ne 1 -or !(Test-HotspotWfdAdapter $adapter) -or
        ($State.NetLuid -and [string]$adapter.NetLuid -cne $State.NetLuid)) { return $false }
    if ($RequireUp -and $adapter.Status -ne 'Up') { return $false }
    return ($adapter.InterfaceGuid -eq $State.HotspotGuid -and $adapter.Name -eq $State.HotspotAlias)
}

# Some PPP connections are absent from Get-NetAdapter. Capture the interface
# ID, when available, from the same .NET interface list used by Upstream.ps1.
function Get-HotspotUplinkGuid([int]$Index, [string]$Alias) {
    try {
        foreach ($card in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($card.Name -eq $Alias -and $card.GetIPProperties().GetIPv4Properties().Index -eq $Index) {
                return ([guid]$card.Id).ToString('B')
            }
        }
    } catch { }
    return ''
}

function Test-HotspotUplinkIdentity($State, $Link) {
    return (@($Link).Count -eq 1 -and $Link.InterfaceAlias -eq $State.UpstreamAlias -and
        (!$State.UpstreamGuid -or (Get-HotspotUplinkGuid $State.UpstreamIndex $State.UpstreamAlias) -eq $State.UpstreamGuid))
}

function Get-HotspotAddresses {
    param($State)
    # An empty interface is expected before configuring the gateway.
    Get-NetIPAddress -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop |
        Where-Object { $_.InterfaceIndex -eq $State.HotspotIndex }
}

function Add-HotspotRule {
    param($State, [string]$Service, [string]$Protocol, [int]$Port)
    $id = "DSH-$($State.Id)-$Service"
    $options = @{
        Name = $id; DisplayName = $id; Direction = 'Inbound'; Action = 'Allow'
        PolicyStore = 'PersistentStore'; Protocol = $Protocol; LocalPort = $Port
        InterfaceAlias = [Management.Automation.WildcardPattern]::Escape($State.HotspotAlias)
        Program = $State.Program
        ErrorAction = 'Stop'
    }
    if ($Service -eq 'DHCP') {
        # DISCOVER can be from 0.0.0.0 to 255.255.255.255.
        $options.RemotePort = 68
    } else {
        $options.LocalAddress = $State.Gateway
        $options.RemoteAddress = $State.Subnet
    }
    $rule = New-NetFirewallRule @options
    if (@($rule).Count -ne 1 -or $rule.Name -cne $id) {
        throw '无法确认新建防火墙规则的归属，已保留配置。'
    }
    # Undo an invalid response immediately using the just-created object.
    try {
        $bound = Get-NetFirewallInterfaceFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop
        if (!(Test-HotspotRuleBinding $bound $State.HotspotAlias $State.NetLuid)) {
            throw "防火墙规则 $Service 未正确绑定到热点网卡。"
        }
    } catch {
        Remove-NetFirewallRule -InputObject $rule -Confirm:$false -ErrorAction Stop | Out-Null
        throw
    }
    $State.Rules += $id
}

function Enable-HotspotNetwork {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$State, [switch]$EnableDns, [switch]$EnableProxy,
          [switch]$AllowIcsPause, [scriptblock]$ConfirmIcsPause)
    if ($State.Started) { throw '此网络会话已经使用。' }
    $State.Started = $true
    $State.Restored = $false
    try {
        $adapter = Get-NetAdapter -InterfaceIndex $State.HotspotIndex -IncludeHidden -ErrorAction Stop
        if (@($adapter).Count -ne 1 -or -not $adapter.InterfaceGuid -or !$adapter.Name -or $adapter.Status -ne 'Up' -or
            !(Test-HotspotWfdAdapter $adapter)) {
            throw '热点网卡未就绪，未修改系统网络。'
        }
        if ($State.HotspotGuid -and $adapter.InterfaceGuid -ne $State.HotspotGuid) {
            throw '热点网卡已变化，未修改系统网络。请重新启动热点。'
        }
        $State.HotspotGuid = $adapter.InterfaceGuid
        $State.HotspotAlias = $adapter.Name
        # Preserve the 64-bit value exactly when present. The GUID and
        # original alias remain mandatory even if a driver omits NET_LUID.
        if ($adapter.NetLuid) { $State.NetLuid = [string]$adapter.NetLuid }
        $upstream = Get-NetIPInterface -InterfaceIndex $State.UpstreamIndex -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
        $upstreamAlias = $upstream.InterfaceAlias
        if (@($upstream).Count -ne 1 -or !$upstreamAlias -or $upstream.ConnectionState -ne 'Connected') {
            throw '上联网卡已断开，请检查宽带后重新启动热点。'
        }
        if ($State.UpstreamAlias -and $upstreamAlias -ne $State.UpstreamAlias) {
            throw '宽带连接已变化，未修改系统网络。请重新启动热点。'
        }
        $State.UpstreamAlias = $upstreamAlias
        $State.UpstreamGuid = Get-HotspotUplinkGuid $State.UpstreamIndex $upstreamAlias
        $State.Services = @('DHCP')
        if ($EnableDns) { $State.Services += 'DNS' }
        if ($EnableProxy) { $State.Services += 'Proxy' }
        Assert-HotspotAvailable $State
        $ports = @(67)
        if ($EnableDns) { $ports += 53 }
        $icsOwner = Get-HotspotIcsOwner $State $ports $EnableProxy.IsPresent
        if ($icsOwner -and !$AllowIcsPause) {
            if (!$ConfirmIcsPause) {
                throw '系统共享占用热点端口。请双击 XMUT-hotspot.exe 从窗口启动，确认其他设备不依赖共享后可仅本次允许暂停。'
            }
            $decision = & $ConfirmIcsPause
            if ($decision -isnot [bool] -or !$decision) { throw '未同意临时暂停系统共享，已取消启动热点。' }
        }
        $legacy = @(Get-HotspotLegacyRules)
        if ($icsOwner) {
            Suspend-HotspotIcs $State $ports $EnableProxy.IsPresent $icsOwner $upstreamAlias
        }
        if (-not (Test-HotspotAdapter $State -RequireUp)) { throw '热点网卡已变化，请重新启动热点。' }
        # One-way migration. Never re-open the old machine-wide exceptions.
        if ($legacy.Count) {
            Save-HotspotRecoveryRecord $State 'Legacy'
            foreach ($old in Get-HotspotLegacyRules) {
                if ($old.Name -cnotin $legacy.Name) { throw '旧版防火墙规则已变化，请先核对。' }
                Disable-NetFirewallRule -PolicyStore PersistentStore -Name $old.Name -ErrorAction Stop
                Write-Warning "已禁用旧版全局规则 $($old.DisplayName)，退出热点时不会重新开放。"
            }
        }
        Assert-HotspotAvailable $State
        $gateway = Get-HotspotAddresses $State | Where-Object { $_.IPAddress -eq $State.Gateway }
        if (-not $gateway) {
            $link = Get-NetIPInterface -InterfaceIndex $State.HotspotIndex -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
            if ($link.InterfaceAlias -ne $State.HotspotAlias -or $link.Dhcp -notin 'Enabled','Disabled' -or
                !(Test-HotspotAdapter $State -RequireUp)) { throw '无法确认热点网卡或原地址设置，未修改。' }
            # New-NetIPAddress can disable DHCP even if DAD later fails.
            $State.RestoreDhcp = $link.Dhcp -eq 'Enabled'
            try { Save-HotspotRecoveryRecord $State 'Address' }
            catch {
                # No provider call was made. Do not touch DHCP on rollback.
                $State.RestoreDhcp = $false
                throw
            }
            New-NetIPAddress -InterfaceIndex $State.HotspotIndex -AddressFamily IPv4 -IPAddress $State.Gateway -PrefixLength 24 -PolicyStore ActiveStore -ErrorAction Stop | Out-Null
            $State.AddressAdded = $true
            Save-HotspotRecoveryRecord $State 'AddressAdded'
        }
        for ($attempt = 0; $attempt -lt 20; $attempt++) {
            $gateway = Get-HotspotAddresses $State | Where-Object {
                $_.IPAddress -eq $State.Gateway -and $_.PrefixLength -eq 24 -and $_.AddressState -eq 'Preferred'
            }
            if ($gateway) { break }
            Start-Sleep -Milliseconds 250
        }
        if (-not $gateway) { throw '热点网关地址未通过检查，可能存在地址冲突。' }
        Save-HotspotRecoveryRecord $State 'Nat'
        Assert-HotspotAvailable $State
        # Do not retry with an unrelated name or attach to an existing NAT.
        try {
            $nat = New-NetNat -Name $State.NatName -InternalIPInterfaceAddressPrefix $State.Subnet -ErrorAction Stop
        } catch {
            $State.FailedOperation = 'WinNAT'
            $reason = $_.Exception.GetBaseException().Message
            $errorId = [string]$_.FullyQualifiedErrorId
            if ($errorId -match 'Windows System Error (\d{1,9})(?:,|$)') {
                $number = [int]$Matches[1]
                $State.FailureCode = '0x{0:X8}' -f $number
                if ($number -eq 122) {
                    throw 'Windows 创建共享网络失败（New-NetNat，错误 122，缓冲区不足）。已使用短名称。请检查系统 WinNAT 组件并保留错误码。'
                }
                throw "Windows 创建共享网络失败（New-NetNat，错误 $number）。$reason"
            }
            throw "Windows 创建共享网络失败（New-NetNat）。$reason"
        }
        if (@($nat).Count -ne 1 -or [string]::IsNullOrWhiteSpace($nat.InstanceID) -or $nat.Name -cne $State.NatName -or
            $nat.InternalIPInterfaceAddressPrefix -cne $State.Subnet) {
            throw '无法确认新建 WinNAT 的归属，已保留配置。'
        }
        $State.NatInstance = [string]$nat.InstanceID
        $State.NatCreated = $true
        Save-HotspotRecoveryRecord $State 'NatCreated'
        # The provider can return before the network becomes active.
        for ($n=0; !$nat.Active -and $n -lt 12; $n++) {
            Start-Sleep -Milliseconds 250
            $nat = Get-NetNat -Name $State.NatName -ErrorAction Stop
            if (!$nat -or $nat.Name -cne $State.NatName -or $nat.InternalIPInterfaceAddressPrefix -ne $State.Subnet -or
                ($State.NatInstance -and [string]$nat.InstanceID -cne $State.NatInstance)) {
                throw '等待 WinNAT 激活时配置已变化，已停止启动。'
            }
        }
        if (-not $nat.Active) { throw 'WinNAT 未及时激活，请检查系统共享组件后重试。' }
        foreach ($index in @($State.HotspotIndex, $State.UpstreamIndex)) {
            $link = Get-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
            if ($index -eq $State.HotspotIndex) {
                if ($link.InterfaceAlias -ne $State.HotspotAlias -or !(Test-HotspotAdapter $State -RequireUp)) {
                    throw '热点网卡已变化，未修改转发。'
                }
                $stage = 'ForwardHotspot'
            } else {
                if ($link.ConnectionState -ne 'Connected' -or !(Test-HotspotUplinkIdentity $State $link)) {
                    throw '宽带连接已变化，未修改转发。'
                }
                $stage = 'ForwardUpstream'
            }
            if ($link.Forwarding -eq 'Disabled') {
                Save-HotspotRecoveryRecord $State $stage
                Set-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4 -PolicyStore ActiveStore -Forwarding Enabled -ErrorAction Stop
                $State.ForwardingChanges[$index] = $link.InterfaceAlias
            } elseif ($link.Forwarding -ne 'Enabled') { throw "无法确认网卡 $index 的 IPv4 转发状态。" }
        }
        Save-HotspotRecoveryRecord $State 'Rules'
        Add-HotspotRule $State 'DHCP' 'UDP' 67
        if ($EnableDns) { Add-HotspotRule $State 'DNS' 'UDP' 53 }
        if ($EnableProxy) { Add-HotspotRule $State 'Proxy' 'TCP' 8080 }
        Save-HotspotRecoveryRecord $State 'Ready'
    } catch {
        Restore-HotspotNetwork -State $State
        throw
    }
}

function Restore-HotspotNetwork {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$State)
    if ($State.Restored) { return }
    $State.RestoreErrors = @()
    if ($State.Rules.Count) {
        try {
            $created = @($State.Services | Where-Object { "DSH-$($State.Id)-$_" -cin $State.Rules })
            Remove-HotspotRecoveryRules -Id $State.Id -Services $created -Alias $State.HotspotAlias -Program $State.Program -NetLuid $State.NetLuid
            $State.Rules = @()
        } catch { $State.RestoreErrors += "防火墙 $($_.Exception.Message)" }
    }
    if ($State.NatCreated) {
        try {
            $nat = Get-NetNat -ErrorAction Stop | Where-Object { $_.Name -eq $State.NatName }
            if ($nat) {
                Assert-HotspotNatOwner $nat $State.NatName $State.NatInstance
                Remove-NetNat -InputObject $nat -Confirm:$false -ErrorAction Stop
            }
            $State.NatCreated = $false
        } catch { $State.RestoreErrors += "WinNAT $($_.Exception.Message)" }
    }
    $missing = @()
    foreach ($index in @($State.ForwardingChanges.Keys)) {
        try {
            # Looking up a disconnected PPP index directly raises an error.
            # Recheck by GUID before retiring a missing index, even on retry.
            $link = Get-NetIPInterface -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop |
                Where-Object { $_.InterfaceIndex -eq $index }
            if (-not $link) {
                $missing += $index
                continue
            }
            if (@($link).Count -ne 1 -or $link.InterfaceAlias -ne $State.ForwardingChanges[$index] -or
                ($index -eq $State.UpstreamIndex -and !(Test-HotspotUplinkIdentity $State $link)) -or
                ($index -eq $State.HotspotIndex -and -not (Test-HotspotAdapter $State))) { throw '网卡身份变化，未修改转发。' }
            if ($link.Forwarding -eq 'Enabled') {
                Set-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4 -PolicyStore ActiveStore -Forwarding Disabled -ErrorAction Stop
            } elseif ($link.Forwarding -ne 'Disabled') { throw '无法确认当前转发状态，未修改。' }
            $State.ForwardingChanges.Remove($index)
        } catch { $State.RestoreErrors += "IPv4 转发 $index $($_.Exception.Message)" }
    }
    if ($State.AddressAdded -or $State.RestoreDhcp) {
        try {
            if (-not (Test-HotspotAdapter $State)) { throw '网卡身份变化，未修改地址。' }
            if ($State.AddressAdded) {
                $gateway = Get-HotspotAddresses $State | Where-Object { $_.IPAddress -eq $State.Gateway }
                if ($gateway) {
                    if (@($gateway).Count -ne 1 -or $gateway.PrefixLength -ne 24 -or
                        ($gateway.PrefixOrigin -and $gateway.PrefixOrigin -ne 'Manual')) { throw '热点地址配置已改变，未移除。' }
                    Remove-NetIPAddress -InterfaceIndex $State.HotspotIndex -AddressFamily IPv4 -IPAddress $State.Gateway -PrefixLength 24 -PolicyStore ActiveStore -Confirm:$false -ErrorAction Stop
                }
                $State.AddressAdded = $false
            }
            if ($State.RestoreDhcp) {
                $link = Get-NetIPInterface -InterfaceIndex $State.HotspotIndex -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
                if ($link.InterfaceAlias -ne $State.HotspotAlias -or $link.Dhcp -notin 'Enabled','Disabled' -or !(Test-HotspotAdapter $State)) {
                    throw '网卡身份或设置已变化，未修改 DHCP。'
                }
                if ($link.Dhcp -eq 'Disabled') {
                    if (Get-HotspotAddresses $State | Where-Object { $_.IPAddress -notlike '169.254.*' }) { throw '网卡已有新地址，未修改 DHCP。' }
                    Set-NetIPInterface -InterfaceIndex $State.HotspotIndex -AddressFamily IPv4 -PolicyStore ActiveStore -Dhcp Enabled -ErrorAction Stop
                }
                $State.RestoreDhcp = $false
            }
        } catch { $State.RestoreErrors += "热点地址 $($_.Exception.Message)" }
    }
    if ($State.IcsPaused) {
        try {
            Resume-HotspotIcs
            $State.IcsPaused = $false
        } catch { $State.RestoreErrors += "系统共享 $($_.Exception.Message)" }
    }
    if ($State.Journaled -and !$State.RestoreErrors.Count) {
        try {
            Clear-HotspotRecoveryRecord $State.Id $State.JournalRaw -AfterInterruption:($missing.Count -gt 0)
            foreach ($index in $missing) { $State.ForwardingChanges.Remove($index) }
            $State.Journaled = $false
        } catch { $State.RestoreErrors += "恢复记录 $($_.Exception.Message)" }
    }
    $State.Restored = $State.RestoreErrors.Count -eq 0
    foreach ($message in $State.RestoreErrors) { Write-Warning $message }
}
