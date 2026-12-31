# Windows PowerShell 5.1. Importing this file is read-only.
# A machine-wide lock protects the entire session, including the reconnect wait.
# LocalAppData is writable by the user. Never use it to authorize elevated cleanup.
function Enter-HotspotMachineLock {
    $lock = [Threading.Mutex]::new($false, 'Global\PPPoEHotspot-Network-v1')
    try {
        try { $held = $lock.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $held = $true }
        if (!$held) { throw '本机已有热点进程在运行，请先从原账户正常关闭热点。' }
        return $lock
    } catch { $lock.Dispose(); throw }
}

function Get-HotspotStoredValue {
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine','Registry64')
    try {
        $key = $base.OpenSubKey('SOFTWARE\PPPoE-Hotspot\Recovery', $false)
        if (!$key) { return }
        try {
            $raw = $key.GetValue('Pending', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            if ($null -eq $raw) { return }
            if ($key.GetValueKind('Pending') -ne [Microsoft.Win32.RegistryValueKind]::String) {
                throw '热点恢复记录类型异常，未修改网络。'
            }
            return [string]$raw
        } finally { $key.Dispose() }
    } finally { $base.Dispose() }
}

function Set-HotspotStoredValue([string]$Value) {
    # Flush the single REG_SZ before each mutation, including changes that
    # precede the persistent NAT and firewall rules.
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine','Registry64')
    try {
        $key = $base.CreateSubKey('SOFTWARE\PPPoE-Hotspot\Recovery')
        try {
            if ($Value) { $key.SetValue('Pending', $Value, [Microsoft.Win32.RegistryValueKind]::String) }
            else { $key.DeleteValue('Pending', $false) }
            $key.Flush()
        } finally { $key.Dispose() }
    } finally { $base.Dispose() }
}

function Get-HotspotRecoveryRecord($raw = (Get-HotspotStoredValue)) {
    if ($null -eq $raw) { return }
    try {
        if (!$raw -or $raw.Length -gt 8192 -or $raw.TrimStart()[0] -ne '{') { throw 'format' }
        $r = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
        if (($r.Version -isnot [int] -and $r.Version -isnot [long]) -or $r.Version -notin 1,2 -or
            $r.Name -isnot [string] -or $r.Subnet -isnot [string] -or $r.Id -isnot [string] -or $r.Id -cnotmatch '\A[0-9a-f]{32}\z' -or
            $r.Subnet -cne '192.168.137.0/24' -or
            ($r.Name -cne (Get-HotspotNatName $r.Id) -and $r.Name -cne ('DSHHotspot-' + $r.Id)) -or
            $r.Alias -isnot [string] -or [string]::IsNullOrWhiteSpace($r.Alias) -or $r.Alias -match '[\x00-\x1f]' -or
            $r.Program -isnot [string] -or $r.Program -notmatch '\\powershell\.exe\z' -or
            $r.Instance -isnot [string] -or $r.Services -isnot [array] -or
            ($r.Services -join ',') -cnotmatch '\ADHCP(,DNS)?(,Proxy)?\z') { throw 'fields' }
        # Old journals have no NetLuid. Never interpret a malformed value as
        # an old journal or round a 64-bit identifier through a JSON number.
        [uint64]$number = 0
        if ($r.PSObject.Properties['NetLuid'] -and ($r.NetLuid -isnot [string] -or
            $r.NetLuid -cnotmatch '\A[1-9][0-9]{0,19}\z' -or ![uint64]::TryParse($r.NetLuid,[ref]$number))) { throw 'interface' }
        foreach ($svc in $r.Services) {
            if ($svc -isnot [string] -or $svc -cnotin @('DHCP','DNS','Proxy')) { throw 'service' }
        }
        if ($r.PSObject.Properties['UnverifiedWrite'] -and
            ($r.Version -ne 2 -or $r.UnverifiedWrite -isnot [bool] -or !$r.UnverifiedWrite)) { throw 'uncertain identity' }
        if ($r.Version -eq 2) {
            if ($r.Name -cne (Get-HotspotNatName $r.Id) -or $r.Stage -isnot [string] -or
                $r.Stage -cnotin 'PauseIcs','IcsPaused','Legacy','Address','AddressAdded','Nat','NatCreated','ForwardHotspot','ForwardUpstream','Rules','Ready' -or
                $r.UpstreamAlias -isnot [string] -or [string]::IsNullOrWhiteSpace($r.UpstreamAlias) -or
                $r.UpstreamAlias -match '[\x00-\x1f]' -or $r.HotspotGuid -isnot [string] -or
                [guid]$r.HotspotGuid -eq [guid]::Empty -or $r.UpstreamGuid -isnot [string] -or
                ($r.UpstreamGuid -and [guid]$r.UpstreamGuid -eq [guid]::Empty)) { throw 'identity' }
            foreach ($field in 'HotspotIndex','UpstreamIndex') {
                if (($r.$field -isnot [int] -and $r.$field -isnot [long]) -or
                    $r.$field -lt 1 -or $r.$field -gt [int]::MaxValue) { throw 'index' }
            }
            if ($r.HotspotIndex -eq $r.UpstreamIndex) { throw 'index' }
            foreach ($field in 'IcsPaused','AddressAdded','RestoreDhcp','HotspotForwarded','UpstreamForwarded') {
                if ($r.$field -isnot [bool]) { throw 'flags' }
            }
            if (($r.Stage -cin 'PauseIcs','IcsPaused','Legacy','Address','AddressAdded','Nat' -and $r.Instance) -or
                ($r.RestoreDhcp -and !$r.AddressAdded -and $r.Stage -cne 'Address') -or
                ($r.Stage -ceq 'IcsPaused' -and !$r.IcsPaused) -or
                ($r.Stage -ceq 'AddressAdded' -and !$r.AddressAdded)) { throw 'stage' }
        } elseif ($r.PSObject.Properties['Stage'] -or $r.PSObject.Properties['HotspotGuid']) {
            throw 'downgrade'
        }
        return $r
    } catch { throw '热点恢复记录不完整，无法确认归属。已保留原配置，请先核对维护文档。' }
}

function Save-HotspotRecoveryRecord($State, [string]$Stage) {
    $previous = Get-HotspotStoredValue
    if (($State.Journaled -and ![string]::Equals($previous, $State.JournalRaw, [StringComparison]::Ordinal)) -or
        (!$State.Journaled -and $null -ne $previous)) {
        throw '本机已有其他热点恢复记录，未覆盖。'
    }
    $record = [ordered]@{
        Version=2; Id=$State.Id; Name=$State.NatName; Subnet=$State.Subnet
        Instance=[string]$State.NatInstance; Alias=$State.HotspotAlias
        Program=$State.Program; Services=[string[]]$State.Services
        Stage=$Stage; HotspotGuid=[string]$State.HotspotGuid; HotspotIndex=$State.HotspotIndex
        UpstreamAlias=$State.UpstreamAlias; UpstreamIndex=$State.UpstreamIndex; UpstreamGuid=$State.UpstreamGuid
        IcsPaused=$State.IcsPaused; AddressAdded=$State.AddressAdded; RestoreDhcp=$State.RestoreDhcp
        HotspotForwarded=$State.ForwardingChanges.ContainsKey($State.HotspotIndex)
        UpstreamForwarded=$State.ForwardingChanges.ContainsKey($State.UpstreamIndex)
    }
    if ($State.NetLuid) { $record.NetLuid = [string]$State.NetLuid }
    if ($State.UnverifiedWrite) {
        # This may happen during rollback. Preserve the exact previous intent
        # and resource identities, even after a partial in-memory cleanup.
        if (!$State.Journaled -or !$previous) { throw '未找到可核对的写入记录。' }
        $record = Get-HotspotRecoveryRecord $previous
        if ($record.Id -cne $State.Id) { throw '热点恢复记录已变化，请重新检查。' }
        $record | Add-Member -NotePropertyName UnverifiedWrite -NotePropertyValue $true -Force
    }
    $raw = ConvertTo-Json -InputObject $record -Compress -Depth 3
    $null = Get-HotspotRecoveryRecord $raw
    Set-HotspotStoredValue $raw
    if (![string]::Equals((Get-HotspotStoredValue), $raw, [StringComparison]::Ordinal)) {
        throw '无法验证热点恢复记录，已中止启动。'
    }
    $State.Stage = $Stage
    $State.JournalRaw = $raw
    $State.Journaled = $true
}

function Clear-HotspotRecoveryRecord([string]$Id, [string]$Expected, [switch]$AfterInterruption, [scriptblock]$ShouldStop) {
    $raw = Get-HotspotStoredValue
    $r = Get-HotspotRecoveryRecord $raw
    if (!$r) { return }
    if ($r.Id -cne $Id -or ($Expected -and ![string]::Equals($raw, $Expected, [StringComparison]::Ordinal))) {
        throw '热点恢复记录已变化，请重新检查。'
    }
    # Also cover providers reporting failure *after* creating a NAT or rule.
    if (@(Get-NetNat -ErrorAction Stop | Where-Object Name -eq $r.Name).Count -or
        @(Get-NetFirewallRule -PolicyStore PersistentStore -Name "DSH-$Id-*" -ErrorAction Stop |
            Where-Object { $_.Name -cin @("DSH-$Id-DHCP","DSH-$Id-DNS","DSH-$Id-Proxy") }).Count) {
        throw '上次热点配置尚未完全释放，已保留恢复记录。请稍后重试。'
    }
    # A provider can throw after it applied a change, leaving the journal at
    # its pre-call stage. Do not treat missing success flags as a clean stop.
    if ($AfterInterruption -or $r.UnverifiedWrite -or $r.Stage -cin 'PauseIcs','Address','ForwardHotspot','ForwardUpstream') {
        $pending = @(Get-HotspotPendingReview $r)
        if ($pending.Count) {
            throw "上次热点退出后仍需检查$($pending -join '、')。为避免影响其他软件，已保留这些设置和恢复记录。请联系管理员核对后重试。"
        }
    }
    if (![string]::Equals((Get-HotspotStoredValue), $raw, [StringComparison]::Ordinal)) {
        throw '热点恢复记录已变化，请重新检查。'
    }
    if ($ShouldStop) { Assert-HotspotStartAllowed $ShouldStop }
    Set-HotspotStoredValue ''
}

function Assert-HotspotNatOwner($Nat, [string]$Name, [string]$Instance) {
    if (@($Nat).Count -ne 1 -or $Name -cnotmatch '\A(?:HS[A-Z2-7]{8}|DSHHotspot-[0-9a-f]{32})\z' -or $Nat.Name -cne $Name -or
        $Nat.InternalIPInterfaceAddressPrefix -cne '192.168.137.0/24' -or
        ($Instance -and [string]$Nat.InstanceID -cne $Instance) -or
        $Nat.ExternalIPInterfaceAddressPrefix) {
        throw '同名 WinNAT 的标识或网段已变化，保留原配置。请核对网络设置。'
    }
    if (@(Get-NetNatStaticMapping -ErrorAction Stop | Where-Object NatName -eq $Name).Count) {
        throw '热点 WinNAT 包含额外的静态端口映射，已保留以免影响其他软件。'
    }
    # An automatic NAT (no external prefix) reserves port pools on host IPv4
    # addresses. These are not static port forwards. Do not assume how many
    # addresses exist or hard-code a port range, adapter name or system locale.
    $endpoints = @(Get-NetNatExternalAddress -ErrorAction Stop | Where-Object NatName -eq $Name)
    if ($endpoints.Count) {
        $local = @(Get-NetIPAddress -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop |
            Where-Object { $_.AddressState -notin @('Duplicate','Invalid') })
        foreach ($item in $endpoints) {
            if (!$item.IPAddress -or $item.IPAddress -notin $local.IPAddress -or
                [int]$item.PortStart -lt 1 -or [int]$item.PortEnd -le [int]$item.PortStart -or [int]$item.PortEnd -gt 65535) {
                throw '热点 WinNAT 的外部地址或端口范围无法确认，已保留原配置。'
            }
        }
    }
}

function Get-HotspotRecoveryPlan([hashtable]$Evidence) {
    $raw = Get-HotspotStoredValue
    $record = Get-HotspotRecoveryRecord $raw
    $nats = @(Get-NetNat -ErrorAction Stop)
    if ($nats.Count) {
        if (!$record -or $nats.Count -ne 1 -or $nats[0].Name -cne $record.Name) {
            if ($null -ne $Evidence) { $Evidence.ReasonCode = 'Conflict' }
            if ($nats.Count -eq 1 -and $nats[0].Name -eq 'DSHHotspot') {
                throw '发现旧名称 DSHHotspot，无法确认归属。请先在旧版中关闭热点。若旧版已退出，请按排查指南核对，程序不会自动删除。'
            }
            throw '已有其他或无法确认归属的 WinNAT 配置。请检查正在使用的共享或虚拟网络，程序不会覆盖它们。'
        }
        if ([string]::IsNullOrWhiteSpace($record.Instance)) {
            throw '上次启动未记录共享网络的实例，无法确认归属。已保留配置，请联系管理员核对。'
        }
        Assert-HotspotNatOwner $nats[0] $record.Name $record.Instance
    }
    if (!$record) { return }
    $rules = @(Get-HotspotRecoveryRules -Id $record.Id -Services $record.Services -Alias $record.Alias -Program $record.Program -NetLuid $record.NetLuid)
    if ($rules.Count -and $record.Version -eq 2 -and $record.Stage -cnotin 'Rules','Ready') {
        throw '上次启动未进入防火墙配置阶段，已保留同名规则。'
    }
    if (($nats.Count -or $rules.Count) -and @(Get-ActiveWfd).Count) {
        if ($null -ne $Evidence) { $Evidence.ReasonCode = 'Conflict' }
        throw '有活动的 Wi-Fi Direct 设备。请先关闭其他热点或投屏，再重试恢复。'
    }
    return [pscustomobject]@{ Record=$record; Raw=$raw; Nat=$nats[0]; RuleCount=$rules.Count }
}

# A service or ActiveStore setting carries no session ID. On a later run
# compare only, even when an operation was recorded as successful. Presence
# of the expected value does not prove that another program hasn't set it.
function Get-HotspotPendingReview($Record) {
    if ($Record.Version -ne 2) { return }
    if ($Record.UnverifiedWrite) { '写入网卡的归属（需管理员人工核对）' }
    if (($Record.IcsPaused -or $Record.Stage -ceq 'PauseIcs') -and
        (Get-Service -Name SharedAccess -ErrorAction Stop).Status -ne 'Running') { '系统共享' }
    $address = $Record.AddressAdded -or $Record.Stage -ceq 'Address'
    $ap = $Record.HotspotForwarded -or $Record.Stage -ceq 'ForwardHotspot'
    $ppp = $Record.UpstreamForwarded -or $Record.Stage -ceq 'ForwardUpstream'
    if (!$address -and !$ap -and !$ppp) { return }
    # A clean result is only conclusive if a second, independent enumeration
    # agrees. A provider may renumber an adapter between the link, card and
    # address queries; a stable pre-existing renumbering is safe to inspect.
    $first = @{}
    $pending = @(Get-HotspotInterfaceReview $Record $address $ap $ppp $first)
    if ($pending.Count) { return $pending }
    $second = @{}
    $pending = @(Get-HotspotInterfaceReview $Record $address $ap $ppp $second)
    if ($pending.Count) { return $pending }
    if ($first.Count -ne $second.Count) { '网卡设置归属'; return }
    foreach ($key in $first.Keys) {
        if (!$second.ContainsKey($key) -or $first[$key] -cne $second[$key]) { '网卡设置归属'; return }
    }
}

function Get-HotspotInterfaceReview($Record, [bool]$Address, [bool]$Ap, [bool]$Ppp, [hashtable]$Snapshot) {
    $links = @(Get-NetIPInterface -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop)
    if (!$links.Count) { '网卡设置归属'; return }
    # Neither an old index nor an alias can exclude a renamed, renumbered
    # interface. Prefer an exact GUID. If it disappeared, inspect unidentified
    # links for the recorded changes before retiring the journal.
    $cards = @()
    if ($address -or $ap) { $cards = @(Get-NetAdapter -IncludeHidden -ErrorAction Stop) }
    $hotspot = @()
    $uplink = @()
    $unknown = @()
    foreach ($link in $links) {
        $key = [string]$link.InterfaceIndex
        if (!$key -or $Snapshot.ContainsKey($key)) { '网卡设置归属'; return }
        $card = @($cards | Where-Object { $_.InterfaceIndex -eq $link.InterfaceIndex })
        $Snapshot[$key] = "unknown|$($link.InterfaceAlias)"
        if ($card.Count -gt 1 -or ($card.Count -and $card[0].Name -and $card[0].Name -ne $link.InterfaceAlias)) {
            $unknown += $link
            continue
        }
        $id = if ($card.Count -and $card[0].InterfaceGuid) { $card[0].InterfaceGuid }
              else { Get-HotspotUplinkGuid $link.InterfaceIndex $link.InterfaceAlias }
        $Snapshot[$key] = "$id|$($card.NetLuid)|$($link.InterfaceAlias)"
        if (!$id -or [guid]$id -eq [guid]::Empty) { $unknown += $link }
        elseif ([guid]$id -eq [guid]$Record.HotspotGuid) { $hotspot += $link }
        elseif ($Record.UpstreamGuid -and [guid]$id -eq [guid]$Record.UpstreamGuid) { $uplink += $link }
    }
    if ($address -or $ap) {
        if ($hotspot.Count -gt 1) { '热点网卡设置归属' }
        $identified = $hotspot.Count -eq 1
        $gateways = @()
        if ($address) {
            # Get-NetIPInterface and Get-NetIPAddress are separate snapshots.
            # A missing IPv4 link cannot rule out a gateway on a moved adapter.
            $gateways = @(Get-NetIPAddress -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop |
                Where-Object { $_.IPAddress -eq '192.168.137.1' })
            foreach ($gateway in $gateways) {
                if ($gateway.InterfaceIndex -in $links.InterfaceIndex) { continue }
                $owner = @($cards | Where-Object { $_.InterfaceIndex -eq $gateway.InterfaceIndex })
                if ($owner.Count -ne 1 -or !$owner[0].InterfaceGuid -or [guid]$owner[0].InterfaceGuid -eq [guid]::Empty -or
                    [guid]$owner[0].InterfaceGuid -eq [guid]$Record.HotspotGuid) {
                    '热点地址归属'
                    break
                }
            }
        }
        # A crash inside a write can precede the post-call identity check.
        # A replacement is never ours to alter. Its settings at the old
        # index may still be evidence of the unconfirmed operation.
        if ($Record.Stage -cin 'Address','ForwardHotspot' -and $Record.HotspotIndex -notin $hotspot.InterfaceIndex) {
            $old = @($links | Where-Object { $_.InterfaceIndex -eq $Record.HotspotIndex })
            if ($Record.Stage -ceq 'Address' -and ($Record.HotspotIndex -in $gateways.InterfaceIndex -or
                ($Record.RestoreDhcp -and $old.Count -and $old[0].Dhcp -ne 'Enabled'))) { '热点地址归属' }
            if ($Record.Stage -ceq 'ForwardHotspot' -and $old.Count -and $old[0].Forwarding -ne 'Disabled') { '热点转发归属' }
        }
        if (!$hotspot.Count) { $hotspot = $unknown }
        foreach ($link in $hotspot) {
            $forwarded = $ap -and $link.Forwarding -ne 'Disabled'
            $assigned = $address -and (($Record.RestoreDhcp -and $link.Dhcp -ne 'Enabled') -or
                $link.InterfaceIndex -in $gateways.InterfaceIndex)
            if (!$identified -and ($forwarded -or $assigned)) { '热点网卡设置归属'; break }
            if ($forwarded) { '热点转发' }
            if ($assigned) { '热点地址' }
        }
    }
    if ($ppp) {
        # Older records can contain a write without the original GUID. A
        # different GUID today cannot rule out an unrecorded original ID.
        if ($Record.Stage -ceq 'ForwardUpstream' -and $Record.UpstreamIndex -notin $uplink.InterfaceIndex -and
            @($links | Where-Object { $_.InterfaceIndex -eq $Record.UpstreamIndex -and $_.Forwarding -ne 'Disabled' }).Count) {
            '宽带转发归属'
        }
        if (!$Record.UpstreamGuid) { $unknown = $links }
        if ($uplink.Count -gt 1) { '宽带转发归属' }
        elseif ($uplink.Count) {
            if ($uplink[0].Forwarding -ne 'Disabled') { '宽带转发' }
        } elseif (@($unknown | Where-Object { $_.Forwarding -ne 'Disabled' }).Count) { '宽带转发归属' }
    }
}

function Get-HotspotRecoveryHint([hashtable]$Evidence) {
    # Never take the mutex or write anything in the unprivileged GUI.
    try {
        $plan = Get-HotspotRecoveryPlan -Evidence $Evidence
        if ($plan) {
            $pending = @(Get-HotspotPendingReview $plan.Record)
            if ($null -ne $Evidence) { $Evidence.ReasonCode = 'Recovery' }
            if ($pending.Count) { return "上次热点退出后仍需检查$($pending -join '、')，开启时将核对可恢复的配置。" }
            return '检测到上次热点记录，可点“一键恢复”核对。正常开启时也会自动恢复能确认归属的 NAT 和临时防火墙规则。'
        }
        return ''
    } catch {
        # Explicit type checks keep non-security RuntimeExceptions unclassified
        # even after Windows PowerShell optimizes a frequently reused handler.
        $cause = $_.Exception.GetBaseException()
        if ($cause -is [UnauthorizedAccessException] -or $cause -is [System.Security.SecurityException]) {
            if ($null -ne $Evidence) { $Evidence.ReasonCode = 'Permission' }
            return '当前权限不足，开启时将以管理员权限核对共享配置。'
        }
        $denied = $_.CategoryInfo.Category -in @('PermissionDenied','SecurityError')
        if ($denied -or $_.Exception.GetBaseException() -is [Microsoft.Management.Infrastructure.CimException]) {
            if ($null -ne $Evidence) { $Evidence.ReasonCode = if ($denied) { 'Permission' } else { 'Unknown' } }
            return '当前无法完整读取网络配置，开启时将以管理员权限复查。'
        }
        if ($null -ne $Evidence -and !$Evidence.ReasonCode) { $Evidence.ReasonCode = 'Unknown' }
        throw
    }
}

function Invoke-HotspotRecovery([switch]$PassThru, [scriptblock]$ShouldStop) {
    # Only automatic recovery during startup is cancellable. Always finish
    # cleanup of the current session, and keep standalone recovery separate.
    # Called only by the elevated host under the machine mutex.
    $plan = Get-HotspotRecoveryPlan
    if (!$plan) {
        if ($PassThru) { return 'NoRecord' }
        return
    }
    $record = $plan.Record
    # Re-read after the slower firewall queries. Never remove by prefix.
    if (![string]::Equals((Get-HotspotStoredValue), $plan.Raw, [StringComparison]::Ordinal) -or @(Get-ActiveWfd).Count) {
        throw '热点恢复记录已变化，已停止恢复。'
    }
    if ($plan.Nat) {
        $list = @(Get-NetNat -ErrorAction Stop)
        if ($list.Count -ne 1 -or [string]$list[0].InstanceID -cne [string]$plan.Nat.InstanceID) {
            throw '恢复过程中 WinNAT 已变化，保留原配置。'
        }
        Assert-HotspotNatOwner $list[0] $record.Name $record.Instance
        if ($ShouldStop) { Assert-HotspotStartAllowed $ShouldStop }
        Remove-NetNat -InputObject $list[0] -Confirm:$false -ErrorAction Stop
    }
    if ($plan.RuleCount) {
        if ($ShouldStop) { Assert-HotspotStartAllowed $ShouldStop }
        Remove-HotspotRecoveryRules -Id $record.Id -Services $record.Services -Alias $record.Alias -Program $record.Program -NetLuid $record.NetLuid -ShouldStop $ShouldStop
    }
    Clear-HotspotRecoveryRecord $record.Id $plan.Raw -AfterInterruption -ShouldStop $ShouldStop
    if ($PassThru) { return 'Completed' }
}
