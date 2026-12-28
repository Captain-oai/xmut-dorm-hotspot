# Shared by the user interface and the elevated host. Dot-sourcing has no side effects.
$script:AppHome = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'PPPoE-Hotspot'
$script:AppSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$script:AppMutex = 'Global\PPPoEHotspot-' + $script:AppSid
$script:BinDir = $PSScriptRoot

function New-HotspotPassword {
    # Alphabet has 32 symbols. Generate 20 characters without modulo bias.
    $alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'
    $bytes = New-Object byte[] 20
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return -join ($bytes | ForEach-Object { $alphabet[$_ -band 31] })
}

function Write-HotspotJson([string]$Name, $Value) {
    [void][IO.Directory]::CreateDirectory($script:AppHome)
    $dest = Join-Path $script:AppHome $Name
    $temp = $dest + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    $json = ConvertTo-Json -InputObject $Value -Depth 4 -Compress
    $stream = [IO.File]::Open($temp, 'CreateNew', 'Write', 'None')
    $published = $false
    try {
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes([char]0xFEFF + $json)
            $stream.Write($bytes, 0, $bytes.Length)
        } finally { $stream.Dispose() }
        for ($attempt = 0; $attempt -lt 4; $attempt++) {
            try {
                if ([IO.File]::Exists($dest)) {
                    [IO.File]::Replace($temp, $dest, [System.Management.Automation.Language.NullString]::Value)
                } else { [IO.File]::Move($temp, $dest) }
                $published = $true
                return
            } catch [IO.IOException] {
                if ($attempt -eq 3) { throw }
                Start-Sleep -Milliseconds 80
            }
        }
    } finally {
        if (!$published) {
            try { [IO.File]::Delete($temp) } catch { Write-Warning '本次临时状态文件未能清理。' }
        }
    }
}

function Read-HotspotJson([string]$Name) {
    $path = Join-Path $script:AppHome $Name
    if (![IO.File]::Exists($path)) { return $null }
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        try { return ([IO.File]::ReadAllText($path) | ConvertFrom-Json -ErrorAction Stop) }
        catch { if ($attempt -eq 2) { throw }; Start-Sleep -Milliseconds 60 }
    }
}

function Test-UsableDns([string]$Address) {
    $ip = $null
    if ($Address -notmatch '^\d{1,3}(\.\d{1,3}){3}$' -or ![Net.IPAddress]::TryParse($Address,[ref]$ip)) { return $false }
    if ($ip.ToString() -ne $Address -or $Address -match '^(0\.|127\.|169\.254\.|192\.168\.137\.)') { return $false }
    return $ip.GetAddressBytes()[0] -lt 224
}

function Assert-HotspotSettings($Settings) {
    $ssid = [string]$Settings.Ssid
    if ([string]::IsNullOrWhiteSpace($ssid) -or $ssid.Trim() -ne $ssid -or $ssid -match '[\x00-\x1f\x7f]' -or [Text.Encoding]::UTF8.GetByteCount($ssid) -gt 32) {
        throw '热点名不能为空、首尾不能有空格，最长 32 字节（约 10 个汉字）。'
    }
    if ([string]$Settings.Password -cnotmatch '^[!-~]{12,63}$') {
        throw '请使用 12 至 63 位半角字母、数字或符号，不能包含空格。'
    }
    if ($Settings.Dns -and !(Test-UsableDns $Settings.Dns)) { throw '请填写一个有效的 IPv4 DNS 地址，或留空使用宽带下发的 DNS。' }
    if ([string]$Settings.Uplink -match '[\x00-\x1f]' -or ([string]$Settings.Uplink).Length -gt 256) { throw '宽带连接名称无效。' }
    foreach ($field in 'DnsRelay','Proxy','PauseIcs','Reconnect') {
        if ($Settings.$field -isnot [bool]) { throw '设置文件格式无效，请重新保存。' }
    }
}

