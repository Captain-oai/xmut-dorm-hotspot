#requires -Version 5.1
param([string]$OwnerSid, [ValidateRange(0,86400)][int]$HoldSeconds = 0, [switch]$UiConsent, [switch]$RecoverOnly,
    [ValidatePattern('\A[a-f0-9]{32}\z')][string]$RequestId)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')
. (Join-Path $PSScriptRoot 'Upstream.ps1')
. (Join-Path $PSScriptRoot 'NetworkState.ps1')
. (Join-Path $PSScriptRoot 'Wireless.ps1')
. (Join-Path $PSScriptRoot 'RecoveryRules.ps1')
. (Join-Path $PSScriptRoot 'Recovery.ps1')

function Set-HostStatus([string]$Phase, [string]$Message) {
    $previous = $script:LastStatus
    $script:Phase = $Phase
    $script:LastStatus = "$Phase/$script:Step"
    if ($Phase -eq 'Starting') {
        $script:StartingMessage = $Message
        $script:NextStarting = (Get-Date).ToUniversalTime().AddSeconds(10)
    }
    Write-HotspotJson 'state.json' ([ordered]@{
        Session=$script:Session; Cycle=$script:Cycle; Phase=$Phase; Message=$Message; Time=[DateTime]::UtcNow.ToString('o')
        Step=$script:Step; Code=$script:FailureCode; Challenge=$script:IcsChallenge; RecoverOnly=[bool]$script:RecoverOnly
        ConfigId=$script:activeConfigId; RequestId=$RequestId
    })
    # Keep only a small local log. Never persist credentials, SSIDs or device identifiers.
    if ($script:LastStatus -ne $previous -or $Phase -eq 'Error') {
        try {
            $path = Join-Path $script:AppHome 'events.log'
            $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $script:LastStatus
            if ($script:FailureCode -match '^0x[0-9A-F]{8}$') { $line += ' ' + $script:FailureCode }
            $line += [Environment]::NewLine
            if ([IO.File]::Exists($path) -and (Get-Item -LiteralPath $path).Length -gt 65536) {
                [IO.File]::WriteAllText($path, $line)
            } else { [IO.File]::AppendAllText($path, $line) }
        } catch { }
    }
}

function Read-ImmediateStopSignal {
    [IO.File]::ReadAllText((Join-Path $script:AppHome 'stop.json'))
}

function Test-HostStop([switch]$Immediate) {
    if ([DateTime]::UtcNow -ge $script:Deadline) { return $true }
    if ($Immediate) {
        # Never spend the JSON retry window between a network identity check
        # and its write. Only a genuinely absent stop file means no request.
        try {
            $text = Read-ImmediateStopSignal
            $request = ConvertFrom-Json -InputObject $text -ErrorAction Stop
            if (!$text.TrimStart().StartsWith('{') -or $request.Session -isnot [string] -or
                $request.Session -cnotmatch '\A[a-f0-9]{32}\z') { throw 'Invalid stop signal' }
        } catch [IO.FileNotFoundException] { return $false }
        catch { throw '暂时无法核对取消请求，已中止启动。请检查本地状态文件后重试。' }
    } else {
        $request = Read-HotspotJson 'stop.json'
    }
    return ($request -and $request.Session -ceq $script:Session)
}

function Wait-HotspotIcsApproval($ExpectedLink) {
    $script:IcsChallenge = [Guid]::NewGuid().ToString('N')
    $limit = [DateTime]::UtcNow.AddSeconds(60)
    try {
        $prompt = 'Windows 系统共享占用了热点端口。暂停会中断其他共享设备。可仅本次允许，结束后会尝试恢复。60 秒未选择将取消。'
        Set-HostStatus 'IcsConsent' $prompt
        $nextConsent = [DateTime]::UtcNow.AddSeconds(10)
        while ([DateTime]::UtcNow -lt $limit -and !(Test-HostStop)) {
            if ([DateTime]::UtcNow -ge $nextConsent) {
                Set-HostStatus 'IcsConsent' $prompt
                $nextConsent = [DateTime]::UtcNow.AddSeconds(10)
            }
            $reply = Read-HotspotJson 'allow-ics.json'
            if ($reply -and $reply.Session -ceq $script:Session -and $reply.Challenge -ceq $script:IcsChallenge) {
                $current = Get-HotspotUplink $ExpectedLink.Name
                if ($current.Index -ne $ExpectedLink.Index -or $current.Address -ne $ExpectedLink.Address -or
                    ($ExpectedLink.InterfaceGuid -and $current.InterfaceGuid -and $current.InterfaceGuid -ne $ExpectedLink.InterfaceGuid)) {
                    throw '宽带已变化。未暂停系统共享，请重新开启。'
                }
                if (Test-HostStop) { return $false }
                Set-HostStatus 'Starting' '正在重新核对端口并配置共享…'
                return $true
            }
            Start-Sleep -Milliseconds 400
        }
        if (Test-HostStop) { return $false }
        throw '等待确认超时，未暂停系统共享。'
    } finally { $script:IcsChallenge = $null }
}

