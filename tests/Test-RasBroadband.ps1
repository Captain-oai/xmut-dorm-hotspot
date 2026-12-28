# Read-only native smoke test. Do not print connection names or dial.
param([switch]$ExpectEmpty)
$ErrorActionPreference = 'Stop'
if (-not ('RasBroadband' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot '..\win\RasBroadband.cs') }

$record = [RasBroadband].GetNestedType('Connection', 'NonPublic')
$status = [RasBroadband].GetNestedType('Status', 'NonPublic')
$marshal = [Runtime.InteropServices.Marshal]
if ($marshal::SizeOf([type]$record) -ne (1380 + [IntPtr]::Size) -or
    $marshal::OffsetOf($record, 'Handle').ToInt32() -ne 4 -or
    $marshal::OffsetOf($record, 'DeviceType').ToInt32() -ne (518 + [IntPtr]::Size) -or
    $marshal::SizeOf([type]$status) -ne 608) { throw 'Unexpected RAS native layout.' }

$matchType = [RasBroadband].GetMethod('IsBroadband', [Reflection.BindingFlags]'Static,NonPublic')
foreach ($device in 'PPPoE','pppoe','vpn','Ppp','modem','WAN Miniport (PPPOE)','') {
    if ($matchType.Invoke($null, @($device)) -ne ($device -eq 'PPPoE')) { throw 'RAS device filter failed.' }
}

$names = [RasBroadband]::GetNames()
if ($names -isnot [string[]]) { throw 'Expected a string array from RAS.' }
if ($ExpectEmpty -and $names.Length) { throw 'Unexpected active PPPoE session.' }
foreach ($name in $names) {
    if ([string]::IsNullOrWhiteSpace($name)) { throw 'Unexpected blank session name.' }
}
Write-Output "RAS read-only query passed. Active PPPoE count: $($names.Length)."
