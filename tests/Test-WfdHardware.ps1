#requires -Version 5.1
# Explicit hardware test. No changes to the user's saved settings, services or routes.
param([switch]$Run)
$ErrorActionPreference = 'Stop'
if (!$Run) { Write-Output 'SKIP: specify -Run to briefly publish a temporary password-protected Wi-Fi network.'; return }
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw '请使用系统自带的 Windows PowerShell 5.1。' }
$win = Join-Path (Split-Path -Parent $PSScriptRoot) 'win'
. (Join-Path $win 'Common.ps1')
. (Join-Path $win 'Wireless.ps1')
Assert-HotspotRadio
if (@(Get-ActiveWfd).Count) { throw '已有活动的 Wi-Fi Direct 设备，跳过测试。' }
Add-Type -AssemblyName System.Runtime.WindowsRuntime
$null = [Windows.Devices.WiFiDirect.WiFiDirectAdvertisementPublisher, Windows.Devices.WiFiDirect, ContentType = WindowsRuntime]
$null = [Windows.Security.Credentials.PasswordCredential, Windows.Security.Credentials, ContentType = WindowsRuntime]
$options = Get-HotspotSettings -Fresh
$options.Ssid = 'AP-Test-' + [Guid]::NewGuid().ToString('N').Substring(0,8)
$publisher = New-HotspotPublisher $options
$since = Get-Date
try {
    $publisher.Start()
    $until = [DateTime]::UtcNow.AddSeconds(15)
    do {
        Start-Sleep -Milliseconds 350
        $up = @(Get-ActiveWfd)
        if ($publisher.Status -in @('Stopped','Aborted')) { break }
        if ($publisher.Status -eq 'Started' -and $up.Count -eq 1) { break }
    } while ([DateTime]::UtcNow -lt $until)
    if ($publisher.Status -ne 'Started' -or $up.Count -ne 1) { throw '未发现唯一的活动热点网卡。' }
    Write-Output 'PASS: publisher Started and one Wi-Fi Direct adapter up.'
} catch {
    $code = Get-HotspotWlanFailureCode $since $options.Ssid
    throw (Get-HotspotWirelessFailure $code $_.Exception.GetBaseException().Message)
} finally {
    Stop-HotspotPublisher $publisher
}
$until = [DateTime]::UtcNow.AddSeconds(10)
do {
    Start-Sleep -Milliseconds 400
    $remaining = @(Get-ActiveWfd).Count
} while ($remaining -gt 0 -and [DateTime]::UtcNow -lt $until)
if ($remaining -or $publisher.Status -ne 'Stopped') { throw '请检查无线网卡关闭状态。' }
Write-Output 'PASS: publisher Stopped and no Wi-Fi Direct adapter up.'
