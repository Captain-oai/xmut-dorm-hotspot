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
try {
    $config.Ssid = '测试 WiFi'
    Save-HotspotSettings $config
    $config.Dns = '192.0.2.53'
    $config.Proxy = $true
    Save-HotspotSettings $config
    if ([IO.File]::ReadAllText($path).Contains($config.Password)) { throw 'Unencrypted password in config' }
    $copy = Get-HotspotSettings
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
        if ($Name -eq 'state.json') { return [pscustomobject]@{Session=$id; Phase='Running'; Message='fixture'} }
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
        Request-HotspotStop
        if ((Read-HotspotJson 'stop.json').Session -ne $id) { throw 'Stop flag missing or incorrect' }
    } finally { $guard.Dispose() }
    Write-Output 'Settings offline checks passed (defaults, validation, DPAPI, atomic update, session guard).'
} finally {
    if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path }
}
