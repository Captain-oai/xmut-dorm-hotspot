# Read-only. The synthetic tests use ordinary buffers and never invoke WLAN.
#Requires -Version 5.1
param([switch]$Offline)
$ErrorActionPreference = 'Stop'
if (-not ('WifiRadio' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot '..\win\WifiRadio.cs') }
$flags = [Reflection.BindingFlags]'NonPublic,Static'
$parse = [WifiRadio].GetMethod('ReadRadio', $flags)
$merge = [WifiRadio].GetMethod('Merge', $flags)
$failure = [WifiRadio].GetMethod('Failure', $flags)

function Assert-RadioBuffer([int[]]$Words, [string]$Expected) {
    $bytes = [int]($Words.Length * 4)
    $data = [Runtime.InteropServices.Marshal]::AllocHGlobal($bytes)
    try {
        [Runtime.InteropServices.Marshal]::Copy($Words, 0, $data, $Words.Length)
        $actual = $parse.Invoke($null, @($data, $bytes))
        if ($actual -ne $Expected) { throw "Expected $Expected, received $actual." }
    } finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($data) }
}

# First DWORD counts PHYs. Each following triplet is index, software, hardware.
Assert-RadioBuffer @(1, 0,1,1) 'On'
Assert-RadioBuffer @(1, 0,2,1) 'SoftwareOff'
Assert-RadioBuffer @(1, 0,1,2) 'HardwareOff'
Assert-RadioBuffer @(1, 0,2,2) 'HardwareOff'
Assert-RadioBuffer @(1, 0,0,1) 'Unknown'
Assert-RadioBuffer @(1, 0,1,0) 'Unknown'
Assert-RadioBuffer @(2, 0,2,1, 1,1,1) 'On'
Assert-RadioBuffer @(2, 0,2,1, 1,0,1) 'Unknown'
Assert-RadioBuffer @(2, 0,1,2, 1,2,1) 'SoftwareOff'
Assert-RadioBuffer @(2, 0,2,2, 1,1,2) 'HardwareOff'
Assert-RadioBuffer @(0) 'Unknown'
Assert-RadioBuffer @(2, 0,1,1) 'Unknown'
Assert-RadioBuffer @(65) 'Unknown'

foreach ($pair in @(
    @('HardwareOff','On','On'),
    @('SoftwareOff','Unknown','Unknown'),
    @('HardwareOff','SoftwareOff','SoftwareOff'),
    @('Unknown','On','On')
)) {
    foreach ($order in @(@(0,1),@(1,0))) {
        $result = $merge.Invoke($null, @($pair[$order[0]],$pair[$order[1]]))
        if ($result -ne $pair[2]) { throw 'Inconsistent adapter aggregation.' }
    }
}
if ($failure.Invoke($null, @(5)) -ne 'Unknown' -or
    $failure.Invoke($null, @(1058)) -ne 'ServiceStopped' -or
    $failure.Invoke($null, @(1062)) -ne 'ServiceStopped') { throw 'Incorrect service or permission status.' }
Write-Output 'Wi-Fi radio offline checks passed.'
if (!$Offline) {
    $state = [WifiRadio]::GetState()
    if ($state -isnot [string] -or $state -cnotin @('On','SoftwareOff','HardwareOff','NoAdapter','ServiceStopped','Unknown')) {
        throw 'Unexpected native radio result.'
    }
    Write-Output "Wi-Fi radio read-only status: $state"
}
