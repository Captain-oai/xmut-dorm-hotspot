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
    # A single REG_SZ replaces the entire record. Flush before creating a
    # persistent NAT, so a lost process cannot leave an unrecorded name.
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

function Get-HotspotRecoveryRecord {
    $raw = Get-HotspotStoredValue
    if ($null -eq $raw) { return }
    try {
        if (!$raw -or $raw.Length -gt 8192 -or $raw.TrimStart()[0] -ne '{') { throw 'format' }
        $r = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
        if (($r.Version -isnot [int] -and $r.Version -isnot [long]) -or $r.Version -ne 1 -or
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
        return $r
    } catch { throw '热点恢复记录不完整，无法确认归属。已保留原配置，请先核对维护文档。' }
}

function Save-HotspotRecoveryRecord($State) {
    $old = Get-HotspotRecoveryRecord
    if (($State.Journaled -and $old.Id -cne $State.Id) -or (!$State.Journaled -and $old)) {
        throw '本机已有其他热点恢复记录，未覆盖。'
    }
    $record = [ordered]@{
        Version=1; Id=$State.Id; Name=$State.NatName; Subnet=$State.Subnet
        Instance=[string]$State.NatInstance; Alias=$State.HotspotAlias
        Program=$State.Program; Services=[string[]]$State.Services
    }
    if ($State.NetLuid) { $record.NetLuid = [string]$State.NetLuid }
    Set-HotspotStoredValue (ConvertTo-Json -InputObject $record -Compress -Depth 3)
    $check = Get-HotspotRecoveryRecord
    if ($check.Id -cne $State.Id -or $check.Name -cne $State.NatName -or $check.Instance -cne [string]$State.NatInstance -or
        $check.Alias -cne $State.HotspotAlias -or [string]$check.NetLuid -cne [string]$State.NetLuid) {
        throw '无法验证热点恢复记录，已中止启动。'
    }
    $State.Journaled = $true
}

function Clear-HotspotRecoveryRecord([string]$Id) {
    $r = Get-HotspotRecoveryRecord
    if (!$r) { return }
    if ($r.Id -cne $Id) { throw '热点恢复记录已变化，请重新检查。' }
    # Also cover providers reporting failure *after* creating a NAT or rule.
    if (@(Get-NetNat -ErrorAction Stop | Where-Object Name -eq $r.Name).Count -or
        @(Get-NetFirewallRule -PolicyStore PersistentStore -Name "DSH-$Id-*" -ErrorAction Stop |
            Where-Object { $_.Name -cin @("DSH-$Id-DHCP","DSH-$Id-DNS","DSH-$Id-Proxy") }).Count) {
        throw '上次热点配置尚未完全释放，已保留恢复记录。请稍后重试。'
    }
    Set-HotspotStoredValue ''
}

function Assert-HotspotNatOwner($Nat, [string]$Name, [string]$Instance) {
    if ($Name -cnotmatch '\A(?:HS[A-Z2-7]{8}|DSHHotspot-[0-9a-f]{32})\z' -or $Nat.Name -cne $Name -or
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

function Get-HotspotRecoveryPlan {
    $record = Get-HotspotRecoveryRecord
    $nats = @(Get-NetNat -ErrorAction Stop)
    if ($nats.Count) {
        if (!$record -or $nats.Count -ne 1 -or $nats[0].Name -cne $record.Name) {
            if ($nats.Count -eq 1 -and $nats[0].Name -eq 'DSHHotspot') {
                throw '发现旧名称 DSHHotspot，无法确认归属。请先在旧版中关闭热点。若旧版已退出，请按排查指南核对，程序不会自动删除。'
            }
            throw '已有其他或无法确认归属的 WinNAT 配置。请检查正在使用的共享或虚拟网络，程序不会覆盖它们。'
        }
        Assert-HotspotNatOwner $nats[0] $record.Name $record.Instance
    }
    if (!$record) { return }
    $rules = @(Get-HotspotRecoveryRules -Id $record.Id -Services $record.Services -Alias $record.Alias -Program $record.Program -NetLuid $record.NetLuid)
    if (($nats.Count -or $rules.Count) -and @(Get-ActiveWfd).Count) {
        throw '有活动的 Wi-Fi Direct 设备。请先关闭其他热点或投屏，再重试恢复。'
    }
    return [pscustomobject]@{ Record=$record; Nat=$nats[0]; RuleCount=$rules.Count }
}

function Get-HotspotRecoveryHint {
    # Never take the mutex or write anything in the unprivileged GUI.
    try {
        $plan = Get-HotspotRecoveryPlan
        if ($plan) { return '检测到上次热点记录，开启时将先核对并自动恢复。' }
        return ''
    } catch [UnauthorizedAccessException] {
        return '当前权限不足，开启时将以管理员权限核对共享配置。'
    } catch [System.Security.SecurityException] {
        return '当前权限不足，开启时将以管理员权限核对共享配置。'
    } catch {
        if ($_.CategoryInfo.Category -in @('PermissionDenied','SecurityError') -or
            $_.Exception.GetBaseException() -is [Microsoft.Management.Infrastructure.CimException]) {
            return '当前无法完整读取网络配置，开启时将以管理员权限复查。'
        }
        throw
    }
}

function Invoke-HotspotRecovery {
    # Called only by the elevated host under the machine mutex.
    $plan = Get-HotspotRecoveryPlan
    if (!$plan) { return }
    $record = $plan.Record
    # Re-read after the slower firewall queries. Never remove by prefix.
    $current = Get-HotspotRecoveryRecord
    if ($current.Id -cne $record.Id -or $current.Name -cne $record.Name -or $current.Instance -cne $record.Instance -or
        $current.Alias -cne $record.Alias -or $current.NetLuid -cne $record.NetLuid -or $current.Program -cne $record.Program -or
        ($current.Services -join ',') -cne ($record.Services -join ',') -or @(Get-ActiveWfd).Count) {
        throw '热点恢复记录已变化，已停止恢复。'
    }
    if ($plan.Nat) {
        $list = @(Get-NetNat -ErrorAction Stop)
        if ($list.Count -ne 1 -or [string]$list[0].InstanceID -cne [string]$plan.Nat.InstanceID) {
            throw '恢复过程中 WinNAT 已变化，保留原配置。'
        }
        Assert-HotspotNatOwner $list[0] $record.Name $record.Instance
        Remove-NetNat -InputObject $list[0] -Confirm:$false -ErrorAction Stop
    }
    if ($plan.RuleCount) {
        Remove-HotspotRecoveryRules -Id $record.Id -Services $record.Services -Alias $record.Alias -Program $record.Program -NetLuid $record.NetLuid
    }
    Clear-HotspotRecoveryRecord $record.Id
}