# Verify both layers. A rule in the local store can be absent from effective
# policy. These checks never rewrite another application's configuration.
function Assert-RunningHotspotNetwork($Network) {
    $interfaces = @(Get-NetIPInterface -InterfaceIndex @($Network.HotspotIndex,$Network.UpstreamIndex) -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop)
    foreach ($index in @($Network.HotspotIndex,$Network.UpstreamIndex)) {
        $match = @($interfaces | Where-Object { $_.InterfaceIndex -eq $index })
        $alias = if ($index -eq $Network.HotspotIndex) { $Network.HotspotAlias } else { $Network.UpstreamAlias }
        if ($match.Count -ne 1 -or $match[0].InterfaceAlias -ne $alias -or
            $match[0].ConnectionState -ne 'Connected' -or $match[0].Forwarding -ne 'Enabled') {
            throw '无法确认热点和宽带的 IPv4 转发仍已开启，已停止共享。请检查其他共享软件或网络设置。'
        }
    }
    try {
        $rules = @(Get-HotspotRecoveryRules -Id $Network.Id -Services $Network.Services -Alias $Network.HotspotAlias -Program $Network.Program -NetLuid $Network.NetLuid)
        if (!$rules.Count -or $rules.Count -ne $Network.Services.Count) { throw 'missing rule' }
        $effective = @(Get-NetFirewallRule -PolicyStore ActiveStore -Name "DSH-$($Network.Id)-*" -ErrorAction Stop)
        foreach ($rule in $rules) {
            $active = @($effective | Where-Object { $_.Name -ceq $rule.Name })
            if ($active.Count -ne 1 -or $active[0].Enabled -ne 'True' -or $active[0].Direction -ne 'Inbound' -or
                $active[0].Action -ne 'Allow') { throw 'inactive rule' }
        }
    } catch {
        throw '本次热点的防火墙规则已变化或无法核对，已停止共享。请检查防火墙设置。'
    }
}

