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
        FailedOperation = ''; FailureCode = ''
        Program = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        Started = $false; Restored = $true; RestoreErrors = @()
        HotspotGuid = $null; HotspotAlias = $null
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

function Test-HotspotAdapter {
    param($State, [switch]$RequireUp)
    $adapter = Get-NetAdapter -InterfaceIndex $State.HotspotIndex -IncludeHidden -ErrorAction Stop
    if ($RequireUp -and $adapter.Status -ne 'Up') { return $false }
    return ($adapter.InterfaceGuid -eq $State.HotspotGuid -and $adapter.Name -eq $State.HotspotAlias)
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
    # Undo an invalid response immediately using the just-created object.
    try {
        $bound = Get-NetFirewallInterfaceFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop
        if (($bound.InterfaceAlias -join ',') -ne $State.HotspotAlias) { throw "防火墙规则 $Service 未正确绑定到热点网卡。" }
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
        if (-not $adapter.InterfaceGuid -or $adapter.Status -ne 'Up' -or
            $adapter.InterfaceDescription -notlike '*Wi-Fi Direct Virtual Adapter*') {
            throw '热点网卡未就绪，未修改系统网络。'
        }
        $State.HotspotGuid = $adapter.InterfaceGuid
        $State.HotspotAlias = $adapter.Name
        $upstream = Get-NetIPInterface -InterfaceIndex $State.UpstreamIndex -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
        $upstreamAlias = $upstream.InterfaceAlias
        Assert-HotspotAvailable $State
        $ports = @(67)
        if ($EnableDns) { $ports += 53 }
        $icsOwner = Get-HotspotIcsOwner $State $ports $EnableProxy.IsPresent
        if ($icsOwner -and !$AllowIcsPause) {
            if (!$ConfirmIcsPause) {
                throw '系统共享占用热点端口。请双击 Hotspot.cmd 从窗口启动，确认其他设备不依赖共享后可仅本次允许暂停。'
            }
            $decision = & $ConfirmIcsPause
            if ($decision -isnot [bool] -or !$decision) { throw '未同意临时暂停系统共享，已取消启动热点。' }
        }
        $legacy = @(Get-HotspotLegacyRules)
        if ($icsOwner) {
            # The prompt and the firewall checks can take time. Consent is
            # scoped to this adapter, this owner and this one shared session.
            Assert-HotspotAvailable $State
            if (!(Test-HotspotAdapter $State -RequireUp)) { throw '热点网卡已变化，请重新启动热点。' }
            $current = Get-NetIPInterface -InterfaceIndex $State.UpstreamIndex -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
            if (!$current -or $current.InterfaceAlias -ne $upstreamAlias -or $current.ConnectionState -ne 'Connected') {
                throw '宽带连接已变化，请重新启动热点。'
            }
            $ownerNow = Get-HotspotIcsOwner $State $ports $EnableProxy.IsPresent
            if ($ownerNow -and $ownerNow -ne $icsOwner) { throw '系统共享服务已重新启动，请重新确认。' }
            $icsOwner = $ownerNow
        }
        if ($icsOwner) {
            # Do not force-stop dependent services or change startup type.
            Stop-Service -Name SharedAccess -ErrorAction Stop
            $State.IcsPaused = $true
            Start-Sleep -Milliseconds 800
            if (Get-HotspotBusyUdp $State $ports) { throw '临时暂停系统共享后热点端口仍被占用。' }
            Assert-HotspotAvailable $State
        }
        if (-not (Test-HotspotAdapter $State -RequireUp)) { throw '热点网卡已变化，请重新启动热点。' }
        # One-way migration. Never re-open the old machine-wide exceptions.
        foreach ($old in $legacy) {
            Disable-NetFirewallRule -PolicyStore PersistentStore -Name $old.Name -ErrorAction Stop
            Write-Warning "已禁用旧版全局规则 $($old.DisplayName)，退出热点时不会重新开放。"
        }
        $gateway = Get-HotspotAddresses $State | Where-Object { $_.IPAddress -eq $State.Gateway }
        if (-not $gateway) {
            $link = Get-NetIPInterface -InterfaceIndex $State.HotspotIndex -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
            # New-NetIPAddress can disable DHCP even if DAD later fails.
            $State.RestoreDhcp = $link.Dhcp -eq 'Enabled'
            New-NetIPAddress -InterfaceIndex $State.HotspotIndex -AddressFamily IPv4 -IPAddress $State.Gateway -PrefixLength 24 -PolicyStore ActiveStore -ErrorAction Stop | Out-Null
            $State.AddressAdded = $true
        }
        for ($attempt = 0; $attempt -lt 20; $attempt++) {
            $gateway = Get-HotspotAddresses $State | Where-Object {
                $_.IPAddress -eq $State.Gateway -and $_.PrefixLength -eq 24 -and $_.AddressState -eq 'Preferred'
            }
            if ($gateway) { break }
            Start-Sleep -Milliseconds 250
        }
        if (-not $gateway) { throw '热点网关地址未通过检查，可能存在地址冲突。' }
        # Write intent first. The unpredictable NAT name also identifies the
        # narrow crash window before New-NetNat returns its instance ID.
        $State.Services = @('DHCP')
        if ($EnableDns) { $State.Services += 'DNS' }
        if ($EnableProxy) { $State.Services += 'Proxy' }
        Save-HotspotRecoveryRecord $State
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
        $State.NatInstance = [string]$nat.InstanceID
        $State.NatCreated = $true
        Save-HotspotRecoveryRecord $State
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
            if ($link.Forwarding -eq 'Disabled') {
                Set-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4 -PolicyStore ActiveStore -Forwarding Enabled -ErrorAction Stop
                $State.ForwardingChanges[$index] = $link.InterfaceAlias
            } elseif ($link.Forwarding -ne 'Enabled') { throw "无法确认网卡 $index 的 IPv4 转发状态。" }
        }
        Add-HotspotRule $State 'DHCP' 'UDP' 67
        if ($EnableDns) { Add-HotspotRule $State 'DNS' 'UDP' 53 }
        if ($EnableProxy) { Add-HotspotRule $State 'Proxy' 'TCP' 8080 }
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
            Remove-HotspotRecoveryRules -Id $State.Id -Services $created -Alias $State.HotspotAlias -Program $State.Program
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
    foreach ($index in @($State.ForwardingChanges.Keys)) {
        try {
            # Looking up a disconnected PPP index directly raises an error.
            # If the interface vanished, its ActiveStore override is gone.
            $link = Get-NetIPInterface -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop |
                Where-Object { $_.InterfaceIndex -eq $index }
            if (-not $link) {
                $State.ForwardingChanges.Remove($index)
                continue
            }
            if ($link.InterfaceAlias -ne $State.ForwardingChanges[$index] -or
                ($index -eq $State.HotspotIndex -and -not (Test-HotspotAdapter $State))) { throw '网卡身份变化，未修改转发。' }
            if ($link.Forwarding -eq 'Enabled') {
                Set-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4 -PolicyStore ActiveStore -Forwarding Disabled -ErrorAction Stop
            }
            $State.ForwardingChanges.Remove($index)
        } catch { $State.RestoreErrors += "IPv4 转发 $index $($_.Exception.Message)" }
    }
    if ($State.AddressAdded -or $State.RestoreDhcp) {
        try {
            if (-not (Test-HotspotAdapter $State)) { throw '网卡身份变化，未修改地址。' }
            if ($State.AddressAdded) {
                $gateway = Get-HotspotAddresses $State | Where-Object { $_.IPAddress -eq $State.Gateway }
                if ($gateway) {
                    if ($gateway.PrefixLength -ne 24) { throw '热点地址前缀已改变，未移除。' }
                    Remove-NetIPAddress -InterfaceIndex $State.HotspotIndex -AddressFamily IPv4 -IPAddress $State.Gateway -PrefixLength 24 -PolicyStore ActiveStore -Confirm:$false -ErrorAction Stop
                }
                $State.AddressAdded = $false
            }
            if ($State.RestoreDhcp) {
                $link = Get-NetIPInterface -InterfaceIndex $State.HotspotIndex -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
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
            if ((Get-Service -Name SharedAccess -ErrorAction Stop).Status -ne 'Running') {
                Start-Service -Name SharedAccess -ErrorAction Stop
            }
            $State.IcsPaused = $false
        } catch { $State.RestoreErrors += "系统共享 $($_.Exception.Message)" }
    }
    if ($State.Journaled -and !$State.NatCreated -and !$State.Rules.Count) {
        try {
            Clear-HotspotRecoveryRecord $State.Id
            $State.Journaled = $false
        } catch { $State.RestoreErrors += "恢复记录 $($_.Exception.Message)" }
    }
    $State.Restored = $State.RestoreErrors.Count -eq 0
    foreach ($message in $State.RestoreErrors) { Write-Warning $message }
}
