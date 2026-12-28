#Requires -Version 5.1
# Only import the functions being tested. Never load the host entry point,
# query event logs or adapters, or read/write the user's session files.
$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..\win'

function Assert-WirelessTest($Condition, [string]$Reason) {
    if (!$Condition) { throw "Wireless test failed: $Reason" }
}

function Assert-WirelessError([scriptblock]$Action, [string]$Pattern) {
    try { & $Action } catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw }
        return
    }
    throw "Expected exception matching $Pattern"
}

function Get-TestFunction([string]$FileName, [string]$FunctionName) {
    $tokens = $null
    $errors = $null
    $tree = [Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $root $FileName), [ref]$tokens, [ref]$errors)
    $fn = $tree.Find({param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $FunctionName
    }, $false)
    if ($errors.Count -or !$fn) { throw "Cannot load $FunctionName from $FileName" }
    [scriptblock]::Create($fn.Extent.Text)
}

. (Get-TestFunction 'Wireless.ps1' 'Assert-HotspotRadio')
. (Get-TestFunction 'Wireless.ps1' 'Get-HotspotWlanFailureCode')
. (Get-TestFunction 'Activate-Hotspot.ps1' 'Wait-HotspotIcsApproval')
. (Get-TestFunction 'Common.ps1' 'Send-HotspotIcsApproval')

. (Get-TestFunction 'Wireless.ps1' 'Test-HotspotWfdAdapter')
. (Get-TestFunction 'Wireless.ps1' 'Get-ActiveWfd')