function Get-HotspotSettings([switch]$Fresh) {
    $saved = if (!$Fresh) { Read-HotspotJson 'config.json' }
    if (!$saved) {
        return [pscustomobject]@{Ssid='Campus-' + (New-HotspotPassword).Substring(0,4); Password=(New-HotspotPassword)
            Uplink=''; Dns=''; DnsRelay=$false; Proxy=$false; PauseIcs=$false; Reconnect=$true}
    }
    try {
        $secure = ConvertTo-SecureString -String $saved.Secret -ErrorAction Stop
        try { $plain = [Net.NetworkCredential]::new('', $secure).Password } finally { $secure.Dispose() }
    } catch { throw '此账户无法解密热点密码。请在主界面生成新密码并重新保存。' }
    $settings = [pscustomobject]@{Ssid=$saved.Ssid; Password=$plain; Uplink=$saved.Uplink; Dns=$saved.Dns
        DnsRelay=$saved.DnsRelay; Proxy=$saved.Proxy; PauseIcs=$saved.PauseIcs; Reconnect=$saved.Reconnect}
    Assert-HotspotSettings $settings
    return $settings
}

function Save-HotspotSettings($Settings) {
    Assert-HotspotSettings $Settings
    $secure = ConvertTo-SecureString -String $Settings.Password -AsPlainText -Force
    try { $secret = ConvertFrom-SecureString -SecureString $secure } finally { $secure.Dispose() }
    Write-HotspotJson 'config.json' ([ordered]@{Version=1; Ssid=$Settings.Ssid; Secret=$secret; Uplink=$Settings.Uplink
        Dns=$Settings.Dns; DnsRelay=$Settings.DnsRelay; Proxy=$Settings.Proxy; PauseIcs=$Settings.PauseIcs; Reconnect=$Settings.Reconnect})
}

function Get-HotspotSession {
    $state = Read-HotspotJson 'state.json'
    if (!$state) { return $null }
    $live = $false
    $lock = $null
    try { $lock = [Threading.Mutex]::OpenExisting($script:AppMutex); $live = $true }
    catch [UnauthorizedAccessException] { $live = $true }
    catch [Threading.WaitHandleCannotBeOpenedException] { $live = $false }
    finally { if ($lock) { $lock.Dispose() } }
    if (!$live -and $state.Phase -notin @('Stopped','Error')) {
        $state.Phase = 'Error'
        $state.Message = '上次运行意外退出，请先检查网络状态和日志。'
    }
    return $state
}

function Request-HotspotStop {
    $state = Get-HotspotSession
    if ($state -and $state.Phase -notin @('Stopped','Error') -and $state.Session -match '^[a-f0-9]{32}$') {
        Write-HotspotJson 'stop.json' @{Session=$state.Session}
    }
}

function Send-HotspotIcsApproval([string]$Session,[string]$Challenge) {
    $state = Get-HotspotSession
    if ($Session -cnotmatch '\A[a-f0-9]{32}\z' -or $Challenge -cnotmatch '\A[a-f0-9]{32}\z' -or
        $state.Phase -ne 'IcsConsent' -or $state.Session -cne $Session -or $state.Challenge -cne $Challenge) {
        throw '本次确认已失效，请按当前提示操作。'
    }
    Write-HotspotJson 'allow-ics.json' @{Session=$Session; Challenge=$Challenge}
}

function Start-HotspotHost([switch]$UiConsent) {
    $file = Join-Path $script:BinDir 'Activate-Hotspot.ps1'
    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arg = '-NoLogo -NoProfile -NonInteractive -STA -ExecutionPolicy Bypass -File "' + $file + '" -OwnerSid ' + $script:AppSid
    if ($UiConsent) { $arg += ' -UiConsent' }
    Start-Process -FilePath $exe -ArgumentList $arg -Verb RunAs -WindowStyle Hidden -ErrorAction Stop
}
