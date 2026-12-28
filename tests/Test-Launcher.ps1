#requires -Version 5.1
# Isolated window doubles and local kernel objects. No application settings, UI or admin host.
param([ValidatePattern('\ALocal\\PPPoEHotspot-Test-[0-9a-f]{32}\z')][string]$Probe)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'win/PanelInstance.ps1')
if ($Probe) {
    if (Enter-HotspotPanel $Probe) { throw 'Second process did not see the gate' }
    return
}
$name = 'Local\PPPoEHotspot-Test-' + [Guid]::NewGuid().ToString('N')
$gate = Enter-HotspotPanel $name
if (!$gate) { throw 'First launch did not acquire the panel gate' }
try {
    $panel = [pscustomobject]@{WindowState='Minimized'; Count=0}
    $dialog = [pscustomobject]@{WindowState='Normal'; Count=0}
    foreach ($item in $panel,$dialog) {
        $item | Add-Member -MemberType ScriptMethod -Name Activate -Value { $this.Count++; return $true }
    }
    Show-RequestedHotspotPanel $gate $panel $null
    if ($panel.Count) { throw 'Unrequested activation' }
    for ($i=0; $i -lt 5; $i++) {
        if (Enter-HotspotPanel $name) { throw 'Duplicate startup passed the gate' }
    }
    Show-RequestedHotspotPanel $gate $panel $null
    Show-RequestedHotspotPanel $gate $panel $null
    if ($panel.Count -ne 1 -or $panel.WindowState -ne 'Normal') { throw 'Restore/activation failed' }
    if (Enter-HotspotPanel $name) { throw 'Duplicate modal panel' }
    Show-RequestedHotspotPanel $gate $panel $dialog
    if ($dialog.Count -ne 1 -or $panel.Count -ne 1) { throw 'Modal activation failed' }
    & (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -NoLogo -NoProfile -NonInteractive -STA -ExecutionPolicy Bypass -File $PSCommandPath -Probe $name
    if ($LASTEXITCODE -ne 0 -or !$gate.WaitOne(0)) { throw 'Cross-process activation failed' }
} finally { $gate.Dispose() }
$reopened = Enter-HotspotPanel $name
if (!$reopened) { throw 'Reopening after panel exit failed' }
$reopened.Dispose()

$readyName = 'Local\XMUT-hotspot-ready-' + [Guid]::NewGuid().ToString('N')
$ready = [Threading.EventWaitHandle]::new($false, 'AutoReset', $readyName)
try {
    Confirm-HotspotPanel $name
    if ($ready.WaitOne(0)) { throw 'Unexpected readiness signal' }
    Confirm-HotspotPanel $readyName
    if (!$ready.WaitOne(0)) { throw 'Launcher did not receive readiness signal' }
} finally { $ready.Dispose() }
Confirm-HotspotPanel $readyName

$launcher = [IO.File]::ReadAllText((Join-Path $root 'win/Launcher.cs'))
if ($launcher -match 'MainWindowTitle|GetProcessesByName|RunAs' -or $launcher -notmatch '-LauncherReady') {
    throw 'Launcher must delegate to the non-elevated panel without title matching'
}
foreach ($entry in 'Hotspot.cmd','win/Hotspot.cmd') {
    $cmd = [IO.File]::ReadAllText((Join-Path $root $entry))
    if ($cmd -notmatch 'Hotspot\.ps1' -or $cmd -notmatch 'if errorlevel 1' -or $cmd -match 'RunAs|-WindowStyle Hidden') {
        throw "Invalid fallback entry: $entry"
    }
}
Write-Output 'Launcher checks passed (single panel, activation, release, readiness and CMD fallback).'