function Get-NetAdapter {
    param([switch]$IncludeHidden, $ErrorAction)
    if (!$IncludeHidden -or $ErrorAction -ne 'Stop') { throw 'Expected a complete adapter snapshot' }
    $script:cards
}
$bus = [guid]::NewGuid().ToString('B')
$chinese = [pscustomobject]@{
    ifIndex=10; Status='Disconnected'; InterfaceDescription='示例厂商 无线虚拟网卡'
    HardwareInterface=$false; ComponentID="$bus\vwifimp_wfd"
}
$french = [pscustomobject]@{
    ifIndex=11; Status='Up'; InterfaceDescription='Carte virtuelle sans fil'
    HardwareInterface=$false; PnPDeviceID="$bus\VWIFIMP_WFD\5&1234&0&04"
}
$english = [pscustomobject]@{ifIndex=12; Status='Down'; InterfaceDescription='Microsoft Wi-Fi Direct Virtual Adapter #2'}
foreach ($card in @($chinese, $french, $english, [pscustomobject]@{ComponentID='vwifimp_wfd'})) {
    $identified = Test-HotspotWfdAdapter $card
    Assert-WirelessTest ($identified -is [bool] -and $identified) 'identify Wi-Fi Direct independently of link status or locale'
}
$script:cards = @(
    [pscustomobject]@{Status='Up'; HardwareInterface=$true; InterfaceDescription='Wi-Fi Direct Virtual Adapter'; ComponentID="$bus\vwifimp_wfd"}
    [pscustomobject]@{Status='Up'; HardwareInterface=$true; InterfaceDescription='Wireless Wi-Fi 7'}
    [pscustomobject]@{Status='Up'; InterfaceDescription='Virtual Ethernet Adapter'; ComponentID='vms_mp'}
    [pscustomobject]@{Status='Up'; InterfaceDescription='Wi-Fi Direct'; ComponentID="$bus\vwifimp"}
    [pscustomobject]@{Status='Up'; Name='Wi-Fi Direct Virtual Adapter'; ComponentID="$bus\vwifimp_wfd_extra"}
    [pscustomobject]@{Status='Up'; ComponentID="other_vwifimp_wfd"; PnPDeviceID="$bus\vwifimp_wfd_other\1"}
    [pscustomobject]@{Status='Up'; PnPDeviceID='PCI\wifi\vwifimp_wfd'}
    [pscustomobject]@{Status='Up'; PnPDeviceID="$bus\vwifimp_wfd\"}
)
Assert-WirelessTest (!(Test-HotspotWfdAdapter $null)) 'missing adapter'
Assert-WirelessTest (@(Get-ActiveWfd).Count -eq 0) 'ignore physical, unrelated virtual and partial device matches'
$script:cards += $chinese, $french, $english
$active = @(Get-ActiveWfd)
Assert-WirelessTest ($active.Count -eq 1 -and $active[0].ifIndex -eq 11) 'only the active virtual Wi-Fi Direct interface'
$chinese.Status = 'Up'
$active = @(Get-ActiveWfd)
Assert-WirelessTest ($active.Count -eq 2 -and 10 -in $active.ifIndex -and 11 -in $active.ifIndex) 'surface every active adapter so ambiguous ownership can be rejected'

function Get-HotspotRadioState { $script:radio }
foreach ($script:radio in 'On', 'Unknown') {
    Assert-WirelessTest (@(Assert-HotspotRadio).Count -eq 0) 'usable or undetermined radio does not block startup'
}
foreach ($case in @(
    @('SoftwareOff','Wi-Fi 开关'), @('HardwareOff','硬件开关'), @('NoAdapter','无线网卡'),
    @('ServiceStopped','WLAN AutoConfig'), @('BadStatus','无法识别')
)) {
    $script:radio = $case[0]
    Assert-WirelessError { Assert-HotspotRadio } $case[1]
}

function New-TestEvent([datetime]$At, [string]$Network, [string]$ErrorCode) {
    $escaped = [Security.SecurityElement]::Escape($Network)
    $xml = '<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><EventData>' +
        '<Data Name="SSID">' + $escaped + '</Data><Data Name="ErrorCode">' + $ErrorCode + '</Data></EventData></Event>'
    $entry = [pscustomobject]@{TimeCreated=$At; XmlText=$xml}
    $entry | Add-Member -MemberType ScriptMethod -Name ToXml -Value { $this.XmlText }
    return $entry
}

function Get-WinEvent {
    param($FilterHashtable, $MaxEvents, $ErrorAction)
    $script:query = $FilterHashtable
    if ($script:denied) { throw 'Simulated event access denial.' }
    # Return out-of-window records too, to verify the in-process timestamp check.
    $script:events
}

$from = [datetime]'2025-02-03T10:00:00'
$to = $from.AddSeconds(12)
$middle = $from.AddSeconds(4)
$ssid = 'Test & 示例'
$code = [Convert]::ToUInt32('80342002', 16).ToString()
$script:events = @(
    (New-TestEvent $to.AddMilliseconds(1) $ssid '1')
    (New-TestEvent $middle 'test & 示例' '2')
    (New-TestEvent $middle 'Test & 示例 2' '3')
    (New-TestEvent $from.AddMilliseconds(-1) $ssid '4')
    (New-TestEvent $middle $ssid 'bad-value')
)
Assert-WirelessTest (!(Get-HotspotWlanFailureCode $from $ssid $to)) 'ignore unrelated SSIDs, malformed codes and events outside the time window'
Assert-WirelessTest ($script:query.Id -eq 8007 -and $script:query.LogName -eq 'Microsoft-Windows-WLAN-AutoConfig/Operational') 'query only the WLAN failure event'
Assert-WirelessTest ($script:query.StartTime -eq $from -and $script:query.EndTime -eq $to) 'bound the native event query on both ends'
$script:events += New-TestEvent $middle $ssid $code
Assert-WirelessTest ((Get-HotspotWlanFailureCode $from $ssid $to) -ceq '0x80342002') 'decode unsigned error code for an exact SSID'
Assert-WirelessTest (!(Get-HotspotWlanFailureCode $from '' $to)) 'blank SSID must not match'
$script:denied = $true
Assert-WirelessTest (!(Get-HotspotWlanFailureCode $from $ssid $to)) 'event access failure must not hide original error'
$script:denied = $false

function Get-HotspotSession { $script:state }
function Write-HotspotJson($Name, $Value) {
    if ($Name -ne 'allow-ics.json') { throw 'Unexpected file write.' }
    $script:messages += $Value
}
function Set-HostStatus($Phase, $Message) {
    $script:state = [pscustomobject]@{Phase=$Phase; Session=$script:Session; Challenge=$script:IcsChallenge}
    if ($script:mode -eq 'Timeout' -and $Phase -eq 'IcsConsent') {
        # Expire only the in-memory caller's deadline without waiting 60s or changing the system clock.
        Set-Variable -Scope 1 -Name limit -Value ([DateTime]::MinValue)
    }
}
function Test-HostStop { $script:cancel }
function Start-Sleep($Milliseconds) {
    # A rejected reply must not reach the uplink check. End that wait after one poll.
    $script:polls++
    if ($script:polls -gt 1) { throw 'Unexpected extra wait.' }
    $script:cancel = $true
}
function Get-HotspotUplink([string]$Alias) {
    if ($Alias -cne $script:link.Name) { throw 'Unexpected uplink.' }
    $script:rechecks++
    if ($script:mode -eq 'CancelAfterReply') { $script:cancel = $true }
    return $script:current
}
function Read-HotspotJson($Name) {
    if ($Name -eq 'state.json') { return $script:state }
    if ($Name -ne 'allow-ics.json') { throw 'Unexpected file read.' }
    $script:reads++
    switch ($script:mode) {
        'OldReply' { return $script:oldReply }
        'WrongSession' { return @{Session=$script:other; Challenge=$script:IcsChallenge} }
        'WrongChallenge' { return @{Session=$script:Session; Challenge=$script:other} }
        'Missing' { return $null }
        default {
            $null = Send-HotspotIcsApproval $script:Session $script:IcsChallenge
            return $script:messages[-1]
        }
    }
}

$script:Session = [guid]::NewGuid().ToString('N')
$script:other = [guid]::NewGuid().ToString('N')
$script:link = [pscustomobject]@{Name='Example'; Index=42; Address='192.0.2.10'}
foreach ($script:mode in 'Valid','OldReply','WrongSession','WrongChallenge','Missing','Cancelled','CancelAfterReply','NewIndex','NewAddress') {
    $script:cancel = $script:mode -eq 'Cancelled'
    $script:messages = @()
    $script:rechecks = $script:polls = $script:reads = 0
    $script:current = $script:link.PSObject.Copy()
    if ($script:mode -eq 'NewIndex') { $script:current.Index++ }
    if ($script:mode -eq 'NewAddress') { $script:current.Address = '192.0.2.11' }
    if ($script:mode -in 'NewIndex','NewAddress') {
        Assert-WirelessError { Wait-HotspotIcsApproval $script:link } '宽带已变化'
        Assert-WirelessTest ($script:rechecks -eq 1) 'recheck the original uplink before acting on approval'
    } else {
        $result = Wait-HotspotIcsApproval $script:link
        Assert-WirelessTest ($result -is [bool] -and $result -eq ($script:mode -eq 'Valid')) "consent result in $script:mode"
        switch ($script:mode) {
            'Valid' {
                Assert-WirelessTest ($script:messages.Count -eq 1 -and $script:rechecks -eq 1 -and $script:state.Phase -eq 'Starting') 'approval round trip'
                $script:oldReply = $script:messages[0]
                Assert-WirelessTest ($script:oldReply.Session -ceq $script:Session -and $script:oldReply.Challenge -cmatch '^[0-9a-f]{32}$') 'session-bound challenge'
            }
            'Cancelled' { Assert-WirelessTest (!$script:reads -and !$script:rechecks) 'cancelled before reading a reply' }
            'CancelAfterReply' { Assert-WirelessTest ($script:rechecks -eq 1 -and !$script:polls) 'cancellation while confirming uplink' }
            default { Assert-WirelessTest ($script:polls -eq 1 -and !$script:rechecks) 'stale and missing replies never authorize a pause' }
        }
    }
    Assert-WirelessTest ($null -eq $script:IcsChallenge) "challenge cleared in $script:mode"
}

# Only the current approval dialog can answer the host.
$script:mode = 'Timeout'
$script:cancel = $false
$script:reads = $script:rechecks = 0
Assert-WirelessError { Wait-HotspotIcsApproval $script:link } '等待确认超时'
Assert-WirelessTest (!$script:IcsChallenge -and !$script:reads -and !$script:rechecks) 'timeout cannot consume a late reply'
foreach ($mismatch in 'Phase','Session','Challenge','Missing') {
    $script:messages = @()
    $script:state = [pscustomobject]@{Phase='IcsConsent'; Session=$script:Session; Challenge=$script:oldReply.Challenge}
    if ($mismatch -eq 'Missing') { $script:state = $null } else { $script:state.$mismatch = $script:other }
    Assert-WirelessError { Send-HotspotIcsApproval $script:Session $script:oldReply.Challenge } '已失效'
    Assert-WirelessTest (!$script:messages.Count) "ignore mismatched approval $mismatch"
}
foreach ($field in 'Session','Challenge') {
    $script:state = [pscustomobject]@{Phase='IcsConsent'; Session=$script:Session; Challenge=$script:oldReply.Challenge}
    $script:state.$field += [Environment]::NewLine
    Assert-WirelessError { Send-HotspotIcsApproval $script:state.Session $script:state.Challenge } '已失效'
    Assert-WirelessTest (!$script:messages.Count) "reject malformed $field even if the supplied values match"
}
Write-Output 'Wireless offline checks passed (Wi-Fi Direct identification, radio, event correlation, approval, cancellation and uplink changes).'
