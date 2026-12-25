#requires -Version 5.1
param([switch]$CheckLayout, [string]$PreviewPath, [switch]$CheckNetwork)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase
try {
    . (Join-Path $PSScriptRoot 'Common.ps1')
    . (Join-Path $PSScriptRoot 'Wireless.ps1')
    $xaml = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Hotspot.xaml'))
    $window = [Windows.Markup.XamlReader]::Parse($xaml)
    $window.MaxHeight = [Math]::Max(380, [Windows.SystemParameters]::WorkArea.Height - 36)
    $ui = @{}
    foreach ($name in 'Badge','Status','Hint','Ssid','Secret','Plain','Generate','Reveal','Advanced','Uplink','Dns','Reconnect','PauseIcs','DnsRelay','Proxy','Toggle','JoinQr','Help','Check','AllowOnce','WifiSettings') {
        $ui[$name] = $window.FindName($name)
        if (!$ui[$name]) { throw "缺少界面组件 $name" }
    }
    $initialHint = $ui.Hint.Text
    $script:busy = $false
    $script:pending = $null
    $script:pendingConsent = $null
    $script:sessionSeen = ''
    $script:stopPending = ''
    $script:lastStateKey = ''
    $script:oldActive = $false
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
        $ui.JoinQr.Visibility = if ($Phase -eq 'Running') { 'Visible' } else { 'Collapsed' }
        if ($Phase -ne 'Running' -and $script:joinDialog) { $script:joinDialog.Close() }
        $ui.AllowOnce.Visibility = if ($Phase -eq 'IcsConsent') { 'Visible' } else { 'Collapsed' }
        $ui.WifiSettings.Visibility = if ($Phase -in @('Error','Stopped') -and $Description -match 'Wi-Fi 开关|硬件开关|无线网卡|0x80342002|飞行模式') { 'Visible' } else { 'Collapsed' }
        $script:busy = $Phase -in @('Starting','Running','Waiting','Stopping','Legacy','Opening','IcsConsent')
        $ui.Toggle.IsEnabled = $Phase -notin @('Stopping','Opening','Checking')
        $ui.Check.IsEnabled = !$script:busy -and $Phase -ne 'Checking'
        foreach ($key in 'Ssid','Secret','Generate','Advanced') { $ui[$key].IsEnabled = !$script:busy }
        $ui.Plain.IsReadOnly = $script:busy
        $ui.Toggle.Content = if ($script:busy) { '关闭热点' } else { '开启热点' }
        $ui.Toggle.Background = if ($script:busy) { '#26445E' } else { '#076D60' }
        $ui.Badge.Background = '#E2E9EF'
        $ui.Hint.Foreground = '#40576B'
        $ui.Status.Text = switch ($Phase) {
            'Checking' { '检查中' }
            'Available' { $ui.Badge.Background = '#C2F3E1'; '宽带就绪' }
            'Recheck' { $ui.Badge.Background = '#FFE8B8'; '宽带已拨通' }
            'Opening' { $ui.Toggle.Content = '正在启动…'; '授权中' }
            'Starting' { $ui.Toggle.Content = '取消启动'; '启动中' }
            'IcsConsent' { $ui.Toggle.Content = '取消启动'; $ui.Badge.Background = '#FFE8B8'; '等待确认' }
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
    function Start-PanelCheck {
        if ($script:probe -or $script:busy) { return }
        $runner = [PowerShell]::Create()
        try {
            $task = {
                param($folder, $alias, $resolver)
                $ErrorActionPreference = 'Stop'
                $recovery = ''
                try {
                    . (Join-Path $folder 'Common.ps1')
                    . (Join-Path $folder 'Wireless.ps1')
                    . (Join-Path $folder 'NetworkState.ps1')
                    . (Join-Path $folder 'RecoveryRules.ps1')
                    . (Join-Path $folder 'Recovery.ps1')
                    # Preview only. The elevated host rechecks ownership before restoring anything.
                    $recovery = [string](Get-HotspotRecoveryHint)
                    . (Join-Path $folder 'Upstream.ps1')
                    Assert-HotspotRadio
                    $link = Get-HotspotUplink $alias
                    if (!$link.Ppp -or !$link.Address) { throw '请先完成校园认证并拨通宽带，再点击“检查网络”。' }
                    $null = @(Get-HotspotResolvers $link $resolver)
                    if ($recovery) {
                        [pscustomobject]@{Phase='Recheck'; Message="「$($link.Name)」已拨通。$recovery"}
                    } else {
                        [pscustomobject]@{Phase='Available'; Message="「$($link.Name)」已拨通，路由和 DNS 配置检查通过。可以开启热点。"}
                    }
                } catch {
                    $message = $_.Exception.Message
                    if ($recovery) { $message += [Environment]::NewLine + $recovery }
                    [pscustomobject]@{Phase='Error'; Message=$message}
                }
            }
            $null = $runner.AddScript($task.ToString()).AddArgument($script:BinDir).AddArgument($ui.Uplink.Text.Trim()).AddArgument($ui.Dns.Text.Trim())
            $script:probe = @{Runner=$runner; Handle=$runner.BeginInvoke(); Key=$script:lastStateKey; Alias=$ui.Uplink.Text; Dns=$ui.Dns.Text}
            Show-Phase Checking '正在检查上次共享、Wi-Fi、拨号、路由和 DNS…'
        } catch {
            $runner.Dispose()
            $script:probe = $null
            Show-Phase Error $_.Exception.Message
        }
    }
    function Complete-PanelCheck {
        $job = $script:probe
        if (!$job -or !$job.Handle.IsCompleted) { return }
        try {
            $answer = $job.Runner.EndInvoke($job.Handle) | Select-Object -Last 1
            if ($script:busy -or $job.Key -ne $script:lastStateKey) { return }
            if ($job.Alias -ne $ui.Uplink.Text -or $job.Dns -ne $ui.Dns.Text) {
                Show-Phase Stopped '设置已经变化，可以重新检查网络。'
            } elseif ($answer.Phase) { Show-Phase $answer.Phase $answer.Message }
            else { Show-Phase Error '读取网络状态失败，请重新检查。' }
        } catch { Show-Phase Error $_.Exception.Message }
        finally { $job.Runner.Dispose(); $script:probe = $null }
    }
    $ui.Check.Add_Click({ Start-PanelCheck })
    $ui.WifiSettings.Add_Click({
        try { Start-Process -FilePath 'ms-settings:network-wifi' -ErrorAction Stop }
        catch { $ui.Hint.Text = '请在 Windows 设置中打开“网络和 Internet”下的 Wi-Fi 开关。' }
    })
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
    function Update-Panel {
        $state = Get-HotspotSession
        $active = $state -and $state.Phase -notin @('Stopped','Error')
        if ($script:pending) {
            if ($state -and $state.Session -ne $script:pending.Old) {
                $script:pending = $null
            } elseif ([DateTime]::UtcNow -gt $script:pending.Until) {
                $script:pending = $null
                Show-Phase Error '没有收到启动信号。请用当前账户允许管理员权限，检查文件是否完整。'
                return
            } else { return }
        }
        $script:oldActive = !$active -and (Test-PreviousHost)
        if ($script:oldActive) {
            if ($script:lastStateKey -ne 'Legacy') {
                $script:lastStateKey = 'Legacy'
                Show-Phase Legacy '本目录的旧版热点正在运行。下方是新版设置，切换前请先停止旧版。'
            }
            return
        }
        $key = "$($state.Session)|$($state.Phase)|$($state.Message)|$($state.Challenge)"
        if ($script:lastStateKey -eq $key) { return }
        $script:lastStateKey = $key
        $script:pendingConsent = if ($state.Phase -eq 'IcsConsent') { $state } else { $null }
        if ($active -and $state.Session -ne $script:sessionSeen) {
            Set-Editor (Get-HotspotSettings)
            $script:sessionSeen = $state.Session
        }
        if ($active -and $script:stopPending -eq $state.Session) { Show-Phase Stopping '正在停止热点并恢复网络…'; return }
        if ($state.Phase -eq 'Error' -and $state.Message -eq '上次运行意外退出，请先检查网络状态和日志。') {
            Show-Phase Stopped '上次热点意外退出。可先点“检查网络”。再次开启时，程序会核对并尝试恢复上次的共享设置。'
            return
        }
        if ($state.Phase -eq 'Error' -and $state.Time -and ([DateTimeOffset]$state.Time).UtcDateTime -lt $script:openedAt) {
            $note = $state.Message
            if ($state.Step -eq 'Recovery' -and $note -match '^防火墙规则 DSH-[0-9a-f]{32}-(DHCP|DNS|Proxy) 已变化或无法确认归属') {
                $note = '上次未能核对热点网卡。请点“检查网络”重新核对，确认后点“开启热点”即可尝试恢复。'
            }
            if ($state.Step -eq 'Network' -and $note -match 'SharedAccess' -and $note -match '停止失败|failed to stop') {
                $note = '上次暂停 Windows 系统共享时未能确认端口释放。请先关闭系统移动热点，再点击“开启热点”重新检查。'
            }
            if ($state.Step -eq 'Network' -and !$state.Code -and $note -match '^(传递给方法的一个或多个参数值无效。?|One or more parameter values passed to the method were invalid\.?)$') {
                $note = '上次配置网络时发生参数错误。当前版本已缩短 WinNAT 名称，请点“检查网络”后重新开启。'
            }
            if ($note -match '^部分设置未能恢复，请检查网络。\s*Wi-Fi Direct\s*$' -and !$state.Step) {
                $when = ([DateTimeOffset]$state.Time).LocalDateTime
                $code = Get-HotspotWlanFailureCode ($when.AddSeconds(-20)) $ui.Ssid.Text ($when.AddSeconds(1))
                if ($code) { $note = Get-HotspotWirelessFailure $code '' }
                else { $note += '。请检查 Wi-Fi 开关，关闭其他热点或投屏，再点击“检查网络”。' }
            }
            Show-Phase Stopped ('上次启动提示：' + $note)
            return
        }
        Show-Phase $state.Phase $state.Message
    }
    $ui.Plain.Add_TextChanged({
        if ($ui.Reveal.IsChecked -and !$ui.Plain.IsReadOnly) { $ui.Secret.Password = $ui.Plain.Text }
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
        $note.TextAlignment = 'Center'
        $note.Foreground = '#52697C'
        $note.FontSize = 13
        [void]$box.Children.Add($caption)
        [void]$box.Children.Add($img)
        [void]$box.Children.Add($note)
        $dialog.Content = $box
        return $dialog
    }
    $ui.JoinQr.Add_Click({
        try {
            $script:joinDialog = New-JoinDialog $ui.Ssid.Text $ui.Secret.Password
            $script:joinDialog.Owner = $window
            [void]$script:joinDialog.ShowDialog()
        } catch {
            [void][Windows.MessageBox]::Show($window,'暂时无法显示二维码，请用热点名和密码手动连接。','扫码加入','OK','Information')
        } finally { $script:joinDialog = $null }
    })
    $ui.Help.Add_Click({
        $helpText = @(
            '1. 插好网线，完成校园认证和宽带拨号。打开电脑 Wi-Fi 开关，无需连接其他无线网络。'
            '2. 点击“开启热点”，用当前 Windows 账户允许管理员权限。若上次意外退出，程序会先核对共享设置，确认归属后尝试恢复。'
            '3. 如提示系统共享占用端口，确认没有其他设备依赖它，点“仅本次允许暂停系统共享（推荐）”。看到“已开启”后，点击“显示入网二维码”或手动输入密码。'
            '4. iPhone、iPad 和安卓设备使用自动获取 IP 和 DNS；没启用 HTTP 代理时，手机的代理选“关闭”或“无”。无需安装证书或关闭私人 DNS。'
            '5. 若在高级设置启用了 HTTP 代理（抗检测用，让手机的 HTTP(S) 请求经电脑发出）：iPhone 设置→无线局域网→该热点的 ⓘ→配置代理→手动，服务器 192.168.137.1、端口 8080；Android 设置→WLAN→点该热点（或长按→修改网络）→高级选项→代理→手动，主机名 192.168.137.1、端口 8080。二维码不含代理信息。'
            '6. 如果换过密码，先忽略该网络再连接。停止共享时重新打开本窗口，点击“关闭热点”。'
            '高级选项只在需要时开启。程序不会代替你进行校园认证或宽带拨号。'
        ) -join ([Environment]::NewLine + [Environment]::NewLine)
        [void][Windows.MessageBox]::Show($window,$helpText,'连接指南','OK','Information')
    })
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
                $script:stopPending = $script:sessionSeen
                Request-HotspotStop
                Show-Phase Stopping '正在停止热点并恢复网络…'
                return
            }
            $settings = Get-Editor
            Assert-HotspotSettings $settings
            # The host checks the radio after recovery, even if Wi-Fi is now off.
            $state = Get-HotspotSession
            if ($state -and $state.Phase -notin @('Stopped','Error')) { Update-Panel; return }
            Save-HotspotSettings $settings
            $ui.Advanced.IsExpanded = $false
            Show-Phase Opening '请用当前账户允许管理员权限。若上次意外退出，程序会先核对并尝试恢复共享设置。'
            Start-HotspotHost -UiConsent
            $script:pending = @{Old=$state.Session; Until=[DateTime]::UtcNow.AddSeconds(25)}
        } catch {
            $script:pending = $null
            Show-Phase Error $_.Exception.Message
        }
    })
    if ($CheckNetwork) {
        Set-Editor (Get-HotspotSettings -Fresh)
        Start-PanelCheck
        while ($script:probe) { Start-Sleep -Milliseconds 100; Complete-PanelCheck }
        Write-Output $ui.Hint.Text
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
        foreach ($step in 'Checking','Available','Recheck','Opening','Starting','IcsConsent','Running','Waiting','Stopping','Error','Stopped') {
            Show-Phase $step ''
            if ($ui.Check.IsEnabled -ne ($step -in @('Available','Recheck','Error','Stopped'))) { throw '网络检查按钮状态错误' }
            if ($step -eq 'Recheck' -and (!$ui.Toggle.IsEnabled -or $script:busy)) { throw '复核提示阻止了启动授权' }
            if (($ui.AllowOnce.Visibility -eq 'Visible') -ne ($step -eq 'IcsConsent')) { throw '共享确认按钮状态错误' }
            if ($step -eq 'IcsConsent' -and (!$script:busy -or !$ui.Toggle.IsEnabled -or $ui.Toggle.Content -ne '取消启动')) { throw '无法取消本次共享' }
        }
        $dialog = New-JoinDialog $ui.Ssid.Text $ui.Secret.Password
        if (!$dialog.Content.Children[1].Source) { throw '二维码显示测试失败' }
        $dialog.Close()
        if ($PreviewPath) {
            $ui.Ssid.Text = 'Campus-WiFi'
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
        Write-Output 'PASS: WPF controls, settings, password reveal and status transitions'
        return
    }
    try { Set-Editor (Get-HotspotSettings); Update-Panel }
    catch { Set-Editor (Get-HotspotSettings -Fresh); Show-Phase Error $_.Exception.Message }
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromSeconds(1)
    $timer.Add_Tick({ try { Update-Panel; Complete-PanelCheck } catch { $ui.Hint.Text = $_.Exception.Message } })
    $timer.Start()
    try { [void]$window.ShowDialog() } finally {
        $timer.Stop()
        if ($script:probe) { $script:probe.Runner.Stop(); $script:probe.Runner.Dispose() }
    }
} catch {
    if ($CheckLayout -or $CheckNetwork) { throw }
    [void][Windows.MessageBox]::Show($_.Exception.Message,'宽带热点启动失败','OK','Error')
}
