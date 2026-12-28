# Windows PowerShell 5.1. Loading this file does not change radio state.
function Get-HotspotRadioState {
    if (!('WifiRadio' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'WifiRadio.cs') -ErrorAction Stop
    }
    return [WifiRadio]::GetState()
}

function Assert-HotspotRadio([string]$State = (Get-HotspotRadioState)) {
    # A disconnected Wi-Fi connection can still have a usable radio.
    switch ($state) {
        'SoftwareOff' { throw '电脑 Wi-Fi 开关已关闭。请关闭飞行模式，打开 Wi-Fi 后重试。不需要连接其他无线网络。' }
        'HardwareOff' { throw '无线网卡的硬件开关已关闭。请检查机身无线开关或键盘无线快捷键，再打开 Wi-Fi。' }
        'NoAdapter' { throw '系统未找到可用的无线网卡。请启用 Wi-Fi 网卡并检查驱动。' }
        'ServiceStopped' { throw 'Windows 的 WLAN AutoConfig 服务未运行。请先恢复无线网络服务。' }
        # A query can be denied while the publisher still works. Let Start decide.
        'Unknown' { return }
        'On' { return }
        default { throw '无法识别无线网卡状态，请检查 Wi-Fi 开关和驱动。' }
    }
}

function Test-HotspotWfdAdapter($Adapter) {
    if (!$Adapter -or $Adapter.HardwareInterface -eq $true) { return $false }
    # The virtual miniport component is stable across translated descriptions.
    # Match the complete component, not a substring of another device's ID.
    $wfd = '\A(?:\{[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\}\\)?vwifimp_wfd'
    if ([string]$Adapter.ComponentID -match ($wfd + '\z') -or
        [string]$Adapter.PnPDeviceID -match ($wfd + '\\[^\\\r\n]+\z')) { return $true }
    # Some drivers expose only the original English description.
    return ([string]$Adapter.InterfaceDescription -like '*Wi-Fi Direct Virtual Adapter*')
}

function Get-ActiveWfd {
    Get-NetAdapter -IncludeHidden -ErrorAction Stop |
        Where-Object { $_.Status -eq 'Up' -and (Test-HotspotWfdAdapter $_) }
}

function New-HotspotPublisher($Options) {
    $publisher = [Windows.Devices.WiFiDirect.WiFiDirectAdvertisementPublisher]::new()
    $advertisement = $publisher.Advertisement
    $advertisement.IsAutonomousGroupOwnerEnabled = $true
    $legacy = $advertisement.LegacySettings
    $legacy.IsEnabled = $true
    $legacy.Ssid = $Options.Ssid
    $credential = [Windows.Security.Credentials.PasswordCredential]::new()
    $credential.Password = $Options.Password
    $legacy.Passphrase = $credential
    return $publisher
}

function Get-HotspotWlanFailureCode([datetime]$Since, [string]$Ssid, [datetime]$Until=(Get-Date)) {
    # Only correlate a failure from the current attempt and the current SSID.
    # Never include event XML, network names, or device IDs in the log.
    if (!$Ssid) { return }
    try {
        $events = @(Get-WinEvent -FilterHashtable @{
            LogName='Microsoft-Windows-WLAN-AutoConfig/Operational'; Id=8007; StartTime=$Since; EndTime=$Until
        } -MaxEvents 8 -ErrorAction SilentlyContinue)
        foreach ($event in $events) {
            if ($event.TimeCreated -lt $Since -or $event.TimeCreated -gt $Until) { continue }
            $data = ([xml]$event.ToXml()).Event.EventData.Data
            $name = ($data | Where-Object Name -eq 'SSID').'#text'
            if (![string]::Equals($name, $Ssid, [StringComparison]::Ordinal)) { continue }
            $raw = ($data | Where-Object Name -eq 'ErrorCode').'#text'
            [uint32]$code = 0
            if ([uint32]::TryParse($raw,[ref]$code)) { return ('0x{0:X8}' -f $code) }
        }
    } catch { return }
}

function Get-HotspotWirelessFailure([string]$Code, [string]$Original) {
    switch ($Code) {
        '0x80342002' { return '启动时无线网卡处于断电状态（0x80342002）。请关闭飞行模式，打开电脑 Wi-Fi，等几秒再重试。无需连接其他 Wi-Fi。' }
        '0x80342001' { return '无线网卡正被占用（0x80342001）。请检查系统移动热点、投屏或其他无线共享程序。' }
        '0x80070005' { return 'Windows 拒绝访问无线设备（0x80070005）。请检查系统权限及无线网卡策略。' }
        default {
            if (!$Original) { $Original = '请检查 Wi-Fi 开关和无线网卡驱动。' }
            if ($Code) { return "无线热点启动失败（$Code）。$Original" }
            return "无线热点启动失败。$Original"
        }
    }
}

function Stop-HotspotPublisher($Publisher) {
    if (!$Publisher) { return }
    # Start can fail with the publisher still in Created or already Aborted.
    # Stop is asynchronous. Do not convert a completed stop into a rollback error.
    $reason = ''
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        if ($Publisher.Status -ne 'Started') { return }
        try { $Publisher.Stop() }
        catch { $reason = $_.Exception.GetBaseException().Message }
        for ($i=0; $i -lt 12; $i++) {
            if ($Publisher.Status -ne 'Started') { return }
            Start-Sleep -Milliseconds 150
        }
    }
    if ($Publisher.Status -eq 'Started') {
        if (!$reason) { $reason = '等待关闭超时' }
        throw "Wi-Fi Direct 仍在运行。$reason"
    }
}
