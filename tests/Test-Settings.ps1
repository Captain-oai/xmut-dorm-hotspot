#requires -Version 5.1
# No project configuration or credentials are read. Use an isolated, throwaway profile.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\win\Common.ps1')
$script:AppHome = Join-Path ([IO.Path]::GetTempPath()) ('hotspot-settings-' + [Guid]::NewGuid().ToString('N'))
$script:AppMutex = 'Local\Hotspot-Test-' + [Guid]::NewGuid().ToString('N')
$path = Join-Path $script:AppHome 'config.json'
$config = Get-HotspotSettings
if ($config.Password.Length -ne 20 -or $config.Proxy -or $config.DnsRelay -or $config.PauseIcs -or !$config.Reconnect) { throw 'Unsafe defaults' }
$invalid = Get-HotspotSettings -Fresh
$invalid.Ssid = '网络名称超过三十二个字节就要报错'
$failed = $false
try { Assert-HotspotSettings $invalid } catch { $failed=$true }
if (!$failed) { throw 'SSID byte limit' }
$invalid = Get-HotspotSettings -Fresh
$invalid.Password = 'short'
$failed = $false
try { Assert-HotspotSettings $invalid } catch { $failed=$true }
if (!$failed) { throw 'Short passphrase accepted' }
$failed = $false
try { Get-HotspotSettings -RequireSaved } catch { $failed = $true }
if (!$failed) { throw 'Generated a replacement key for an existing host' }
$startTime = [datetime]::UtcNow
$token = [guid]::NewGuid().ToString('N')
Assert-HotspotStartupWindow $token $startTime $startTime.AddSeconds(24)
foreach ($age in -1,25,60) {
    $failed=$false
    try { Assert-HotspotStartupWindow $token $startTime $startTime.AddSeconds($age) } catch { $failed=$true }
    if (!$failed) { throw 'Expired or invalid initial start time accepted' }
}
# Delay the very first state write in the real host startup sequence.
# Isolate only the status/config block, never the administrator entry point.
& {
    $code = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\win\Activate-Hotspot.ps1'))
    $start = $code.IndexOf('    Assert-HotspotStartupWindow $RequestId $createdUtc')
    $end = $code.IndexOf('    $machineLock = Enter-HotspotMachineLock')
    if ($start -lt 0 -or $end -le $start) { throw 'Startup preamble missing' }
    $entry = [scriptblock]::Create($code.Substring($start,$end-$start))
    foreach ($cmd in $entry.Ast.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst]},$true)) {
        if ($cmd.GetCommandName() -notin 'Assert-HotspotStartupWindow','Set-HostStatus','Test-Path','Join-Path','Get-HotspotSettings') {
            throw 'Unexpected startup operation'
        }
    }
    function Get-HotspotSettings { throw 'Late request reached config' }
    function Set-HostStatus($Phase,$Message) {
        if ($Phase -ne 'Starting') { throw 'Unknown first status' }
        $script:published++
        $script:createdUtc = [datetime]::UtcNow.AddSeconds(-26)
    }
    $RequestId = $token
    foreach ($RecoverOnly in $false,$true) {
        $script:createdUtc=[datetime]::UtcNow
        $script:published=0
        $rejected=$false
        try { & $entry } catch { $rejected=$_.Exception.Message -like '*超时*' }
        if (!$rejected -or $script:published -ne 1) { throw 'Late first status was allowed to proceed' }
    }
}
try {
    $config.Ssid = '测试 WiFi'
    Save-HotspotSettings $config
    $generation = (Get-HotspotSettings -RequireSaved).ConfigId
    if ($generation -cnotmatch '\A[0-9a-f]{64}\z' -or $generation -cne (Get-HotspotSettings).ConfigId) { throw 'Invalid config identity' }
    $config.Dns = '192.0.2.53'
    $config.Proxy = $true
    Save-HotspotSettings $config
    if ([IO.File]::ReadAllText($path).Contains($config.Password)) { throw 'Unencrypted password in config' }
    $copy = Get-HotspotSettings
    if ($copy.ConfigId -ceq $generation) { throw 'Replaced configuration re-used identity' }
    if ($copy.Ssid -ne $config.Ssid -or $copy.Password -cne $config.Password -or !$copy.Proxy -or $copy.Dns -ne $config.Dns) { throw 'Settings round trip failed' }
    # A reader can hold the target open without sharing delete permission.
    # Force Replace to fail, then check for a preserved target and no temp file.
    $reader = [IO.File]::Open($path, 'Open', 'Read', 'Read')
    $failed = $false
    try { Write-HotspotJson 'config.json' @{Test='blocked'} }
    catch [IO.IOException] { $failed = $true }
    finally { $reader.Dispose() }
    if (!$failed -or (Get-HotspotSettings).Password -cne $config.Password -or
        @(Get-ChildItem -LiteralPath $script:AppHome -Filter '*.tmp').Count) { throw 'Failed replace leaked state' }
    $id = [Guid]::NewGuid().ToString('N')
    function Read-HotspotJson([string]$Name) {
        if ($Name -eq 'state.json') {
            if ($script:recovering) { return [pscustomobject]@{Session=$id; Phase='Starting'; RecoverOnly=$true} }
            return [pscustomobject]@{Session=$id; Phase='Running'; Message='fixture'}
        }
        if ($Name -eq 'stop.json') { return $script:request }
    }
    function Write-HotspotJson([string]$Name, $Value) {
        if ($Name -ne 'stop.json') { throw 'Unexpected write' }
        $script:request = $Value
    }
    if ((Get-HotspotSession).Phase -ne 'Error') { throw 'Stale state accepted' }
    $guard = [Threading.Mutex]::new($false, $script:AppMutex)
    try {
        if ((Get-HotspotSession).Phase -ne 'Running') { throw 'Running session missed' }
        $badTarget = $false
        try { Request-HotspotStop -ExpectedSession ([Guid]::NewGuid().ToString('N')) } catch { $badTarget=$true }
        if (!$badTarget -or $script:request) { throw 'Stop forwarded to a different host' }
        foreach ($missing in $null,'','broken') {
            $badTarget = $false
            try { Request-HotspotStop -ExpectedSession $missing } catch { $badTarget=$true }
            if (!$badTarget -or $script:request) { throw 'Stop accepted missing or malformed session' }
        }
        $script:recovering = $true
        $refused = $false
        try { Request-HotspotStop -ExpectedSession $id } catch { $refused = $_.Exception.Message -like '*等待恢复*' }
        if (!$refused -or $script:request) { throw 'Recovery accepted a stop request' }
        $script:recovering = $false
        Request-HotspotStop -ExpectedSession $id
        if ((Read-HotspotJson 'stop.json').Session -ne $id) { throw 'Stop flag missing or incorrect' }
    } finally { $guard.Dispose() }
    $security = New-Object Security.AccessControl.MutexSecurity
    $security.AddAccessRule([Security.AccessControl.MutexAccessRule]::new(
        [Security.Principal.WindowsIdentity]::GetCurrent().User,'Synchronize','Allow'))
    $created = $false
    $readOnly = [Threading.Mutex]::new($false,$script:AppMutex,[ref]$created,$security)
    try {
        if (!$created -or (Get-HotspotHostPresence) -ne 'Present') { throw 'Observation required modify access' }
    } finally { $readOnly.Dispose() }
    Write-Output 'Settings offline checks passed (defaults, validation, DPAPI, atomic update, session guard).'
} finally {
    if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path }
}
