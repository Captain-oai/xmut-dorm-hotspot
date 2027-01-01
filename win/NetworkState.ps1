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
        Stage = ''; JournalRaw = ''; UpstreamAlias = ''; UpstreamGuid = ''; UnverifiedWrite = $false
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

function Assert-HotspotSubnetAvailable($State, [hashtable]$Evidence) {
    # A different, disconnected Wi-Fi Direct adapter may retain a tentative
    # gateway after the previous session. Ignore only explicitly inactive
    # interfaces. An index absent from our snapshot could be a new connection.
    $offline = @(Get-NetIPInterface -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop |
        Where-Object { $_.ConnectionState -eq 'Disconnected' })
    if ($State.UpstreamIndex -in $offline.InterfaceIndex) {
        if ($null -ne $Evidence) { $Evidence.ReasonCode = 'UplinkConflict' }
        throw '上联网卡已断开，请检查宽带后重新启动热点。'
    }
    foreach ($route in Get-NetRoute -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop) {
        if ($route.InterfaceIndex -in $offline.InterfaceIndex -or $route.State -eq 'Dead' -or
            $route.ValidLifetime -eq [TimeSpan]::Zero) { continue }
        if ($route.InterfaceIndex -ne $State.HotspotIndex -and $route.DestinationPrefix -ne '0.0.0.0/0' -and
            (Test-HotspotOverlap $route.DestinationPrefix)) {
            if ($null -ne $Evidence) { $Evidence.ReasonCode = 'Conflict' }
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
                if ($null -ne $Evidence) { $Evidence.ReasonCode = 'Conflict' }
                throw "热点网卡已有其他 IPv4 地址 $($ip.IPAddress)/$($ip.PrefixLength)，未覆盖。"
            }
        } elseif (Test-HotspotOverlap "$($ip.IPAddress)/$($ip.PrefixLength)") {
            if ($null -ne $Evidence) { $Evidence.ReasonCode = 'Conflict' }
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

# Only startup observes cancellation. Once a system call has been made, its
# result must be journaled and its cleanup must run even if the UI has stopped.
function Assert-HotspotStartAllowed([scriptblock]$ShouldStop) {
    if (!$ShouldStop) { return }
    $stop = & $ShouldStop
    if ($stop -isnot [bool]) { throw '无法核对停止请求，已中止启动。' }
    if ($stop) { throw [OperationCanceledException]::new('已取消启动热点。') }
}

# Request a normal SCM stop only after consent and fresh ownership checks.
# SharedAccess can be started again by Windows before a synchronous Stop-Service
# observes Stopped. What the hotspot actually needs is a stable free UDP port.
function Wait-HotspotIcsRelease($State, [int[]]$Ports, [scriptblock]$ShouldStop, [scriptblock]$OnProgress) {
    $free = 0
    $busySamples = 0
    $deadline = [DateTime]::UtcNow.AddSeconds(9)
    for ($i = 0; $i -lt 30 -and [DateTime]::UtcNow -lt $deadline; $i++) {
        Assert-HotspotStartAllowed $ShouldStop
        if ($OnProgress) { $null = & $OnProgress }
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

function Suspend-HotspotIcs($State, [int[]]$Ports, [bool]$CheckProxy, [uint32]$ExpectedOwner, [string]$UpstreamAlias,
                            [scriptblock]$ShouldStop, [scriptblock]$OnProgress) {
    $State.FailedOperation = 'SharedAccess'
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        Assert-HotspotStartAllowed $ShouldStop
        # Repeat all checks after a prompt or service restart. No force, no
        # change to the service startup mode, and no stop of its dependents.
        Assert-HotspotAvailable $State
        if (!(Test-HotspotAdapter $State -RequireUp)) { throw '热点网卡已变化，请重新启动热点。' }
        $current = Get-NetIPInterface -InterfaceIndex $State.UpstreamIndex -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
        if (!$current -or $current.InterfaceAlias -ne $UpstreamAlias -or $current.ConnectionState -ne 'Connected' -or
            !(Test-HotspotUplinkIdentity $State $current -AllowExistingForwarding)) {
            throw '宽带连接已变化，请重新启动热点。'
        }
        $owner = Get-HotspotIcsOwner $State $Ports $CheckProxy
        if (!$owner) { break }
        if ($owner -ne $ExpectedOwner) { throw '系统共享服务已重新启动，请重新确认。' }
        $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='SharedAccess'" -ErrorAction Stop
        if (!$svc -or $svc.State -ne 'Running' -or $svc.ProcessId -ne $owner -or
            ($svc.Name -and $svc.Name -ne 'SharedAccess')) { throw '系统共享服务已重新启动，请重新确认。' }
        if ($svc.AcceptStop -eq $false) { throw 'Windows 暂不允许停止系统共享服务，请等待系统完成网络切换。' }
        Assert-HotspotStartAllowed $ShouldStop
        Save-HotspotRecoveryRecord $State 'PauseIcs'
        Assert-HotspotStartAllowed $ShouldStop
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
        $again = Wait-HotspotIcsRelease $State $Ports $ShouldStop $OnProgress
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
    if (@($adapter).Count -ne 1 -or $adapter.InterfaceIndex -ne $State.HotspotIndex -or !(Test-HotspotWfdAdapter $adapter) -or
        ($State.NetLuid -and [string]$adapter.NetLuid -cne $State.NetLuid)) { return $false }
    if ($RequireUp -and $adapter.Status -ne 'Up') { return $false }
    return ($adapter.InterfaceGuid -eq $State.HotspotGuid -and $adapter.Name -eq $State.HotspotAlias)
}

# PPP connections can be absent from Get-NetAdapter. Resolve the same IPv4
# interface as Upstream.ps1. A missing or ambiguous ID must not authorize a write.
function Get-HotspotUplinkGuid([int]$Index, [string]$Alias) {
    $id = ''
    try {
        foreach ($card in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($card.Name -eq $Alias -and $card.GetIPProperties().GetIPv4Properties().Index -eq $Index) {
                if ($id -or [guid]$card.Id -eq [guid]::Empty) { return '' }
                $id = ([guid]$card.Id).ToString('B')
            }
        }
    } catch { return '' }
    return $id
}

function Test-HotspotUplinkIdentity($State, $Link, [switch]$AllowExistingForwarding) {
    if (@($Link).Count -ne 1 -or $Link.InterfaceIndex -ne $State.UpstreamIndex -or
        $Link.InterfaceAlias -ne $State.UpstreamAlias) { return $false }
    if (!$State.UpstreamGuid -or [guid]$State.UpstreamGuid -eq [guid]::Empty) {
        return ($AllowExistingForwarding -and $Link.Forwarding -eq 'Enabled')
    }
    $current = Get-HotspotUplinkGuid $State.UpstreamIndex $State.UpstreamAlias
    return ($current -and [guid]$current -eq [guid]$State.UpstreamGuid)
}

function Get-HotspotAddresses {
    param($State)
    # An empty interface is expected before configuring the gateway.
    Get-NetIPAddress -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop |
        Where-Object { $_.InterfaceIndex -eq $State.HotspotIndex }
}

# Logging the intent can outlast a disconnect. Re-read both the link and
# the identity immediately before using an index, including on the AP side.
function Assert-HotspotWriteTarget($State, [int]$Index, [string]$Dhcp, [string]$Forwarding, [scriptblock]$ShouldStop) {
    Assert-HotspotStartAllowed $ShouldStop
    $link = Get-NetIPInterface -InterfaceIndex $Index -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
    $ap = $Index -eq $State.HotspotIndex
    if (@($link).Count -ne 1 -or $link.InterfaceIndex -ne $Index -or $link.ConnectionState -ne 'Connected' -or
        ($Dhcp -and $link.Dhcp -ne $Dhcp) -or ($Forwarding -and $link.Forwarding -ne $Forwarding) -or
        ($ap -and ($link.InterfaceAlias -ne $State.HotspotAlias -or !(Test-HotspotAdapter $State -RequireUp))) -or
        (!$ap -and !(Test-HotspotUplinkIdentity $State $link))) {
        if ($ap) { throw '热点网卡已变化，未继续修改网络。' }
        throw '宽带连接已变化，未修改转发。'
    }
    # The host supplies a single-read stop check here. Never wait for a
    # retry after validating an index; abort on an unreadable stop file.
    Assert-HotspotStartAllowed $ShouldStop
}

# A provider may fail after writing. Check the identity even on its failure
# path. Do not infer the target from an index that now belongs to another NIC.
function Confirm-HotspotWriteTarget($State, [int]$Index) {
    for ($read = 0; $read -lt 3; $read++) {
        try {
            if ($Index -eq $State.HotspotIndex) {
                if (Test-HotspotAdapter $State) { return }
                break
            }
            $link = Get-NetIPInterface -InterfaceIndex $Index -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
            if (@($link).Count -ne 1 -or $link.InterfaceIndex -ne $Index -or $link.InterfaceAlias -ne $State.UpstreamAlias) { break }
            $id = Get-HotspotUplinkGuid $Index $State.UpstreamAlias
            if ($id) {
                if ($State.UpstreamGuid -and [guid]$id -eq [guid]$State.UpstreamGuid) { return }
                break
            }
        } catch { } # Retry transient read errors, never a positive mismatch.
        if ($read -lt 2) { Start-Sleep -Milliseconds 80 }
    }
    $State.UnverifiedWrite = $true
    Save-HotspotRecoveryRecord $State $State.Stage
    throw '网卡写入期间身份变化，无法确认写入归属，已保留恢复记录，请联系管理员核对。'
}

function Add-HotspotRule {
    param($State, [string]$Service, [string]$Protocol, [int]$Port, [scriptblock]$ShouldStop)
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
    if (!(Test-HotspotAdapter $State -RequireUp)) { throw '热点网卡已变化，未创建防火墙规则。' }
    Assert-HotspotStartAllowed $ShouldStop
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
          [switch]$AllowIcsPause, [scriptblock]$ConfirmIcsPause, [scriptblock]$ShouldStop, [scriptblock]$OnProgress)
    if ($State.Started) { throw '此网络会话已经使用。' }
    $State.Started = $true
    $State.Restored = $false
    try {
        Assert-HotspotStartAllowed $ShouldStop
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
        # Never promote a newly observed ID to the original identity. The
        # verified PPP connection could have vanished since route selection.
        $guid = Get-HotspotUplinkGuid $State.UpstreamIndex $upstreamAlias
        if (!$State.UpstreamGuid -or [guid]$State.UpstreamGuid -eq [guid]::Empty -or
            !$guid -or [guid]$guid -eq [guid]::Empty) {
            if ($upstream.Forwarding -ne 'Enabled') {
                throw '无法确认宽带接口身份，未修改转发。请重新拨号后再试。'
            }
            $State.UpstreamGuid = ''
        } elseif ([guid]$State.UpstreamGuid -ne [guid]$guid) {
            throw '宽带连接已变化，未修改系统网络。请重新启动热点。'
        }
        $State.Services = @('DHCP')
        if ($EnableDns) { $State.Services += 'DNS' }
        if ($EnableProxy) { $State.Services += 'Proxy' }
        Assert-HotspotAvailable $State
        $ports = @(67)
        if ($EnableDns) { $ports += 53 }
        $icsOwner = Get-HotspotIcsOwner $State $ports $EnableProxy.IsPresent
        Assert-HotspotStartAllowed $ShouldStop
        if ($icsOwner -and !$AllowIcsPause) {
            if (!$ConfirmIcsPause) {
                throw '系统共享占用热点端口。请双击 XMUT-hotspot.exe 从窗口启动，确认其他设备不依赖共享后可仅本次允许暂停。'
            }
            $decision = & $ConfirmIcsPause
            if ($decision -isnot [bool] -or !$decision) { throw '未同意临时暂停系统共享，已取消启动热点。' }
        }
        Assert-HotspotStartAllowed $ShouldStop
        if ($OnProgress) { $null = & $OnProgress }
        $legacy = @(Get-HotspotLegacyRules)
        Assert-HotspotStartAllowed $ShouldStop
        if ($icsOwner) {
            Suspend-HotspotIcs $State $ports $EnableProxy.IsPresent $icsOwner $upstreamAlias $ShouldStop $OnProgress
        }
        if (-not (Test-HotspotAdapter $State -RequireUp)) { throw '热点网卡已变化，请重新启动热点。' }
        # One-way migration. Never re-open the old machine-wide exceptions.
        if ($legacy.Count) {
            Assert-HotspotStartAllowed $ShouldStop
            Save-HotspotRecoveryRecord $State 'Legacy'
            Assert-HotspotStartAllowed $ShouldStop
            foreach ($old in Get-HotspotLegacyRules) {
                if ($old.Name -cnotin $legacy.Name) { throw '旧版防火墙规则已变化，请先核对。' }
                Assert-HotspotStartAllowed $ShouldStop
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
            $originalDhcp = [string]$link.Dhcp
            $State.RestoreDhcp = $originalDhcp -eq 'Enabled'
            try {
                Assert-HotspotStartAllowed $ShouldStop
                Save-HotspotRecoveryRecord $State 'Address'
                if (Get-HotspotAddresses $State | Where-Object { $_.IPAddress -notlike '169.254.*' }) {
                    throw '热点网卡已有新地址，未覆盖。'
                }
                Assert-HotspotWriteTarget $State $State.HotspotIndex -Dhcp $originalDhcp -ShouldStop $ShouldStop
            } catch {
                # No provider call was made. Do not touch DHCP on rollback.
                $State.RestoreDhcp = $false
                throw
            }
            try {
                New-NetIPAddress -InterfaceIndex $State.HotspotIndex -AddressFamily IPv4 -IPAddress $State.Gateway -PrefixLength 24 -PolicyStore ActiveStore -ErrorAction Stop | Out-Null
            } finally {
                try { Confirm-HotspotWriteTarget $State $State.HotspotIndex }
                catch {
                    # We cannot assume that the original interface lost DHCP.
                    $State.RestoreDhcp = $false
                    throw
                }
            }
            $State.AddressAdded = $true
            Save-HotspotRecoveryRecord $State 'AddressAdded'
        }
        for ($attempt = 0; $attempt -lt 20; $attempt++) {
            Assert-HotspotStartAllowed $ShouldStop
            if ($OnProgress) { $null = & $OnProgress }
            $gateway = Get-HotspotAddresses $State | Where-Object {
                $_.IPAddress -eq $State.Gateway -and $_.PrefixLength -eq 24 -and $_.AddressState -eq 'Preferred'
            }
            if ($gateway) { break }
            Start-Sleep -Milliseconds 250
        }
        if (-not $gateway) { throw '热点网关地址未通过检查，可能存在地址冲突。' }
        Assert-HotspotStartAllowed $ShouldStop
        Save-HotspotRecoveryRecord $State 'Nat'
        Assert-HotspotAvailable $State
        if (!(Test-HotspotAdapter $State -RequireUp)) { throw '热点网卡已变化，未创建共享网络。' }
        Assert-HotspotStartAllowed $ShouldStop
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
            Assert-HotspotStartAllowed $ShouldStop
            if ($OnProgress) { $null = & $OnProgress }
            Start-Sleep -Milliseconds 250
            $nat = Get-NetNat -Name $State.NatName -ErrorAction Stop
            if (!$nat -or $nat.Name -cne $State.NatName -or $nat.InternalIPInterfaceAddressPrefix -ne $State.Subnet -or
                ($State.NatInstance -and [string]$nat.InstanceID -cne $State.NatInstance)) {
                throw '等待 WinNAT 激活时配置已变化，已停止启动。'
            }
        }
        if (-not $nat.Active) { throw 'WinNAT 未及时激活，请检查系统共享组件后重试。' }
        foreach ($index in @($State.HotspotIndex, $State.UpstreamIndex)) {
            if ($OnProgress) { $null = & $OnProgress }
            $link = Get-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
            if ($index -eq $State.HotspotIndex) {
                if ($link.InterfaceAlias -ne $State.HotspotAlias -or !(Test-HotspotAdapter $State -RequireUp)) {
                    throw '热点网卡已变化，未修改转发。'
                }
                $stage = 'ForwardHotspot'
            } else {
                if ($link.ConnectionState -ne 'Connected' -or !(Test-HotspotUplinkIdentity $State $link -AllowExistingForwarding)) {
                    throw '宽带连接已变化，未修改转发。'
                }
                $stage = 'ForwardUpstream'
            }
            if ($link.Forwarding -eq 'Disabled') {
                Assert-HotspotStartAllowed $ShouldStop
                Save-HotspotRecoveryRecord $State $stage
                Assert-HotspotWriteTarget $State $index -Forwarding 'Disabled' -ShouldStop $ShouldStop
                try {
                    Set-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4 -PolicyStore ActiveStore -Forwarding Enabled -ErrorAction Stop
                } finally { Confirm-HotspotWriteTarget $State $index }
                $State.ForwardingChanges[$index] = $link.InterfaceAlias
            } elseif ($link.Forwarding -ne 'Enabled') { throw "无法确认网卡 $index 的 IPv4 转发状态。" }
        }
        Assert-HotspotStartAllowed $ShouldStop
        if ($OnProgress) { $null = & $OnProgress }
        Save-HotspotRecoveryRecord $State 'Rules'
        Add-HotspotRule $State 'DHCP' 'UDP' 67 $ShouldStop
        if ($EnableDns) { Add-HotspotRule $State 'DNS' 'UDP' 53 $ShouldStop }
        if ($EnableProxy) { Add-HotspotRule $State 'Proxy' 'TCP' 8080 $ShouldStop }
        Assert-HotspotStartAllowed $ShouldStop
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
                try {
                    Set-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4 -PolicyStore ActiveStore -Forwarding Disabled -ErrorAction Stop
                } finally { Confirm-HotspotWriteTarget $State $index }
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
                    if (!(Test-HotspotAdapter $State)) { throw '网卡身份变化，未移除地址。' }
                    try {
                        Remove-NetIPAddress -InterfaceIndex $State.HotspotIndex -AddressFamily IPv4 -IPAddress $State.Gateway -PrefixLength 24 -PolicyStore ActiveStore -Confirm:$false -ErrorAction Stop
                    } finally { Confirm-HotspotWriteTarget $State $State.HotspotIndex }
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
                    if (!(Test-HotspotAdapter $State)) { throw '网卡身份变化，未修改 DHCP。' }
                    try {
                        Set-NetIPInterface -InterfaceIndex $State.HotspotIndex -AddressFamily IPv4 -PolicyStore ActiveStore -Dhcp Enabled -ErrorAction Stop
                    } finally { Confirm-HotspotWriteTarget $State $State.HotspotIndex }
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
    if ($State.UnverifiedWrite) { $State.RestoreErrors += '写入网卡的归属无法确认，请联系管理员核对。' }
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
