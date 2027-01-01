#requires -Version 5.1
param([switch]$CheckLayout, [string]$PreviewPath, [switch]$CheckNetwork, [string]$LauncherReady)
$ErrorActionPreference = 'Stop'
$panelGate = $null
try {
    . (Join-Path $PSScriptRoot 'PanelInstance.ps1')
    if (!$CheckLayout -and !$CheckNetwork) {
        $panelGate = Enter-HotspotPanel
        if (!$panelGate) { return }
    }
    Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase
    . (Join-Path $PSScriptRoot 'Common.ps1')
    . (Join-Path $PSScriptRoot 'Wireless.ps1')
    . (Join-Path $PSScriptRoot 'Diagnostics.ps1')
    $xaml = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Hotspot.xaml'))
    $window = [Windows.Markup.XamlReader]::Parse($xaml)
    $window.MaxHeight = [Math]::Max(380, [Windows.SystemParameters]::WorkArea.Height - 36)
    $ui = @{}
    foreach ($name in 'Badge','Status','Hint','Ssid','Secret','Plain','Generate','Reveal','Advanced','Shortcut','Uplink','Dns','Reconnect','PauseIcs','DnsRelay','Proxy','Toggle','JoinQr','Help','Check','AllowOnce','WifiSettings','Recover','UsageNote',
        'Diagnosis','Summary','Finding','Detail','CheckTime','History','Action','Retry','Dismiss','PreviewReport','CopyReport','ReportBox','ReportText') {
        $ui[$name] = $window.FindName($name)
        if (!$ui[$name]) { throw "缺少界面组件 $name" }
    }
    $initialHint = $ui.Hint.Text
    $usageNote = $ui.UsageNote.Text
    $script:busy = $false
    $script:pending = $null
    $script:pendingConsent = $null
    $script:sessionSeen = ''
    $script:boundConfig = ''
    $script:editorCleared = $false
    $script:stopPending = ''
    $script:lastStateKey = ''
    $script:oldActive = $false
    $script:panelPhase = 'Stopped'
    $script:cycleSeen = 0
    $script:requestId = 0L
    $script:revision = 0L
    $script:result = $null
    $script:probe = $null
    $script:openedAt = [DateTime]::UtcNow
    $window.Add_SizeChanged({
        $area = [Windows.SystemParameters]::WorkArea
        if ($window.IsVisible -and $window.Top -ge $area.Top -and $window.Top -lt $area.Bottom -and
            $window.Top + $window.ActualHeight -gt $area.Bottom) {
            $window.Top = [Math]::Max($area.Top, $area.Bottom - $window.ActualHeight - 8)
        }
    })

    function Set-Editor($settings) {
        $ui.Ssid.Text = $settings.Ssid
        $ui.Secret.Password = $settings.Password
        $ui.Reveal.IsChecked = $false
        $ui.Plain.Text = ''
        $ui.Uplink.Text = $settings.Uplink
        $ui.Dns.Text = $settings.Dns
        foreach ($key in 'Reconnect','PauseIcs','DnsRelay','Proxy') { $ui[$key].IsChecked = $settings.$key }
    }
    function Get-Editor {
        return [pscustomobject]@{
            Ssid=$ui.Ssid.Text.Trim(); Password=$ui.Secret.Password
            Uplink=$ui.Uplink.Text.Trim(); Dns=$ui.Dns.Text.Trim()
            DnsRelay=[bool]$ui.DnsRelay.IsChecked; Proxy=[bool]$ui.Proxy.IsChecked
            PauseIcs=[bool]$ui.PauseIcs.IsChecked; Reconnect=[bool]$ui.Reconnect.IsChecked
        }
    }
    function Show-Phase([string]$Phase, [string]$Description) {
        $script:panelPhase = $Phase
        $canJoin = $Phase -eq 'Running' -and $script:boundConfig
        $ui.JoinQr.Visibility = if ($canJoin) { 'Visible' } else { 'Collapsed' }
        if (!$canJoin -and $script:joinDialog) { $script:joinDialog.Close() }
        $ui.AllowOnce.Visibility = if ($Phase -eq 'IcsConsent') { 'Visible' } else { 'Collapsed' }
        $ui.WifiSettings.Visibility = if ($Phase -in @('Error','Stopped') -and $Description -match 'Wi-Fi 开关|硬件开关|无线网卡|0x80342002|飞行模式') { 'Visible' } else { 'Collapsed' }
        $script:busy = $Phase -in @('Starting','Running','Waiting','Stopping','Legacy','Opening','IcsConsent','Recovering','Unconfirmed','NoState')
        $ui.Reveal.IsEnabled = !$script:busy -or ($canJoin -and !$script:stopPending)
        if (!$ui.Reveal.IsEnabled) { $ui.Reveal.IsChecked = $false }
        $ui.Toggle.IsEnabled = $Phase -notin @('Stopping','Opening','Recovering','NoState')
        $ui.Recover.IsEnabled = !$script:busy
        $ui.Recover.Visibility = if ($script:busy) { 'Collapsed' } else { 'Visible' }
        $ui.UsageNote.Text = if ($Phase -in 'Running','Waiting') { '关窗不会停止共享。要停止，请点“关闭热点”。' }
            elseif ($Phase -eq 'Recovering') { '本次只核对共享残留，不开启热点。' } else { $usageNote }
        foreach ($key in 'Ssid','Secret','Generate','Advanced') { $ui[$key].IsEnabled = !$script:busy }
        $ui.Plain.IsReadOnly = $script:busy
        $ui.Toggle.Content = if ($script:busy) { '关闭热点' } else { '开启热点' }
        $ui.Toggle.Background = if ($script:busy) { '#26445E' } else { '#076D60' }
        $ui.Badge.Background = '#E2E9EF'
        $ui.Hint.Foreground = '#40576B'
        $ui.Status.Text = switch ($Phase) {
            'Opening' { $ui.Toggle.Content = '正在启动…'; '授权中' }
            'Recovering' { $ui.Toggle.Content = '正在核对共享配置…'; $ui.Badge.Background = '#FFE8B8'; '恢复中' }
            'Starting' { $ui.Toggle.Content = '取消启动'; '启动中' }
            'IcsConsent' { $ui.Toggle.Content = '取消启动'; $ui.Badge.Background = '#FFE8B8'; '等待确认' }
            'NoState' { $ui.Toggle.Content = '等待后台状态…'; $ui.Badge.Background = '#FFE8B8'; '后台待确认' }
            'Unconfirmed' { $ui.Toggle.Content = '请求停止'; $ui.Badge.Background = '#FFE8B8'; '后台待确认' }
            'Running' { $ui.Badge.Background = '#C2F3E1'; '已开启' }
            'Waiting' { $ui.Badge.Background = '#FFE8B8'; '等待拨号' }
            'Stopping' { $ui.Toggle.Content = '正在停止…'; '停止中' }
            'Legacy' { $ui.Toggle.Content = '停止旧版热点'; '旧版运行中' }
            'Error' { $ui.Badge.Background = '#FFE1DC'; $ui.Hint.Foreground = '#9B342B'; '需要检查' }
            default { '未开启' }
        }
        if (!$Description) { $Description = $initialHint }
        $ui.Hint.Text = $Description
    }
    function Read-PanelState {
        # Unlike the main panel, do not synthesize Error from a dead host:
        # an orphaned Running snapshot is not evidence that we can start.
        $path = Join-Path $script:AppHome 'state.json'
        try {
            $raw = [IO.File]::ReadAllText($path)
            if (!$raw.TrimStart().StartsWith('{')) { throw 'Invalid state' }
            return $raw | ConvertFrom-Json -ErrorAction Stop
        } catch {
            $failure = $_.Exception.GetBaseException()
            if ($failure -is [IO.FileNotFoundException] -or $failure -is [IO.DirectoryNotFoundException]) { return $null }
            throw
        }
    }
    function Get-PanelContext {
        $localState = @{
            Phase=$script:panelPhase; Busy=$script:busy; Session=$script:sessionSeen; Cycle=$script:cycleSeen
            Pending=[bool]$script:pending; Recovering=[bool]$script:pending.RecoverOnly; StopPending=[bool]$script:stopPending; Legacy=$script:oldActive
            Revision=$script:revision; Headless=[bool]$CheckNetwork
        }
        try {
            if (!$localState.Legacy) { $localState.Legacy = Test-PreviousHost }
            # Compare configuration metadata only. A different panel or CLI
            # can save settings even when no editor event was raised here.
            $configPath = Join-Path $script:AppHome 'config.json'
            $localState.ConfigStamp = [IO.File]::GetLastWriteTimeUtc($configPath).Ticks
            $snapshot = Read-PanelState
            $localState.CredentialsUnavailable = !$CheckNetwork -and (!$script:boundConfig -or
                $snapshot.ConfigId -isnot [string] -or $snapshot.ConfigId -cne $script:boundConfig)
            Get-DiagnosticContext $snapshot (Get-HotspotHostPresence) $localState
        } catch { Get-DiagnosticContext $null 'Unknown' $localState }
    }

    function Show-Diagnosis($Result, [switch]$Reveal) {
        $script:result = $Result
        $code = $Result.ReasonCode
        $view = $script:diagnoses[$code]
        $ui.Diagnosis.Visibility = 'Visible'
        $ui.Summary.Text = $view[0]
        $ui.Detail.Text = $view[1]
        if ($code -eq 'Running') {
            $proxyHelp = if ($CheckNetwork) { '仅在已启用 HTTP 代理时按连接指南配置，否则请关闭手动代理。' }
                elseif ($ui.Proxy.IsChecked) { '已启用代理，配置方法见连接指南。' } else { '请关闭手动代理。' }
            $ui.Detail.Text += " 若已扫码仍不能上网，请先在电脑打开网页确认宽带正常。手机选择自动 IP 和 DNS，$proxyHelp 必要时忽略该网络后重新加入。"
        } elseif ($Result.Context.Mode -eq 'Idle' -and $code -notin 'Ready','Stale','Checking','Timeout','Unknown') {
            if ($Result.Wifi -eq 'On') { $ui.Detail.Text = 'Wi-Fi 已打开。' + $ui.Detail.Text }
            $ui.Detail.Text += ' 热点发射能力待开启验证。'
        }
        $ui.Finding.Background = if ($code -in 'Running','Ready') { '#E1F5EF' } elseif ($Result.ActionId -ne 'None') { '#FFF2D9' } else { '#EFF4F8' }
        $ui.CheckTime.Text = '本次检查  ' + $Result.CapturedAt.ToLocalTime().ToString('HH:mm:ss')
        $ui.History.Visibility = 'Collapsed'
        if ($Result.Context.Step) {
            $stage = $script:historySteps[$Result.Context.Step]
            if (!$stage) { $stage = '阶段未知' }
            $ui.History.Text = "历史记录 · 上次失败于$stage $($Result.Context.Code)"
            $ui.History.Visibility = 'Visible'
        }
        $ui.ReportBox.Visibility = 'Collapsed'
        $ui.ReportText.Text = ''
        $ui.Action.Visibility = if ($Result.ActionId -eq 'None') { 'Collapsed' } else { 'Visible' }
        $ui.Action.Content = $script:actionLabels[$Result.ActionId]
        $ui.Action.Tag = $Result.Id
        $ui.Check.IsEnabled = $code -ne 'Checking'
        $ui.Retry.IsEnabled = $ui.Check.IsEnabled
        $ui.PreviewReport.IsEnabled = $ui.Check.IsEnabled
        if ($Reveal) { $ui.Diagnosis.BringIntoView() }
    }

    function Reset-Diagnosis {
        $script:requestId++
        Stop-DiagnosticWorker $script:probe
        if ($script:probe.Closed) { $script:probe = $null }
        $script:result = $null
        $ui.Check.IsEnabled = $true
    }
    function Invalidate-Editor {
        $script:revision++
        if (!$script:result) { return }
        $before = $script:result.Context
        Reset-Diagnosis
        Show-Diagnosis (New-DiagnosticResult $before $script:requestId $null 'Stale')
    }
    function Start-PanelCheck {
        $script:settingsReturn = $false
        $script:recheckOnTick = $false
        $ctx = Get-PanelContext
        if ($script:probe -and !$script:probe.Cancelled -and (Test-SameDiagnosticContext $script:probe.Request.Context $ctx)) { return }
        Reset-Diagnosis
        $id = $script:requestId
        if ($ctx.Mode -ne 'Idle') {
            Show-Diagnosis (New-DiagnosticResult $ctx $id) -Reveal
            return
        }
        # The worker only receives network options. Validate locally using
        # exactly the same normalized editor values as the start button.
        try { Assert-HotspotSettings (Get-Editor) }
        catch {
            Show-Diagnosis (New-DiagnosticResult $ctx $id $null 'InvalidSettings') -Reveal
            return
        }
        if (!$script:probe) {
            try {
                $request = New-DiagnosticResult $ctx $id $null 'Checking'
                $script:probe = Start-DiagnosticWorker $request $ui.Uplink.Text.Trim() $ui.Dns.Text.Trim() $ui.DnsRelay.IsChecked $ui.Proxy.IsChecked
                if (!$script:probe.Failed) {
                    Show-Diagnosis $request -Reveal
                    return
                }
            } catch { }
        }
        Show-Diagnosis (New-DiagnosticResult $ctx $id $null 'Unknown') -Reveal
    }

    function Complete-PanelCheck {
        $job = $script:probe
        if ($job) {
            $answer = Receive-DiagnosticWorker $job
            if ($job.Closed) { $script:probe = $null }
        }
        if (!$script:result) { return }
        $ctx = Get-PanelContext
        $previous = $script:result
        if (!(Test-SameDiagnosticContext $previous.Context $ctx)) {
            Reset-Diagnosis
            if ($ctx.Mode -eq 'Idle' -and $previous.Context.Mode -in 'Progress','Active') {
                Start-PanelCheck
            } else {
                $override = if ($ctx.Mode -eq 'Idle') { 'Stale' } else { '' }
                Show-Diagnosis (New-DiagnosticResult $ctx $script:requestId $null $override)
            }
            return
        }
        if ($answer -and $job.Request.Id -eq $script:requestId -and $previous.ReasonCode -eq 'Checking') {
            Show-Diagnosis (New-DiagnosticResult $ctx $job.Request.Id $answer) -Reveal
        } elseif ($previous.ReasonCode -notin 'Checking','Stale' -and
            ([DateTime]::UtcNow - $previous.CapturedAt).TotalSeconds -ge 30) {
            if ($ctx.Mode -eq 'Idle') {
                Show-Diagnosis (New-DiagnosticResult $ctx $script:requestId $null 'Stale')
            } else {
                $script:requestId++
                Show-Diagnosis (New-DiagnosticResult $ctx $script:requestId)
            }
        }
    }

    function Open-PanelSettings([string]$Intent) {
        $uri = switch ($Intent) {
            'Wifi' { 'ms-settings:network-wifi' }
            'Dial' { 'ms-settings:network-dialup' }
            default { return }
        }
        $script:settingsReturn = $true
        try { Start-Process -FilePath $uri -ErrorAction Stop }
        catch {
            $script:settingsReturn = $false
            Start-PanelCheck
            $ui.Hint.Text = '未能打开设置，请手动打开 Windows 设置中的“网络和 Internet”。'
        }
    }
    function Request-SettingsRecheck {
        if ($script:settingsReturn) {
            $script:settingsReturn = $false
            $script:recheckOnTick = $true
        }
    }
    function Invoke-ScheduledCheck {
        if ($script:recheckOnTick) { Start-PanelCheck }
    }
    $window.Add_Activated({ Request-SettingsRecheck })
    $ui.Check.Add_Click({ Start-PanelCheck })
    $ui.Retry.Add_Click({ Start-PanelCheck })
    $ui.Dismiss.Add_Click({
        $script:settingsReturn = $false
        $script:recheckOnTick = $false
        Reset-Diagnosis
        $ui.Diagnosis.Visibility = 'Collapsed'
        [void]$ui.Check.Focus()
    })
    $ui.PreviewReport.Add_Click({
        if (!$script:result) { return }
        $ui.ReportText.Text = Get-DiagnosticReport $script:result
        $ui.CopyReport.Content = '复制故障报告'
        $ui.ReportBox.Visibility = 'Visible'
        $ui.ReportBox.BringIntoView()
        [void]$ui.CopyReport.Focus()
    })
    function Set-PanelClipboard([string]$Text) { [Windows.Clipboard]::SetText($Text) }
    $ui.CopyReport.Add_Click({
        if ($ui.ReportBox.Visibility -ne 'Visible' -or !$ui.ReportText.Text) { return }
        try {
            Set-PanelClipboard $ui.ReportText.Text
            $ui.CopyReport.Content = '已复制故障报告'
        } catch { $ui.CopyReport.Content = '剪贴板忙，请重试' }
    })
    $ui.WifiSettings.Add_Click({ Open-PanelSettings Wifi })
    function Get-PanelLauncher([string]$BinDir) {
        $root = [IO.Directory]::GetParent($BinDir)
        $file = Get-Item -LiteralPath (Join-Path $root.FullName 'XMUT-hotspot.exe') -Force -ErrorAction SilentlyContinue
        # Only the student ZIP places the launcher outside PPPoE-Hotspot.
        if (!$file -and $root.Name -eq 'PPPoE-Hotspot' -and $root.Parent) {
            $file = Get-Item -LiteralPath (Join-Path $root.Parent.FullName 'XMUT-hotspot.exe') -Force -ErrorAction SilentlyContinue
        }
        if ($file -is [IO.FileInfo] -and !($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $file.FullName }
    }
    function Get-PanelDesktop { return [Environment]::GetFolderPath('Desktop') }
    function New-PanelShortcut {
        $exePath = Get-PanelLauncher $script:BinDir
        if (!$exePath) { return '找不到有效的 XMUT-hotspot.exe。请完整解压下载包，保留原目录结构。' }
        $desktop = Get-PanelDesktop
        if (![IO.Directory]::Exists($desktop)) { return '无法访问当前用户的桌面。' }
        $path = Join-Path $desktop '宽带热点.lnk'
        if (Test-Path -LiteralPath $path) { return '桌面已有“宽带热点.lnk”，未覆盖。' }
        # Save separately so even a file created during Save cannot be overwritten.
        $temp = Join-Path $desktop ([Guid]::NewGuid().ToString('N') + '.lnk')
        $shell = $shortcut = $null
        try {
            $shell = New-Object -ComObject WScript.Shell
            $shortcut = $shell.CreateShortcut($temp)
            $shortcut.TargetPath = $exePath
            $shortcut.WorkingDirectory = [IO.Path]::GetDirectoryName($exePath)
            $shortcut.IconLocation = "$exePath,0"
            $shortcut.Save()
            [IO.File]::Move($temp, $path)
            return '已在桌面创建“宽带热点”快捷方式。'
        } finally {
            if ($shortcut) { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shortcut) }
            if ($shell) { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell) }
            if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
        }
    }
    $ui.Shortcut.Add_Click({
        try { $ui.Hint.Text = New-PanelShortcut }
        catch { $ui.Hint.Text = '无法创建桌面快捷方式，请检查桌面写入权限。' }
    })
    foreach ($name in 'Ssid','Uplink','Dns') { $ui[$name].Add_TextChanged({ Invalidate-Editor }) }
    $ui.Secret.Add_PasswordChanged({ Invalidate-Editor })
    foreach ($name in 'Reconnect','PauseIcs','DnsRelay','Proxy') {
        $ui[$name].Add_Checked({ Invalidate-Editor })
        $ui[$name].Add_Unchecked({ Invalidate-Editor })
    }
    $ui.AllowOnce.Add_Click({
        if (!$script:pendingConsent) { return }
        try {
            Send-HotspotIcsApproval $script:pendingConsent.Session $script:pendingConsent.Challenge
            $script:pendingConsent = $null
            Show-Phase Starting '已确认本次请求，正在重新检查共享端口…'
        } catch {
            $script:lastStateKey = ''
            $ui.Hint.Text = $_.Exception.Message
        }
    })
    function Test-PreviousHost {
        # Upgrade in place: only the older script in this directory reads this flag.
        $log = Join-Path $script:BinDir 'activate.log'
        if (!(Test-Path -LiteralPath (Join-Path $script:BinDir 'READY.txt') -PathType Leaf)) { return $false }
        if (!(Test-Path -LiteralPath $log -PathType Leaf)) { return $false }
        if (([DateTime]::UtcNow - (Get-Item -LiteralPath $log).LastWriteTimeUtc).TotalSeconds -gt 45) { return $false }
        return [bool]((Get-Content -LiteralPath $log -Tail 1 -Encoding UTF8) -match ' stats: leases=')
    }
    function Clear-PanelPending {
        $request = $script:pending
        $script:pending = $null
        # Release our handle only. Closing the panel must not stop a host.
        if ($request.Process) { $request.Process.Dispose() }
    }
    function Start-PanelRequest($State, [switch]$RecoverOnly) {
        $request = @{Old=$State.Session; Id=[guid]::NewGuid().ToString('N'); RecoverOnly=[bool]$RecoverOnly; Until=[DateTime]::MaxValue}
        $script:pending = $request
        if ($RecoverOnly) {
            Show-Phase Recovering '请用当前 Windows 账户授权。只检查上次热点的共享配置，不开启热点。'
            $child = Start-HotspotHost -RecoverOnly -PassThru -RequestId $request.Id
        } else {
            Show-Phase Opening '请用打开面板的 Windows 账户允许管理员权限，不能换用其他账户。'
            $child = Start-HotspotHost -UiConsent -PassThru -RequestId $request.Id
        }
        # UAC can pump window messages. Do not attach to a different request.
        if ([object]::ReferenceEquals($script:pending,$request)) {
            $request.Process = $child
            $request.Until = [DateTime]::UtcNow.AddSeconds(25)
        } elseif ($child) { $child.Dispose() }
    }
    function Get-PanelSession {
        $damaged = $false
        try {
            $current = Get-HotspotSession
            if ($null -ne $current) {
                if ($current.Session -is [string] -and $current.Session -cmatch '\A[a-f0-9]{32}\z' -and
                    $current.Phase -is [string] -and $current.Phase -cin 'Running','Starting','Waiting','Stopping','IcsConsent','Error','Stopped') {
                    return $current
                }
                $damaged = $true
            }
        } catch { $damaged = $true }
        # Missing or damaged JSON proves nothing about the host. Keep
        # polling a pending request even if the previous file is unreadable.
        if ((Get-HotspotHostPresence) -ne 'Absent') {
            return @{Session='unreadable'; Phase='NoState'; Message='暂时无法读取后台状态。面板会自动复查，请勿重复启动。'}
        }
        if ($damaged) {
            return @{Session='unreadable'; Phase='Error'; Message='无法读取上次运行状态。请先点“一键恢复”核对共享记录。'}
        }
        return $null
    }
    function Test-PanelReply($State, $Request) {
        return $State -and $State.Session -is [string] -and $State.Session -cmatch '\A[a-f0-9]{32}\z' -and
            $State.Session -cne $Request.Old -and $State.RequestId -is [string] -and
            $State.RequestId -ceq $Request.Id -and $State.RecoverOnly -is [bool] -and
            $State.RecoverOnly -eq $Request.RecoverOnly
    }
    function Test-PanelJoin {
        if (!$script:boundConfig -or $script:panelPhase -ne 'Running' -or $script:stopPending) { return $false }
        try {
            $state = Get-HotspotSession
            return $state.Phase -ceq 'Running' -and $state.Session -ceq $script:sessionSeen -and
                $state.Cycle -eq $script:cycleSeen -and $state.ConfigId -is [string] -and
                $state.ConfigId -ceq $script:boundConfig -and (Test-HotspotHeartbeat $state.Time) -and
                (Get-HotspotHostPresence) -ceq 'Present'
        } catch { return $false }
    }
    function Update-Panel {
        $state = Get-PanelSession
        $active = $state -and $state.Phase -notin @('Stopped','Error')
        if ($script:pending) {
            if (Test-PanelReply $state $script:pending) {
                Clear-PanelPending
            } else {
                $ended = $false
                $wrongUser = $false
                try {
                    $ended = $script:pending.Process -and $script:pending.Process.HasExited
                    if ($ended) { $wrongUser = $script:pending.Process.ExitCode -eq 5 }
                } catch { } # Some elevated handles only allow waiting for the status file.
                if (!$ended -and [DateTime]::UtcNow -le $script:pending.Until) { return }
                # The process may have published its final status since our first read.
                $state = Get-PanelSession
                $recovery = $script:pending.RecoverOnly
                $matched = Test-PanelReply $state $script:pending
                Clear-PanelPending
                if (!$matched) {
                    # Keep the previous snapshot cached. It must not erase
                    # this failure on the next timer tick.
                    if ($wrongUser) { Show-Phase Error '授权账户与面板账户不同。请先登录可授权的 Windows 账户，重新打开面板并用同一账户授权。' }
                    elseif ($recovery) { Show-Phase Error '没有收到恢复结果。请稍后核对面板状态，确认使用同一 Windows 账户授权。' }
                    else { Show-Phase Error '没有收到启动信号。请用打开面板的 Windows 账户授权，并检查文件是否完整。' }
                    return
                }
                $active = $state.Phase -notin 'Stopped','Error'
            }
        }
        if ($state.Phase -eq 'NoState') {
            $script:lastStateKey = ''
            $script:pendingConsent = $null
            Show-Phase NoState $state.Message
            return
        }
        if (!$active -or $script:stopPending -ne $state.Session) { $script:stopPending = '' }
        $script:oldActive = !$active -and (Test-PreviousHost)
        if ($script:oldActive) {
            if ($script:lastStateKey -ne 'Legacy') {
                $script:lastStateKey = 'Legacy'
                Show-Phase Legacy '本目录的旧版热点正在运行。下方是新版设置，切换前请先停止旧版。'
            }
            return
        }
        $isRecovery = $active -and $state.RecoverOnly -is [bool] -and $state.RecoverOnly
        $uncertain = $active -and !$isRecovery -and $state.Phase -in 'Running','Waiting','IcsConsent','Starting' -and
            (!(Test-HotspotHeartbeat $state.Time) -or (Get-HotspotHostPresence) -ne 'Present')
        $key = "$($state.Session)|$($state.Cycle)|$($state.Phase)|$($state.Message)|$($state.Challenge)|$($state.ConfigId)|$isRecovery|$uncertain"
        $validId = $state.ConfigId -is [string] -and $state.ConfigId -cmatch '\A[a-f0-9]{64}\z'
        $retryConfig = $state.Phase -eq 'Running' -and $validId -and !$script:boundConfig -and !$uncertain -and !$script:stopPending
        if ($script:lastStateKey -ceq $key -and !$retryConfig) { return }
        $newSession = $script:sessionSeen -cne $state.Session -or $script:cycleSeen -ne $state.Cycle
        if ($newSession -or !$active -or !$validId -or $state.ConfigId -cne $script:boundConfig) {
            $script:boundConfig = ''
            if ($script:joinDialog) { $script:joinDialog.Close() }
        }
        $script:cycleSeen = $state.Cycle
        $script:pendingConsent = if (!$uncertain -and $state.Phase -eq 'IcsConsent') { $state } else { $null }
        if ($active) {
            # The stop button belongs to the session. It must never depend
            # on config.json being readable, current or decryptable.
            $script:sessionSeen = $state.Session
            if ($isRecovery) {
                Show-Phase Recovering $state.Message
            } elseif ($script:stopPending -eq $state.Session) {
                Show-Phase Stopping '正在停止热点并恢复网络…'
            } elseif ($uncertain) {
                Show-Phase Unconfirmed '暂时无法确认后台状态。面板会自动复查，你也可以请求停止本次共享。'
            } elseif ($state.Phase -eq 'Running') {
                if ($validId -and !$script:boundConfig) {
                    try {
                        $saved = Get-HotspotSettings -RequireSaved
                        if ($saved.ConfigId -ceq $state.ConfigId) {
                            Set-Editor $saved
                            $script:editorCleared = $false
                            $script:boundConfig = $saved.ConfigId
                        }
                    } catch { $script:boundConfig = '' }
                }
                if (!$script:boundConfig) {
                    $ui.Reveal.IsChecked = $false
                    $ui.Plain.Text = ''
                    $ui.Secret.Password = ''
                    $ui.Ssid.Text = ''
                    $script:editorCleared = $true
                    Show-Phase Running '暂时无法核对本次热点的名称和密码，已暂停扫码。面板会自动重试，仍可关闭热点。'
                } else { Show-Phase Running $state.Message }
            } else { Show-Phase $state.Phase $state.Message }
            $script:lastStateKey = $key
            return
        }
        if ($script:editorCleared) {
            try { Set-Editor (Get-HotspotSettings) }
            catch { Set-Editor (Get-HotspotSettings -Fresh) }
            $script:editorCleared = $false
        }
        $script:lastStateKey = $key
        if ($state.Phase -eq 'Error' -and $state.Message -eq '上次运行意外退出，请先检查网络状态和日志。') {
            Show-Phase Stopped '上次热点意外退出。点下方“一键恢复”核对共享残留，无需拨号。正常开启时也会先核对。'
            return
        }
        $failureAt = [DateTimeOffset]::MinValue
        if ($state.Phase -eq 'Error' -and $state.Time -is [string] -and
            [DateTimeOffset]::TryParse($state.Time, [ref]$failureAt) -and $failureAt.UtcDateTime -lt $script:openedAt) {
            $note = $state.Message
            if ($state.Step -eq 'Recovery' -and $note -match '^防火墙规则 DSH-[0-9a-f]{32}-(DHCP|DNS|Proxy) 已变化或无法确认归属') {
                $note = '上次未能核对热点网卡。可用“一键恢复”重新核对。若仍无法确认归属，请保留原配置。'
            }
            if ($state.Step -eq 'Network' -and $note -match 'SharedAccess' -and $note -match '停止失败|failed to stop') {
                $note = '上次暂停 Windows 系统共享时未能确认端口释放。请先关闭系统移动热点，再点击“开启热点”重新检查。'
            }
            if ($state.Step -eq 'Network' -and !$state.Code -and $note -match '^(传递给方法的一个或多个参数值无效。?|One or more parameter values passed to the method were invalid\.?)$') {
                $note = '上次配置网络时发生参数错误。当前版本已缩短 WinNAT 名称，请点“一键诊断”后重新开启。'
            }
            if ($note -match '^部分设置未能恢复，请检查网络。\s*Wi-Fi Direct\s*$' -and !$state.Step) {
                $when = $failureAt.LocalDateTime
                $code = Get-HotspotWlanFailureCode ($when.AddSeconds(-20)) $ui.Ssid.Text ($when.AddSeconds(1))
                if ($code) { $note = Get-HotspotWirelessFailure $code '' }
                else { $note += '。请检查 Wi-Fi 开关，关闭其他热点或投屏，再点击“一键诊断”。' }
            }
            $prefix = if ($state.RecoverOnly -eq $true) { '上次恢复提示：' } else { '上次启动提示：' }
            Show-Phase Stopped ($prefix + $note)
            return
        }
        Show-Phase $state.Phase $state.Message
    }
    $ui.Plain.Add_TextChanged({
        if ($ui.Reveal.IsChecked -and !$ui.Plain.IsReadOnly -and $ui.Secret.Password -cne $ui.Plain.Text) {
            $ui.Secret.Password = $ui.Plain.Text
        }
    })
    $ui.Reveal.Add_Checked({
        $ui.Plain.Text = $ui.Secret.Password
        $ui.Secret.Visibility = 'Collapsed'
        $ui.Plain.Visibility = 'Visible'
    })
    $ui.Reveal.Add_Unchecked({
        $ui.Plain.Text = ''
        $ui.Plain.Visibility = 'Collapsed'
        $ui.Secret.Visibility = 'Visible'
    })
    $ui.Generate.Add_Click({
        $ui.Secret.Password = New-HotspotPassword
        if ($ui.Reveal.IsChecked) { $ui.Plain.Text = $ui.Secret.Password }
    })
    function New-JoinDialog([string]$Network, [string]$Key) {
        if (!('WifiQr' -as [type])) { Add-Type -Path (Join-Path $script:BinDir 'WifiQr.cs') }
        $matrix = [WifiQr]::Encode($Network, $Key)
        $n = $matrix.GetLength(0)
        $size = $n + 8
        $pixels = New-Object byte[] ($size * $size)
        for ($y=0; $y -lt $size; $y++) {
            for ($x=0; $x -lt $size; $x++) {
                if ($y -lt 4 -or $x -lt 4 -or $y -ge ($n+4) -or $x -ge ($n+4) -or !$matrix[($y-4),($x-4)]) {
                    $pixels[$y*$size+$x] = 255
                }
            }
        }
        $dialog = New-Object Windows.Window
        $dialog.Title = '扫码加入 Wi-Fi'
        $dialog.Background = 'White'
        $dialog.ResizeMode = 'NoResize'
        $dialog.SizeToContent = 'WidthAndHeight'
        $dialog.WindowStartupLocation = 'CenterOwner'
        $dialog.FontFamily = 'Microsoft YaHei UI'
        $box = New-Object Windows.Controls.StackPanel
        $box.Margin = '16,18,16,20'
        $caption = New-Object Windows.Controls.TextBlock
        $caption.Text = $Network
        $caption.TextAlignment = 'Center'
        $caption.FontSize = 17
        $caption.FontWeight = 'SemiBold'
        $caption.MaxWidth = 330
        $caption.TextWrapping = 'Wrap'
        $img = New-Object Windows.Controls.Image
        $img.Source = [Windows.Media.Imaging.BitmapSource]::Create($size,$size,96,96,[Windows.Media.PixelFormats]::Gray8,$null,$pixels,$size)
        [Windows.Media.RenderOptions]::SetBitmapScalingMode($img, 'NearestNeighbor')
        $img.Width = $size * [Math]::Max(3,[Math]::Floor(340/$size))
        $img.Height = $img.Width
        $note = New-Object Windows.Controls.TextBlock
        $note.Text = '二维码含密码，请勿截图外传。'
        if ($ui.Proxy.IsChecked) { $note.Text += [Environment]::NewLine + '已启用 HTTP 代理，请按连接指南手动配置。' }
        $note.TextAlignment = 'Center'
        $note.Foreground = '#52697C'
        $note.FontSize = 13
        [void]$box.Children.Add($caption)
        [void]$box.Children.Add($img)
        [void]$box.Children.Add($note)
        $copyKey = New-Object Windows.Controls.Button
        $copyKey.Content = '复制 Wi-Fi 密码'
        $copyKey.Margin = '0,12,0,0'
        $copyKey.MinHeight = 34
        $copyKey.Add_Click({
            param($sender,$eventArgs)
            try {
                if (!(Test-PanelJoin)) {
                    $sender.Content = '共享状态已变化，暂时无法复制'
                    return
                }
                Set-PanelClipboard $ui.Secret.Password
                $sender.Content = '密码已复制，请注意剪贴板隐私'
            } catch { $sender.Content = '剪贴板忙，请重试' }
        })
        [void]$box.Children.Add($copyKey)
        $scroll = New-Object Windows.Controls.ScrollViewer
        $scroll.VerticalScrollBarVisibility = 'Auto'
        $scroll.Content = $box
        $dialog.MaxHeight = $window.MaxHeight
        $dialog.Content = $scroll
        return $dialog
    }
    function Show-JoinDialog {
        if (!(Test-PanelJoin)) {
            $ui.Hint.Text = '共享状态已变化，请等待面板重新核对。'
            return
        }
        try {
            $script:joinDialog = New-JoinDialog $ui.Ssid.Text $ui.Secret.Password
            $script:joinDialog.Owner = $window
            [void]$script:joinDialog.ShowDialog()
        } catch {
            [void][Windows.MessageBox]::Show($window,'暂时无法显示二维码，请用热点名和密码手动连接。','扫码加入','OK','Information')
        } finally { $script:joinDialog = $null }
    }
    $ui.JoinQr.Add_Click({ Show-JoinDialog })
    $ui.Help.Add_Click({
        $helpText = @(
            '1. 插好网线，完成校园认证和宽带拨号。打开电脑 Wi-Fi 开关，无需连接其他无线网络。'
            '2. 点击“开启热点”，用当前 Windows 账户允许管理员权限。若上次意外退出，程序会先核对共享设置，确认归属后尝试恢复。'
            '3. 如提示系统共享占用端口，确认没有其他设备依赖它，点“仅本次允许暂停系统共享（推荐）”。看到“已开启”后，点击“显示入网二维码”或手动输入密码。'
            '4. iPhone、iPad 和安卓设备使用自动获取 IP 和 DNS；没启用 HTTP 代理时，手机的代理选“关闭”或“无”。无需安装证书或关闭私人 DNS。'
            '5. 若在高级设置启用了 HTTP 代理，iPhone 在无线局域网中点该热点的 ⓘ，选择配置代理、手动。Android 在该热点的高级选项中选择代理、手动。服务器填 192.168.137.1，端口填 8080。二维码不含代理信息。'
            '6. 如果换过密码，先忽略该网络再连接。停止共享时重新打开本窗口，点击“关闭热点”。'
            '如遇异常退出，可在热点关闭时点“一键恢复”。无需拨号，确认后只清理可核实归属的热点 NAT 和临时防火墙规则。若提示仍有待核对项，请保留记录并联系管理员。'
        ) -join ([Environment]::NewLine + [Environment]::NewLine)
        [void][Windows.MessageBox]::Show($window,$helpText,'连接指南','OK','Information')
    })
    function Confirm-PanelRecovery {
        $text = @(
            '只清理能确认属于上次热点的 NAT 和临时防火墙规则。不会开启热点、拨号或重置网络。'
            '归属不明的设置会保留，系统共享、地址和转发可能仍需人工核对。'
            '请用打开面板的 Windows 账户授权。要继续吗？'
        ) -join ([Environment]::NewLine + [Environment]::NewLine)
        return [Windows.MessageBox]::Show($window,$text,'一键恢复','YesNo','Question','No') -eq 'Yes'
    }
    function Start-PanelRecovery {
        if ($script:pending -or $script:stopPending -or $script:busy -or $script:oldActive -or $script:confirming) { return }
        try {
            $before = Get-PanelSession
            if (($before -and $before.Phase -notin 'Stopped','Error') -or (Test-PreviousHost) -or
                (Get-HotspotHostPresence) -ne 'Absent') {
                Update-Panel
                if (!$script:busy) { $ui.Hint.Text = '暂时无法确认热点已停止。请稍后再试。' }
                return
            }
            $script:confirming = $true
            try { if (!(Confirm-PanelRecovery)) { return } } finally { $script:confirming = $false }
            # A different host can start while the confirmation dialog is open.
            $state = Get-PanelSession
            if ($script:pending -or $script:stopPending -or $script:busy -or $script:oldActive -or
                $state.Session -cne $before.Session -or $state.Phase -cne $before.Phase -or
                ($state -and $state.Phase -notin 'Stopped','Error') -or (Test-PreviousHost) -or
                (Get-HotspotHostPresence) -ne 'Absent') {
                Update-Panel
                if (!$script:busy) { $ui.Hint.Text = '共享状态已变化，请核对后重试。' }
                return
            }
            Reset-Diagnosis
            $ui.Diagnosis.Visibility = 'Collapsed'
            $script:settingsReturn = $script:recheckOnTick = $false
            Start-PanelRequest $state -RecoverOnly
        } catch {
            Clear-PanelPending
            if (Test-HostConsentCancelled $_) { Show-Phase Stopped '已取消恢复，未更改网络。' }
            else { Show-Phase Error $_.Exception.Message }
        }
    }
    $ui.Recover.Add_Click({ Start-PanelRecovery })
    function Start-PanelHotspot($FromDiagnosis) {
        if ($script:pending -or $script:stopPending -or $script:busy -or $script:oldActive -or $script:confirming) { return }
        $refresh = [bool]$script:result
        try {
            $settings = Get-Editor
            try { Assert-HotspotSettings $settings }
            catch {
                Show-Phase Error $_.Exception.Message
                if ($refresh) {
                    Reset-Diagnosis
                    Show-Diagnosis (New-DiagnosticResult (Get-PanelContext) $script:requestId $null 'InvalidSettings')
                }
                return
            }
            $state = Get-PanelSession
            if ($state.Session -ceq 'unreadable') {
                Show-Phase $state.Phase $state.Message
                return
            }
            if ($FromDiagnosis -and ($FromDiagnosis.ActionId -cne 'Start' -or
                !(Test-DiagnosticAction $FromDiagnosis (Get-PanelContext) $script:requestId))) {
                Start-PanelCheck
                return
            }
            if (($state -and $state.Phase -notin 'Stopped','Error') -or (Test-PreviousHost) -or
                (Get-HotspotHostPresence) -ne 'Absent') { Update-Panel; return }
            # Consume the intent before calling anything that could re-enter WPF.
            Reset-Diagnosis
            Save-HotspotSettings $settings
            $ui.Advanced.IsExpanded = $false
            Start-PanelRequest $state
            if ($refresh) { Start-PanelCheck }
        } catch {
            Clear-PanelPending
            if (Test-HostConsentCancelled $_) { Show-Phase Stopped '已取消，未开启热点。' }
            else { Show-Phase Error $_.Exception.Message }
            if ($refresh) { Start-PanelCheck }
        }
    }
    function Invoke-PanelAction([long]$Id) {
        $item = $script:result
        if (!$item -or $Id -ne $script:requestId -or $script:acting) { return }
        if (!(Test-DiagnosticAction $item (Get-PanelContext) $script:requestId)) {
            Start-PanelCheck
            return
        }
        $script:acting = $true
        try {
            switch ($item.ActionId) {
                'Start' { Start-PanelHotspot $item }
                'Qr' { Show-JoinDialog; Start-PanelCheck }
                'Wifi' { Open-PanelSettings Wifi }
                'Dial' { Open-PanelSettings Dial }
                'Advanced' {
                    $ui.Advanced.IsExpanded = $true
                    $ui.Dns.BringIntoView()
                    [void]$ui.Dns.Focus()
                }
                'Advice' {
                    [void][Windows.MessageBox]::Show($window,$script:advice[$item.ReasonCode],'处理建议','OK','Information')
                    Start-PanelCheck
                }
            }
        } finally { $script:acting = $false }
    }
    $ui.Action.Add_Click({ Invoke-PanelAction $ui.Action.Tag })
    $ui.Toggle.Add_Click({
        try {
            if ($script:oldActive) {
                if (Test-PreviousHost) {
                    [IO.File]::WriteAllText((Join-Path $script:BinDir 'STOP.flag'), 'stop')
                    Show-Phase Stopping '正在等待旧版热点关闭…'
                }
                return
            }
            if ($script:busy) {
                if ($script:pending -or $script:stopPending -or $script:panelPhase -in 'Recovering','NoState') { return }
                Request-HotspotStop -ExpectedSession $script:sessionSeen
                $script:stopPending = $script:sessionSeen
                Show-Phase Stopping '正在停止热点并恢复网络…'
                Complete-PanelCheck
                return
            }
            Start-PanelHotspot
        } catch { $ui.Hint.Text = $_.Exception.Message }
    })
    if ($CheckNetwork) {
        Set-Editor (Get-HotspotSettings -Fresh)
        Start-PanelCheck
        try {
            while ($script:result.ReasonCode -eq 'Checking') { Start-Sleep -Milliseconds 100; Complete-PanelCheck }
            Write-Output $ui.Summary.Text
            Write-Output $ui.Detail.Text
        } finally { Stop-DiagnosticWorker $script:probe -Closing }
        $window.Close()
        return
    }
    if ($CheckLayout) {
        Set-Editor (Get-HotspotSettings -Fresh)
        Show-Phase Stopped ''
        Assert-HotspotSettings (Get-Editor)
        $ui.Reveal.IsChecked = $true
        if ($ui.Secret.Password -ne $ui.Plain.Text) { throw '密码显示校验失败' }
        $ui.Reveal.IsChecked = $false
        Show-Phase Error (Get-HotspotWirelessFailure '0x80342002' '')
        if ($ui.WifiSettings.Visibility -ne 'Visible') { throw '无线设置入口显示失败' }
        foreach ($step in 'Legacy','Opening','Starting','IcsConsent','Running','Waiting','Stopping','Error','Stopped') {
            Show-Phase $step ''
            if (!$ui.Check.IsEnabled) { throw '网络检查按钮状态错误' }
            if (($ui.AllowOnce.Visibility -eq 'Visible') -ne ($step -eq 'IcsConsent')) { throw '共享确认按钮状态错误' }
            if ($step -eq 'IcsConsent' -and (!$script:busy -or !$ui.Toggle.IsEnabled -or $ui.Toggle.Content -ne '取消启动')) { throw '无法取消本次共享' }
        }
        $dialog = New-JoinDialog $ui.Ssid.Text $ui.Secret.Password
        if (!$dialog.Content.Content.Children[1].Source) { throw '二维码显示测试失败' }
        $dialog.Close()
        # Drive actual WPF handlers with synthetic state and inert host, worker,
        # clipboard and settings doubles. Never consult or change the live host.
        $script:fixture = Get-HotspotSettings -Fresh
        $script:fixture.Ssid = 'Campus-WiFi'
        $script:fixture | Add-Member NoteProperty ConfigId ('a' * 64)
        function Get-HotspotSettings([switch]$Fresh, [switch]$RequireSaved) {
            if ($RequireSaved) {
                $script:configReads++
                if ($script:configFault -eq 'read') { throw 'fixture config unreadable' }
                if ($script:configFault -eq 'missing') { throw 'fixture config missing' }
                if ($script:configFault -eq 'replaced') {
                    $different = $script:fixture.PSObject.Copy()
                    $different.ConfigId = 'b' * 64
                    return $different
                }
            }
            return $script:fixture
        }
        function Get-HotspotSession {
            if ($script:stateFault) { throw 'fixture state broken' }
            if ($script:testState -and $script:testPresence -eq 'Absent' -and $script:testState.Phase -notin 'Stopped','Error') {
                $copy = $script:testState.Clone()
                $copy.Phase = 'Error'
                $copy.Message = '上次运行意外退出，请先检查网络状态和日志。'
                return $copy
            }
            return $script:testState
        }
        function Get-HotspotHostPresence {
            if ($script:testPresence) { return $script:testPresence }
            if ($script:testState) { return 'Present' } else { return 'Absent' }
        }
        function Read-PanelState {
            if ($script:stateFault) { throw 'fixture state broken' }
            return $script:testState
        }
        function Test-PreviousHost { return $false }
        function Save-HotspotSettings { $script:saves++ }
        function Request-HotspotStop([string]$ExpectedSession) {
            if (!$script:allowTestStop -or $ExpectedSession -cne $script:testState.Session) { throw 'Unexpected stop' }
            $script:stopTarget = $ExpectedSession
        }
        function Confirm-PanelRecovery {
            $script:confirmations++
            if ($script:testConfirm -eq 'Race') { $script:testPresence = 'Unknown' }
            return $script:testConfirm -ne 'No'
        }
        function Start-HotspotHost([switch]$RecoverOnly,[switch]$UiConsent,[switch]$PassThru,[string]$RequestId) {
            if ($RequestId -cnotmatch '\A[a-f0-9]{32}\z' -or $RequestId -cne $script:pending.Id) { throw 'Unbound request' }
            if (!$PassThru -or [bool]$RecoverOnly -eq [bool]$UiConsent) { throw 'Invalid host mode' }
            if ($RecoverOnly) {
                $script:recoveries++
                if ($script:testConfirm -ne 'CancelUAC') {
                    $child = [pscustomobject]@{HasExited=$false; ExitCode=0; Closed=$false}
                    $child | Add-Member ScriptMethod Dispose { $this.Closed=$true }
                    return $child
                }
            } else { $script:starts++ }
            throw [ComponentModel.Win32Exception]::new(1223)
        }
        function Start-Process { param($FilePath,$ErrorAction) $script:settingsUri = $FilePath }
        function Set-PanelClipboard([string]$Text) {
            $buffer = [Windows.DataObject]::new()
            $buffer.SetText($Text)
            $script:copied = $buffer.GetText()
        }
        function Start-DiagnosticWorker($Request) {
            $script:workers++
            $child = [pscustomobject]@{HasExited=$false; ExitCode=0}
            $child | Add-Member ScriptMethod Kill { $this.HasExited=$true }
            $child | Add-Member ScriptMethod Dispose {}
            return @{Process=$child; Request=$Request; Clock=@{Elapsed=[TimeSpan]::Zero}
                Output=@{IsCompleted=$true; Status='RanToCompletion'; Result='Available|Ready|On|Connected'}}
        }
        function Invoke-TestButton($Button) {
            $Button.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
        }
        $script:AppHome = Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid().ToString())
        $script:testState = $null
        $script:workers = $script:starts = $script:saves = 0
        $ui.Ssid.Text = ''
        Invoke-TestButton $ui.Check
        if ($script:result.ReasonCode -ne 'InvalidSettings' -or $script:workers) { throw 'Invalid settings accepted' }
        $ui.Ssid.Text = 'Campus-WiFi'
        foreach ($badSecret in 'Example 12345','abcdefghijk中','12345678901') {
            $ui.Secret.Password = $badSecret
            Invoke-TestButton $ui.Check
            if ($script:result.ReasonCode -ne 'InvalidSettings' -or $script:workers) { throw 'R9 invalid password passed diagnostic check' }
        }
        $ui.Secret.Password = 'Example12345'
        $ui.Ssid.Text = '中' * 11
        Invoke-TestButton $ui.Check
        if ($script:result.ReasonCode -ne 'InvalidSettings' -or $script:workers) { throw 'R9 invalid SSID passed diagnostic check' }
        $ui.Ssid.Text = 'Campus-WiFi'
        Invoke-TestButton $ui.Check
        Start-PanelCheck
        if ($script:workers -ne 1 -or !$ui.Toggle.IsEnabled -or $script:busy) { throw 'Concurrent probe or disabled main button' }
        $script:probe.Clock.Elapsed=[TimeSpan]::FromSeconds(13)
        Complete-PanelCheck
        if ($script:result.ReasonCode -ne 'Timeout' -or !$ui.Toggle.IsEnabled) { throw 'Deadline failed' }
        $ui.Reveal.IsChecked = $true
        if ($script:result.ReasonCode -ne 'Timeout') { throw 'Password visibility invalidated timeout result' }
        $ui.Plain.Text = 'example12345'
        if ($ui.Secret.Password -cne $ui.Plain.Text -or $script:result.ReasonCode -ne 'Stale') { throw 'Password edit ignored' }
        $ui.Reveal.IsChecked = $false
        $ui.Secret.Password = $script:fixture.Password
        Invoke-TestButton $ui.Retry
        $script:probe.Process.HasExited=$true
        Complete-PanelCheck
        if ($script:result.ActionId -ne 'Start') { throw 'Missing explicit startup' }
        $oldId = $script:requestId
        foreach ($show in $true,$false) {
            $ui.Reveal.IsChecked = $show
            if ($script:result.ReasonCode -ne 'Ready' -or $script:requestId -ne $oldId) { throw 'Password visibility invalidated diagnosis' }
        }
        # Exercise the actual shortcut button and COM writer only in a private temp directory.
        function Get-PanelDesktop { return $script:AppHome }
        $savedBinDir = $script:BinDir
        $testExe = Join-Path $script:AppHome 'XMUT-hotspot.exe'
        $testLink = Join-Path $script:AppHome '宽带热点.lnk'
        $testShell = $testShortcut = $null
        [void][IO.Directory]::CreateDirectory($script:AppHome)
        try {
            $script:BinDir = Join-Path $script:AppHome 'PPPoE-Hotspot\win'
            Invoke-TestButton $ui.Shortcut
            if ($ui.Hint.Text -notlike '找不到*XMUT-hotspot.exe*' -or (Test-Path -LiteralPath $testLink)) { throw 'Missing launcher accepted' }
            [void][IO.Directory]::CreateDirectory($testExe)
            try { if (Get-PanelLauncher $script:BinDir) { throw 'Launcher directory accepted' } }
            finally { [IO.Directory]::Delete($testExe, $false) }
            [IO.File]::WriteAllText($testExe,'fixture')
            if ((Get-PanelLauncher (Join-Path $script:AppHome 'win')) -cne $testExe) { throw 'Repository launcher not found' }
            Invoke-TestButton $ui.Shortcut
            if ($ui.Hint.Text -notlike '已在桌面*' -or ![IO.File]::Exists($testLink)) { throw 'Student shortcut not created' }
            $testShell = New-Object -ComObject WScript.Shell
            $testShortcut = $testShell.CreateShortcut($testLink)
            if ($testShortcut.TargetPath -ne $testExe -or $testShortcut.WorkingDirectory -ne $script:AppHome -or
                $testShortcut.IconLocation.Replace(', ', ',') -ne "$testExe,0" -or $testShortcut.Arguments) { throw 'Incorrect shortcut properties' }
            $hash = (Get-FileHash -LiteralPath $testLink).Hash
            Invoke-TestButton $ui.Shortcut
            if ($ui.Hint.Text -notlike '*未覆盖*' -or (Get-FileHash -LiteralPath $testLink).Hash -ne $hash) { throw 'Existing shortcut overwritten' }
            if ($script:requestId -ne $oldId -or $script:result.ReasonCode -ne 'Ready' -or $script:starts -or $script:saves) { throw 'Shortcut changed panel state' }
        } finally {
            $script:BinDir = $savedBinDir
            if ($testShortcut) { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($testShortcut) }
            if ($testShell) { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($testShell) }
            [IO.File]::Delete($testLink)
            [IO.File]::Delete($testExe)
            [IO.Directory]::Delete($script:AppHome, $false)
        }
        $ui.Proxy.IsChecked=$true
        $ui.Proxy.IsChecked=$false
        Invoke-PanelAction $oldId
        if ($script:result.ReasonCode -ne 'Stale' -or $script:starts) { throw 'Edited settings reused' }
        Start-PanelCheck
        $script:probe.Process.HasExited=$true
        Complete-PanelCheck
        $oldId = $script:requestId
        Invoke-TestButton $ui.Action
        Invoke-PanelAction $oldId
        if ($script:starts -ne 1 -or $script:saves -ne 1 -or $ui.Hint.Text -notlike '已取消*' -or $script:pending) { throw 'UAC cancellation or duplicate startup' }
        $script:probe.Process.HasExited=$true
        Complete-PanelCheck
        $script:testState=@{Session=[Guid]::NewGuid().ToString('N'); Phase='Running'; Step='Monitor'; Cycle=1; Time=[datetime]::UtcNow.ToString('o'); Code=''}
        Invoke-TestButton $ui.Action
        if ($script:starts -ne 1 -or $script:result.ActionId -ne 'None') { throw 'Stale Start after new host' }
        $script:testState.ConfigId=$script:fixture.ConfigId
        $script:configReads=0
        foreach ($fault in 'read','missing','replaced') {
            $script:configFault=$fault
            Update-Panel
            Start-PanelCheck
            if (!$script:busy -or $script:sessionSeen -cne $script:testState.Session -or $ui.Toggle.Content -ne '关闭热点' -or
                !$ui.Toggle.IsEnabled -or $ui.JoinQr.Visibility -eq 'Visible' -or $ui.Secret.Password -or $ui.Reveal.IsEnabled -or
                $script:result.ActionId -ne 'None' -or (Test-PanelJoin)) { throw "R4 unsafe editor or missing stop: $fault" }
        }
        $script:allowTestStop=$true
        Invoke-TestButton $ui.Toggle
        if ($script:stopTarget -cne $script:testState.Session) { throw 'R4 stop did not target live session' }
        $script:stopPending=''
        $script:allowTestStop=$false
        $script:configFault=''
        Update-Panel
        if ($script:configReads -ne 4 -or !(Test-PanelJoin) -or $ui.Secret.Password -cne $script:fixture.Password) { throw 'R4 no retry after transient config failure' }
        $script:testState.Time=[datetime]::UtcNow.AddSeconds(-40).ToString('o')
        Update-Panel
        Start-PanelCheck
        if ($script:panelPhase -ne 'Unconfirmed' -or $ui.JoinQr.Visibility -eq 'Visible' -or !$ui.Toggle.IsEnabled -or
            !$script:busy -or $script:result.ReasonCode -ne 'Unknown' -or (Test-PanelJoin)) { throw 'R8 stale heartbeat accepted' }
        $script:testState.Time=[datetime]::UtcNow.ToString('o')
        Update-Panel
        if ($script:panelPhase -ne 'Running' -or !(Test-PanelJoin)) { throw 'R8 heartbeat did not recover' }
        $heldState=$script:testState
        $script:testState=$null
        $script:testPresence='Present'
        Update-Panel
        if ($ui.Toggle.IsEnabled -or $ui.Recover.IsEnabled -or (Test-PanelJoin) -or $script:sessionSeen -cne $heldState.Session) { throw 'Missing status treated as idle' }
        $script:testPresence=''
        $script:testState=$heldState
        Update-Panel
        if (!(Test-PanelJoin)) { throw 'Live host did not reappear' }
        $before=$script:workers
        Invoke-TestButton $ui.Check
        $oldId=$script:requestId
        Invoke-TestButton $ui.Retry
        if ($ui.Toggle.Content -ne '关闭热点' -or $ui.JoinQr.Visibility -ne 'Visible' -or $script:workers -ne $before -or
            $script:result.ActionId -ne 'Qr' -or $script:requestId -le $oldId) { throw 'Active diagnostics changed panel or launched idle checks' }
        Invoke-TestButton $ui.PreviewReport
        $preview = $ui.ReportText.Text
        if (!$preview -or $preview.Contains($ui.Ssid.Text) -or $preview.Contains($ui.Secret.Password) -or $script:copied) { throw 'Unsafe preview' }
        Invoke-TestButton $ui.CopyReport
        if ($script:copied -cne $preview) { throw 'Preview differs from clipboard input' }
        $script:stopPending=$script:sessionSeen
        Complete-PanelCheck
        if ($script:result.ReasonCode -ne 'Stopping' -or $ui.Action.Visibility -eq 'Visible') { throw 'Pending stop did not override QR' }
        $script:stopPending=''
        $script:testState.Phase='Waiting'
        $script:testState.Step='Reconnect'
        Show-Phase Waiting ''
        Start-PanelCheck
        Invoke-TestButton $ui.Action
        if ($script:settingsUri -ne 'ms-settings:network-dialup') { throw 'Wrong settings target' }
        $before=$script:requestId
        Request-SettingsRecheck
        Request-SettingsRecheck
        Invoke-ScheduledCheck
        Invoke-ScheduledCheck
        if ($script:requestId -ne $before + 1) { throw 'Duplicate or missing focus recheck' }
        # The recovery button is never a diagnostic action. Use a stale host
        # snapshot, a confirmation double and a fake process with no privileges.
        $script:recoveries = $script:confirmations = 0
        Invoke-TestButton $ui.Recover
        if ($script:confirmations -or $ui.Recover.IsEnabled -or $ui.UsageNote.Text -notmatch '关闭热点') { throw 'Recovery exposed on a live session' }
        $script:testPresence='Absent'
        Update-Panel
        Start-PanelCheck
        if ($ui.Hint.Text -notmatch '一键恢复' -or $script:result.ReasonCode -ne 'Interrupted' -or
            $ui.Action.Visibility -eq 'Visible' -or !$ui.Recover.IsEnabled) { throw 'No independent recovery guidance' }
        $script:testConfirm='No'
        Invoke-TestButton $ui.Recover
        if ($script:confirmations -ne 1 -or $script:recoveries -or $script:pending) { throw 'Confirmation ignored' }
        $script:testConfirm='Race'
        Invoke-TestButton $ui.Recover
        if ($script:recoveries -or $script:pending) { throw 'Presence change ignored' }
        $script:testPresence='Absent'
        Update-Panel
        $script:testConfirm='CancelUAC'
        Invoke-TestButton $ui.Recover
        if ($script:pending -or $script:recoveries -ne 1 -or $ui.Hint.Text -notlike '已取消恢复*') { throw 'Recovery UAC cancellation ignored' }
        $script:testConfirm='Yes'
        Invoke-TestButton $ui.Recover
        $wrong = $script:pending.Process
        $wrong.HasExited=$true
        $wrong.ExitCode=5
        Update-Panel
        Update-Panel
        if (!$wrong.Closed -or $script:pending -or $ui.Hint.Text -notmatch '账户不同') { throw 'Mismatched account not explained' }
        Invoke-TestButton $ui.Recover
        $script:pending.Until=[DateTime]::MinValue
        Update-Panel
        Update-Panel
        if ($script:pending -or $ui.Hint.Text -notmatch '没有收到恢复结果') { throw 'Old session accepted after timeout' }
        $ui.Dns.Text='invalid'
        Invoke-TestButton $ui.Recover
        $handle=$script:pending.Process
        Invoke-TestButton $ui.Recover
        Invoke-TestButton $ui.Toggle
        Start-PanelCheck
        if ($script:recoveries -ne 4 -or !$script:pending -or $ui.Toggle.IsEnabled -or
            $script:result.ReasonCode -ne 'Recovering') { throw 'Pending recovery allowed duplicate request' }
        $script:testState=@{Session=[Guid]::NewGuid().ToString('N'); Phase='Starting'; Step='Recovery'; Cycle=0
            Message='正在核对'; Time=[datetime]::UtcNow.ToString('o'); RecoverOnly=$true; RequestId=[Guid]::NewGuid().ToString('N')}
        Update-Panel
        if (!$script:pending -or $handle.Closed) { throw 'Unrelated session acknowledged our request' }
        $script:testState.RequestId=$script:pending.Id
        $script:testPresence='Present'
        Update-Panel
        Invoke-TestButton $ui.Toggle
        Start-PanelCheck
        if (!$handle.Closed -or $script:pending -or $ui.Toggle.IsEnabled -or $ui.Recover.IsEnabled -or
            $ui.Status.Text -ne '恢复中' -or $ui.Dns.Text -ne 'invalid' -or $script:result.ReasonCode -ne 'Recovering') { throw 'Recovery changed editor or allowed stop' }
        $script:testState.Phase='Stopped'
        $script:testState.Step='Idle'
        $script:testState.Message='恢复流程已结束'
        $script:testPresence='Absent'
        Update-Panel
        if ($script:busy -or !$ui.Recover.IsEnabled -or !$ui.Toggle.IsEnabled -or $ui.Hint.Text -ne '恢复流程已结束' -or
            $script:starts -ne 1 -or $script:saves -ne 1 -or $ui.Dns.Text -ne 'invalid') { throw 'Recovery did not return to idle safely' }
        $script:testState.Phase='Error'
        $script:testState.Time='broken timestamp'
        Update-Panel
        if (!$ui.Recover.IsEnabled -or $script:busy) { throw 'Damaged timestamp prevented recovery' }
        # Malformed state may not block a dedicated recovery if both
        # checks confirm absence. A live or inaccessible lock is a veto.
        $script:stateFault=$true
        foreach ($presence in 'Present','Unknown') {
            $script:testPresence=$presence
            Invoke-TestButton $ui.Recover
            if ($script:recoveries -ne 4 -or $script:pending) { throw 'R5 bypassed a host guard' }
        }
        $script:testPresence='Absent'
        Update-Panel
        Invoke-TestButton $ui.Recover
        if ($script:recoveries -ne 5 -or !$script:pending.RecoverOnly) { throw 'R5 recovery blocked by broken status' }
        Update-Panel
        if (!$script:pending) { throw 'R5 damaged prior status mistaken for acknowledgement' }
        $script:stateFault=$false
        $script:testState.RequestId=$script:pending.Id
        $script:testState.Session=[guid]::NewGuid().ToString('N')
        Update-Panel
        if ($script:pending -or $script:busy) { throw 'R5 recovery result not consumed' }
        Reset-Diagnosis
        $ui.Dns.Text=''
        $script:testState=$null
        Show-Phase Stopped ''
        Show-Diagnosis (New-DiagnosticResult (Get-PanelContext) $script:requestId @{ReasonCode='NoBroadband'; Wifi='On'; Broadband='Disconnected'})
        foreach ($width in 414,464) {
            $size=[Windows.Size]::new($width,420)
            $window.Content.Measure($size)
            $window.Content.Arrange([Windows.Rect]::new(0,0,$width,420))
            $window.Content.UpdateLayout()
            if ($window.Content.ScrollableHeight -le 0 -or $ui.Action.ActualWidth -le 0 -or
                !$ui.Shortcut.IsTabStop -or $ui.Shortcut.ActualWidth -lt 110 -or $ui.UsageNote.ActualWidth -lt 80 -or
                !$ui.Recover.IsTabStop -or $ui.Recover.ActualWidth -lt 65 -or !$ui.Retry.Focusable -or !$ui.Action.IsTabStop) { throw 'Layout, scrolling or keyboard navigation failed' }
        }
        if ($PreviewPath) {
            $ui.CheckTime.Text = '本次检查'
            $root = $window.Content
            $size = [Windows.Size]::new(464, 900)
            $root.Measure($size)
            $bounds = [Windows.Rect]::new(0,0,464,$root.DesiredSize.Height)
            $root.Arrange($bounds)
            $root.UpdateLayout()
            $bmp = [Windows.Media.Imaging.RenderTargetBitmap]::new(464,[int]$bounds.Height,96,96,[Windows.Media.PixelFormats]::Pbgra32)
            $bmp.Render($root)
            $encoder = [Windows.Media.Imaging.PngBitmapEncoder]::new()
            $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
            $stream = [IO.File]::Open($PreviewPath,[IO.FileMode]::Create)
            try { $encoder.Save($stream) } finally { $stream.Dispose() }
        }
        $window.Close()
        Write-Output 'PASS: WPF layout (414/464), password visibility, desktop shortcut (temp directory), QR/session binding, lost credentials, corrupt status, validation, heartbeat, UAC, request correlation, stale/duplicate actions, recovery consent, timeout, progress, settings return and preview/copy equality'
        return
    }
    try { Set-Editor (Get-HotspotSettings) }
    catch { Set-Editor (Get-HotspotSettings -Fresh); Show-Phase Error $_.Exception.Message }
    try { Update-Panel }
    catch { Show-Phase Error '暂时无法读取热点状态，面板会自动重试。' }
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromSeconds(1)
    $timer.Add_Tick({
        try {
            Show-RequestedHotspotPanel $panelGate $window $script:joinDialog
            Update-Panel
        } catch {
            if ($script:panelPhase -eq 'Running') {
                $script:lastStateKey = ''
                Show-Phase Unconfirmed '暂时无法读取后台状态，面板会自动重试。'
            } else { $ui.Hint.Text = '暂时无法读取热点状态，请稍后重试。' }
        }
        try {
            Invoke-ScheduledCheck
            Complete-PanelCheck
        } catch {
            Reset-Diagnosis
            Show-Diagnosis (New-DiagnosticResult (Get-PanelContext) $script:requestId $null 'Unknown')
        }
    })
    $window.Add_ContentRendered({ Confirm-HotspotPanel $LauncherReady })
    $timer.Start()
    try { [void]$window.ShowDialog() } finally {
        $timer.Stop()
        Clear-PanelPending
        Stop-DiagnosticWorker $script:probe -Closing
    }
} catch {
    if ($CheckLayout -or $CheckNetwork -or !(Get-Command Show-HotspotPanelFailure -CommandType Function -ErrorAction SilentlyContinue)) { throw }
    Show-HotspotPanelFailure $_ $LauncherReady
} finally {
    if ($panelGate) { $panelGate.Dispose() }
}
