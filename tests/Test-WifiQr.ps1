#Requires -Version 5.1
# Independent OpenCV decoder. Synthetic examples only, in memory, no configuration or network.
param([string]$Python, [switch]$SkipDecode)
$ErrorActionPreference = 'Stop'
Add-Type -Path (Join-Path $PSScriptRoot '..\win\WifiQr.cs')
$pythonArgs = @()
if (!$Python) {
    if (Get-Command py.exe -ErrorAction SilentlyContinue) {
        $Python = 'py.exe'
        $pythonArgs = @('-3')
    } else { $Python = 'python' }
}
$decoder = @'
import base64, sys
import numpy as np
import cv2
decoder = cv2.QRCodeDetector()
count = 0
for line in sys.stdin:
    size, encoded, cells = line.strip().split()
    n = int(size)
    expected = base64.b64decode(encoded).decode('utf-8')
    bits = np.frombuffer(base64.b64decode(cells), dtype=np.uint8).reshape(n, n)
    image = np.pad(255 - bits * 255, 4, constant_values=255)
    image = np.repeat(np.repeat(image, 8, 0), 8, 1)
    text, points, straight = decoder.detectAndDecode(image)
    count += 1
    if text != expected:
        raise SystemExit('OpenCV round trip failed in synthetic case %d, %d modules' % (count, n))
if count != 6:
    raise SystemExit('Expected six matrices')
print('OpenCV %s independently decoded all %d synthetic QR codes' % (cv2.__version__, count))
'@

function New-OfflineWifiSample([string]$Ssid, [string]$Passphrase, [string]$Expected, [int]$Size) {
    $m = [WifiQr]::Encode($Ssid, $Passphrase)
    if ($m.Rank -ne 2 -or $m.GetLength(0) -ne $Size -or $m.GetLength(1) -ne $Size -or !$m[0,0]) {
        throw 'Invalid QR dimensions or border.'
    }
    $cells = [byte[]]::new($Size * $Size)
    for ($row = 0; $row -lt $Size; $row++) {
        for ($col = 0; $col -lt $Size; $col++) { $cells[$row * $Size + $col] = [byte]$m[$row,$col] }
    }
    $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Expected))
    return "$Size $payload $([Convert]::ToBase64String($cells))"
}
$cases = @(
    New-OfflineWifiSample 'Example' 'SyntheticKey1234' 'WIFI:T:WPA;S:Example;P:SyntheticKey1234;;' 37
    New-OfflineWifiSample '测试网络' 'SyntheticKey1234' 'WIFI:T:WPA;S:测试网络;P:SyntheticKey1234;;' 37
    New-OfflineWifiSample 'A;B:C\D,"' 'z;:\,"Sample' 'WIFI:T:WPA;S:A\;B\:C\\D\,\";P:z\;\:\\\,\"Sample;;' 37
    New-OfflineWifiSample (';' * 32) ('\' * 63) ('WIFI:T:WPA;S:' + ('\;' * 32) + ';P:' + ('\\' * 63) + ';;') 53
    $fullName = ('测' * 10) + 'AB'
    New-OfflineWifiSample $fullName ('A' * 63) ('WIFI:T:WPA;S:' + $fullName + ';P:' + ('A' * 63) + ';;') 53
    New-OfflineWifiSample ('X' * 25) ('Z' * 63) ('WIFI:T:WPA;S:' + ('X' * 25) + ';P:' + ('Z' * 63) + ';;') 37
)
if (!$SkipDecode) {
    $cases | & $Python @pythonArgs -B -c $decoder
    if ($LASTEXITCODE -ne 0) { throw 'QR round trip failed. Use -Python to select Python with OpenCV and NumPy.' }
} else { Write-Output 'QR matrices passed (6). Optional independent decoding skipped.' }

function Assert-WifiInputRejected([string]$Ssid, [string]$Passphrase) {
    try { $null = [WifiQr]::Encode($Ssid, $Passphrase) }
    catch [ArgumentException] { return }
    throw 'Invalid credentials were accepted.'
}
Assert-WifiInputRejected '' 'SyntheticKey1234'
Assert-WifiInputRejected ('测' * 11) 'SyntheticKey1234'
Assert-WifiInputRejected ('A' + [char]10 + 'B') 'SyntheticKey1234'
Assert-WifiInputRejected 'Sample' 'short'
Assert-WifiInputRejected 'Sample' ('Z' * 64)
Assert-WifiInputRejected 'Sample' 'invalid-测试'
Write-Output 'Wi-Fi QR input validation checks passed (6)'