function Invoke-SharingSession($Link, $Options) {
    # A redial keeps the host mutex and Session but replaces the actual share.
    $script:Cycle++
    $network = $null
    $publisher = $null
    $interrupted = $false
    $gateway = '192.168.137.1'
    $problems = @()
    $startedDhcp = $false
    $startedDns = $false
    $startedProxy = $false
    $primary = $null
    $script:Step = 'Radio'
    $script:FailureCode = ''
    $since = Get-Date
    try {
        Assert-HotspotRadio
        $script:Step = 'DnsConfig'
        # Reject invalid options before a broadcast. Final values come from
        # a fresh PPP observation after authorization and network setup.
        $null = @(Get-HotspotResolvers $Link $Options.Dns)
        $script:Step = 'Dhcp'
        [DshDhcp]::CheckLeaseFile($script:AppHome)
        $script:Step = 'Adapter'
        $active = @(Get-ActiveWfd)
        if ($active.Count -gt 1) { throw '多块无线虚拟网卡正在使用，无法确认热点归属。请检查其他热点或投屏。' }
        if ($active.Count) { throw '已有 Wi-Fi Direct 网卡在运行。请先关闭旧版热点、系统移动热点或无线投屏。' }
        $script:Step = 'WiFiDirect'
        $onProgress = {
            if ($script:Phase -eq 'Starting' -and (Get-Date).ToUniversalTime() -ge $script:NextStarting) {
                Set-HostStatus 'Starting' $script:StartingMessage
            }
        }
        Set-HostStatus 'Starting' '正在启动 Wi-Fi 热点…'
        $since = Get-Date
        $publisher = New-HotspotPublisher $Options
        if (Test-HostStop) { return $false }
        $publisher.Start()
        $card = $null
        for ($i=0; $i -lt 30; $i++) {
            if (Test-HostStop) { return $false }
            & $onProgress
            Start-Sleep -Milliseconds 500
            if ($publisher.Status -in @('Aborted','Stopped')) { break }
            $found = @(Get-ActiveWfd)
            if ($found.Count -gt 1) { throw '多块无线虚拟网卡同时启用，无法确认热点归属。' }
            if ($found.Count -eq 1 -and $publisher.Status -eq 'Started') { $card = $found[0]; break }
        }
        if (!$card) { throw '热点网卡没有启动。请开启 Wi-Fi，检查驱动和无线网卡的 Wi-Fi Direct 支持。' }
        Start-Sleep -Milliseconds 1200
        if (Test-HostStop) { return $false }
        if ($publisher.Status -ne 'Started') { throw '无线热点已中止，请检查 Wi-Fi 开关。' }
        $script:Step = 'Route'
        $verify = Get-HotspotUplink $Link.Name
        if ($verify.Index -ne $Link.Index -or $verify.Address -ne $Link.Address -or
            ($Link.InterfaceGuid -and $verify.InterfaceGuid -and $verify.InterfaceGuid -ne $Link.InterfaceGuid)) {
            throw '启动过程中宽带已变化，请重试。'
        }
        # The card may have gone away during settling or route verification.
        # Never configure another adapter that inherited its interface index.
        $script:Step = 'Adapter'
        $currentCards = @(Get-ActiveWfd)
        if ($currentCards.Count -gt 1) { throw '多块无线虚拟网卡同时启用，无法确认热点归属。' }
        if (!$card.InterfaceGuid) { throw '无法核对无线网卡身份，请检查驱动后重试。' }
        if ($currentCards.Count -ne 1 -or $currentCards[0].InterfaceGuid -ne $card.InterfaceGuid -or
            $currentCards[0].ifIndex -ne $card.ifIndex -or $publisher.Status -ne 'Started') {
            throw '无线网卡已变化或已断开，未配置网络。请重新开启热点。'
        }
        if (Test-HostStop) { return $false }
        $script:Step = 'Network'
        Set-HostStatus 'Starting' '正在配置地址、共享网络和防火墙…'
        $network = New-HotspotNetworkState -HotspotIndex $card.ifIndex -UpstreamIndex $Link.Index
        $network.HotspotGuid = $card.InterfaceGuid
        $network.UpstreamAlias = $verify.Name
        # Both observations must agree before a forwarding write. A missing
        # ID still permits a link whose forwarding is already enabled.
        $network.UpstreamGuid = if ($verify.InterfaceGuid) { [string]$Link.InterfaceGuid } else { '' }
        $approval = @{ShouldStop={ Test-HostStop -Immediate }; OnProgress=$onProgress}
        if ($UiConsent) {
            $expectedUplink = $Link
            $approval.ConfirmIcsPause = { Wait-HotspotIcsApproval $expectedUplink }
        }
        Enable-HotspotNetwork -State $network -EnableDns:$Options.DnsRelay -EnableProxy:$Options.Proxy -AllowIcsPause:$Options.PauseIcs @approval | Out-Null
        if (Test-HostStop) { return $false }
        $script:Step = 'Route'
        try { $latest = Get-HotspotUplink $Link.Name }
        catch { return $true }
        if ($latest.Index -ne $Link.Index -or $latest.Address -ne $Link.Address -or
            ($network.UpstreamGuid -and $latest.InterfaceGuid -ne $network.UpstreamGuid)) { return $true }
        $script:Step = 'DnsConfig'
        [string[]]$servers = @(Get-HotspotResolvers $latest $Options.Dns)
        $mtu = Get-HotspotMtu $latest.Mtu
        $configuredDns = $servers -join ','
        $changedSamples = 0
        if (Test-HostStop) { return $false }
        if ($Options.DnsRelay) {
            $script:Step = 'DnsRelay'
            $startedDns = $true
            [DshDnsFwd]::Start($gateway, [string[]]$servers)
            $servers = @($gateway)
        }
        if (Test-HostStop) { return $false }
        if ($Options.Proxy) {
            $script:Step = 'Proxy'
            $startedProxy = $true
            [DshProxy]::Start($gateway, 8080)
        }
        if (Test-HostStop) { return $false }
        $script:Step = 'Dhcp'
        $startedDhcp = $true
        [DshDhcp]::Start($script:AppHome, [int]$card.ifIndex, $mtu, [string[]]$servers)
        $script:Step = 'Monitor'
        $nextStatus = [DateTime]::MinValue
        $nextCheck = [DateTime]::MinValue
        $nextNetworkCheck = [DateTime]::MinValue
        while (!(Test-HostStop)) {
            $now = (Get-Date).ToUniversalTime()
            if ($publisher.Status -ne 'Started') { throw '无线网卡已停止热点，请检查 Wi-Fi 开关和驱动。' }
            if (![DshDhcp]::IsRunning) {
                $script:Step = 'Dhcp'
                if ([DshDhcp]::LastError -like 'lease-*') { throw '无法保存地址记录，已停止共享。请检查磁盘空间和文件权限后重试。' }
                throw '热点地址分配服务已退出。请检查无线网卡和端口占用后重试。'
            }
            if ($startedDns -and ![DshDnsFwd]::IsRunning) {
                $script:Step = 'DnsRelay'
                throw '本机 DNS 转发已退出。请关闭该选项后重新开启热点。'
            }
            if ($startedProxy -and ![DshProxy]::IsRunning) {
                $script:Step = 'Proxy'
                throw 'HTTP 代理已退出。请关闭该选项并取消手机上的手动代理后重试。'
            }
            if ($now -ge $nextCheck) {
                try { $current = Get-HotspotUplink $Link.Name }
                catch { $interrupted = $true; break }
                if ($current.Index -ne $Link.Index -or $current.Address -ne $Link.Address -or
                    ($Link.InterfaceGuid -and $current.InterfaceGuid -and $current.InterfaceGuid -ne $Link.InterfaceGuid)) {
                    $interrupted=$true; break
                }
                # A transient resolver read or a brief interface update should
                # not interrupt clients. Compare effective values, so a manual
                # DNS setting stays authoritative even when PPP DNS changes.
                try { $currentDns = @(Get-HotspotResolvers $current $Options.Dns) -join ',' }
                catch { $currentDns = '' }
                if ($currentDns -cne $configuredDns -or (Get-HotspotMtu $current.Mtu) -ne $mtu) {
                    $changedSamples++
                    if ($changedSamples -ge 2) {
                        $script:Step = 'DnsConfig'
                        throw '宽带 DNS 或 MTU 已变化或无法确认，已停止共享。请重新开启热点，让设备获取最新的网络设置。'
                    }
                } else { $changedSamples = 0 }
                $nextCheck = $now.AddSeconds(4)
            }
            if ($now -ge $nextNetworkCheck) {
                try { $sameAdapter = Test-HotspotAdapter $network -RequireUp } catch { $sameAdapter = $false }
                if (!$sameAdapter) { throw '无法确认原无线网卡仍在运行，已停止共享。请检查网卡后重试。' }
                $address = @(Get-NetIPAddress -InterfaceIndex $card.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                    Where-Object { $_.IPAddress -eq $gateway -and $_.PrefixLength -eq 24 -and $_.AddressState -eq 'Preferred' })
                $nat = Get-NetNat -Name $network.NatName -ErrorAction SilentlyContinue
                if (!$address.Count -or !$nat.Active -or $nat.InternalIPInterfaceAddressPrefix -ne '192.168.137.0/24' -or
                    ($network.NatInstance -and [string]$nat.InstanceID -cne $network.NatInstance)) {
                    throw '热点网关地址或 NAT 已变化，已停止共享。请检查是否有其他共享软件运行。'
                }
                Assert-RunningHotspotNetwork $network
                $nextNetworkCheck = $now.AddSeconds(15)
            }
            if (Test-HostStop) { return $false }
            if ($now -ge $nextStatus) {
                $detail = '宽带已连接，手机和平板现在可以加入。'
                if ($Options.Proxy) { $detail = '宽带已连接，已启用可选的 HTTP 代理。' }
                Set-HostStatus 'Running' $detail
                $nextStatus = $now.AddSeconds(10)
            }
            Start-Sleep -Milliseconds 600
        }
    } catch {
        # Capture the initiating failure before any cleanup can throw.
        $baseError = $_.Exception.GetBaseException()
        $primary = $baseError.Message
        if ($script:Step -eq 'Network' -and $baseError -is [OperationCanceledException] -and (Test-HostStop)) {
            $primary = $null
        } elseif ($script:Step -eq 'Dhcp') {
            switch ($primary) {
                'lease-invalid' { $primary = '热点地址记录损坏，已保留原文件。请联系电脑管理员核对，避免重复分配地址。' }
                'lease-unavailable' { $primary = '暂时无法读取地址记录。请检查文件占用和权限，稍后重试。' }
                'lease-empty-recent' { $primary = '地址记录为空，无法确认旧地址是否仍在使用。请在文件最后更新一小时后重试，勿清空记录。' }
            }
            if ($baseError -is [Net.Sockets.SocketException]) {
                $script:FailureCode = '0x{0:X8}' -f $baseError.ErrorCode
                $primary = "热点地址分配服务启动失败（$script:FailureCode）。请检查网卡和端口占用后重试。"
            }
        } elseif ($script:Step -eq 'Network' -and $network -and $network.FailedOperation -in @('WinNAT','SharedAccess')) {
            $script:Step = $network.FailedOperation
            $script:FailureCode = $network.FailureCode
        } elseif ($script:Step -eq 'WiFiDirect') {
            $code = Get-HotspotWlanFailureCode $since $Options.Ssid
            if (!$code -and $baseError -is [Runtime.InteropServices.COMException]) {
                $code = '0x{0:X8}' -f $baseError.HResult
            }
            $script:FailureCode = $code
            $primary = Get-HotspotWirelessFailure $code $primary
        } elseif ($script:Step -eq 'Network' -and $script:Phase -eq 'IcsConsent' -and (Test-HostStop)) {
            $primary = $null
        }
    } finally {
        try { Set-HostStatus 'Stopping' '正在停止热点并恢复网络…' } catch {}
        if ($startedDhcp) { try { [DshDhcp]::Stop() } catch { $problems += 'DHCP' } }
        if ($startedProxy) { try { [DshProxy]::Stop() } catch { $problems += 'HTTP' } }
        if ($startedDns) { try { [DshDnsFwd]::Stop() } catch { $problems += 'DNS' } }
        if ($network) {
            try {
                Restore-HotspotNetwork -State $network | Out-Null
                if (!$network.Restored) { $problems += $network.RestoreErrors }
            } catch { $problems += $_.Exception.Message }
        }
        try { Stop-HotspotPublisher $publisher } catch { $problems += $_.Exception.GetBaseException().Message }
        if ($problems.Count) {
            $cleanup = '需要检查的恢复项：' + ($problems -join ' / ')
            if ($primary) { throw "$primary  $cleanup" }
            throw $cleanup
        }
    }
    if ($primary) { throw $primary }
    return $interrupted
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
if (!(New-Object Security.Principal.WindowsPrincipal($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw '请双击 XMUT-hotspot.exe，点击“开启热点”并允许管理员权限。'
}
if ($OwnerSid -and $OwnerSid -ne $script:AppSid) {
    # The launching account cannot read a different user's status file.
    if ($UiConsent -or $RecoverOnly) { exit 5 }
    throw '请用当前 Windows 账户授权，不能切换为其他账户。'
}
$createdUtc = [Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime()
Assert-HotspotStartupWindow $RequestId $createdUtc
$mutex = [Threading.Mutex]::new($false, $script:AppMutex)
$held = $false
$machineLock = $null
try {
    try { $held = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true }
    if (!$held) { return }
    $script:Session = [Guid]::NewGuid().ToString('N')
    $script:Cycle = 0
    $script:Step = 'Preflight'
    $script:FailureCode = ''
    $script:Deadline = [DateTime]::MaxValue
    if ($HoldSeconds) { $script:Deadline = [DateTime]::UtcNow.AddSeconds($HoldSeconds) }
    Assert-HotspotStartupWindow $RequestId $createdUtc
    if (!$RecoverOnly) {
        Set-HostStatus 'Starting' '正在检查热点配置…'
        Assert-HotspotStartupWindow $RequestId $createdUtc
        if (!(Test-Path -LiteralPath (Join-Path $script:AppHome 'config.json'))) { throw '请先打开 XMUT-hotspot.exe 设置热点。' }
        $settings = Get-HotspotSettings -RequireSaved
        $script:activeConfigId = $settings.ConfigId
    }
    $script:Step = 'Recovery'
    if ($RecoverOnly) {
        Set-HostStatus 'Starting' '正在检查上次热点的共享记录，不会开启热点。'
        Assert-HotspotStartupWindow $RequestId $createdUtc
    }
    $machineLock = Enter-HotspotMachineLock
    Set-HostStatus 'Starting' '正在核对上次热点记录和 WinNAT 配置…'
    # Use the same ownership checks and locks. Never enter the radio or PPPoE path.
    if ($RecoverOnly) {
        $outcome = Invoke-HotspotRecovery -PassThru
        $message = switch -Exact ($outcome) {
            'NoRecord' { '没有找到上次热点的恢复记录。未更改网络，也未开启热点。' }
            'Completed' { '已核对并清理上次热点的共享记录。热点保持关闭。' }
            default { throw '未能确认恢复结果。请检查网络状态。' }
        }
        $script:Step = 'Idle'
        Set-HostStatus 'Stopped' $message
        return
    }
    if (Test-HostStop) {
        $script:Step = 'Idle'
        Set-HostStatus 'Stopped' '已取消启动热点。'
        return
    }
    try {
        Invoke-HotspotRecovery -ShouldStop { Test-HostStop -Immediate }
    } catch [OperationCanceledException] {
        if (!(Test-HostStop)) { throw }
        $script:Step = 'Idle'
        Set-HostStatus 'Stopped' '已取消启动热点。上次未清理完的记录会保留到下次核对。'
        return
    }
    if (Test-HostStop) {
        $script:Step = 'Idle'
        Set-HostStatus 'Stopped' '已取消启动热点。'
        return
    }
    $script:Step = 'Radio'
    Assert-HotspotRadio
    $script:Step = 'Route'
    $link = Get-HotspotUplink $settings.Uplink
    $script:Step = 'Components'
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    $null = [Windows.Devices.WiFiDirect.WiFiDirectAdvertisementPublisher, Windows.Devices.WiFiDirect, ContentType = WindowsRuntime]
    $null = [Windows.Security.Credentials.PasswordCredential, Windows.Security.Credentials, ContentType = WindowsRuntime]
    Add-Type -Path (Join-Path $PSScriptRoot 'DhcpSrv.cs')
    if ($settings.DnsRelay -or $settings.Proxy) { Add-Type -Path (Join-Path $PSScriptRoot 'NetAux.cs') }
    while (!(Test-HostStop)) {
        $lost = Invoke-SharingSession $link $settings
        if (!$lost -or (Test-HostStop)) { break }
        if (!$settings.Reconnect) { throw '拨号连接或首选路由已变化，已停止共享。' }
        $expected = $link.Name
        $link = $null
        $until = [DateTime]::UtcNow.AddMinutes(2)
        $script:Step = 'Reconnect'
        $nextWaiting = [DateTime]::MinValue
        while (!(Test-HostStop) -and [DateTime]::UtcNow -lt $until) {
            if ([DateTime]::UtcNow -ge $nextWaiting) {
                Set-HostStatus 'Waiting' '宽带中断，已停止共享。请重新拨号，两分钟内恢复后会自动重开。'
                $nextWaiting = [DateTime]::UtcNow.AddSeconds(10)
            }
            Start-Sleep -Seconds 2
            try { $link = Get-HotspotUplink $expected } catch { continue }
            if ($link) { break }
        }
        if (Test-HostStop) { break }
        if (!$link) { throw '等待宽带恢复超时，请重新拨号后再开启热点。' }
    }
    $script:Step = 'Idle'
    Set-HostStatus 'Stopped' '热点已关闭。'
} catch {
    if ($held) { Set-HostStatus 'Error' $_.Exception.Message }
    throw
} finally {
    if ($machineLock) {
        try { $machineLock.ReleaseMutex() } finally { $machineLock.Dispose() }
    }
    if ($held) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
