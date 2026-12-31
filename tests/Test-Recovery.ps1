#requires -Version 5.1
# No registry or network mutations. All storage and networking are in-memory doubles.
$ErrorActionPreference = 'Stop'
$win = Join-Path (Split-Path -Parent $PSScriptRoot) 'win'
. (Join-Path $win 'NetworkState.ps1')
. (Join-Path $win 'Recovery.ps1')

$script:passed = 0
function Assert-Case($Success, [string]$Description) {
    if (!$Success) { throw "Test failed: $Description" }
    $script:passed++
}
function Reset-Fixture {
    $script:db = @{
        Value=$null; Nats=@(); Rules=@(); Active=$false; Mappings=@(); Addresses=@()
        Removed=0; Writes=0; Read=0; RuleFail=$false; NatFail=$false; Race=''
    }
}
function Get-HotspotStoredValue { return $db.Value }
function Set-HotspotStoredValue([string]$Value) {
    if ($db.ReadOnly) { throw 'mock write failure' }
    $db.Writes++
    $db.Value = if ($Value) { $Value } else { $null }
}
function Get-NetNat {
    $db.Read++
    if ($db.Denied) { throw [UnauthorizedAccessException]::new('mock denial') }
    if ($db.Read -eq 2 -and $db.Race -eq 'replace') {
        $n = $db.Nats[0].PSObject.Copy()
        $n.InstanceID = 'replaced'
        $db.Nats = @($n)
    }
    $db.Nats
}
function Get-NetNatStaticMapping { $db.Mappings }
function Get-NetNatExternalAddress { $db.Addresses }
function Get-Service { throw 'unexpected service query' }
function Get-NetIPInterface {
    if (!$db.Links) { throw 'unexpected link query' }
    $db.Links
}
function Get-NetAdapter {
    if (!$db.Cards) { throw 'unexpected adapter query' }
    $db.Cards
}
function Get-HotspotUplinkGuid { throw 'unexpected uplink query' }
function Get-NetIPAddress {
    if ($db.Gateway) { $db.Gateway }
    [pscustomobject]@{IPAddress='192.0.2.13';AddressState='Preferred'}
    [pscustomobject]@{IPAddress='198.51.100.8';AddressState='Preferred'}
    [pscustomobject]@{IPAddress='203.0.113.15';AddressState='Duplicate'}
}
function Get-ActiveWfd { if ($db.Active) { 'active' } }
function Get-NetFirewallRule { $db.Rules }
function Get-HotspotRecoveryRules($Id,$Services,$Alias,$Program,$NetLuid) {
    $db.PreviewLuid = $NetLuid
    if ($db.Race -eq 'adapter') {
        $record = ConvertFrom-Json -InputObject $db.Value
        $record.NetLuid = '19984723363151873'
        $db.Value = ConvertTo-Json -InputObject $record -Depth 3 -Compress
    }
    if ($db.RuleConflict) { throw 'modified rule' }
    if ($db.Race -eq 'rename') {
        # The next read has the same full ID and instance but a different, valid name.
        $record = ConvertFrom-Json -InputObject $db.Value
        $record.Name = "DSHHotspot-$Id"
        $db.Value = ConvertTo-Json -InputObject $record -Depth 3 -Compress
    }
    $db.Rules | Where-Object { $_.Name -ceq "DSH-$Id-DHCP" }
}
function Remove-HotspotRecoveryRules($Id,$Services,$Alias,$Program,$NetLuid,$ShouldStop) {
    $db.CleanupLuid = $NetLuid
    if ($db.RuleFail) { throw 'mock rule failure' }
    if ($Services[0] -cne 'DHCP' -or $Alias -ne 'Test* adapter' -or !$Program) { throw 'invalid rule lookup' }
    $db.Removed++
    $db.Rules = @($db.Rules | Where-Object { $_.Name -cne "DSH-$Id-DHCP" })
}
function Remove-NetNat($InputObject) {
    if ($db.NatFail) { throw 'mock provider failure' }
    if ($db.Nats.Count -ne 1 -or ![object]::ReferenceEquals($InputObject,$db.Nats[0])) { throw 'wrong target' }
    $db.Removed++
    $db.Nats = @()
}
function New-InterruptedSession([switch]$IntentOnly, [switch]$BeforeReturn, [switch]$LegacyName, [switch]$LegacyShortName, [string]$NetLuid) {
    Reset-Fixture
    $state = New-HotspotNetworkState 5 9
    $state.HotspotAlias = 'Test* adapter'
    $state.HotspotGuid = '{894e88ac-a5a5-4924-9220-fa77e74f69fd}'
    $state.UpstreamAlias = 'Test PPP'
    $state.NetLuid = $NetLuid
    $state.Program = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $state.Services = @('DHCP')
    Save-HotspotRecoveryRecord $state 'Nat'
    if ($IntentOnly) { return $state }
    $db.Nats = @([pscustomobject]@{
        Name=$state.NatName; InstanceID='unique-id'; InternalIPInterfaceAddressPrefix=$state.Subnet
        ExternalIPInterfaceAddressPrefix=$null; Active=$true
    })
    if ($BeforeReturn) { return $state }
    $state.NatInstance = 'unique-id'
    Save-HotspotRecoveryRecord $state 'Ready'
    $db.Rules = @([pscustomobject]@{Name="DSH-$($state.Id)-DHCP"})
    if ($LegacyName -or $LegacyShortName) {
        if ($LegacyName) { $state.NatName = $db.Nats[0].Name = "DSHHotspot-$($state.Id)" }
        # Real v1 shape, independently of the v2 writer.
        $record = [ordered]@{
            Version=1; Id=$state.Id; Name=$state.NatName; Subnet=$state.Subnet; Instance=$state.NatInstance
            Alias=$state.HotspotAlias; Program=$state.Program; Services=@('DHCP')
        }
        if ($NetLuid) { $record.NetLuid = $NetLuid }
        $db.Value = ConvertTo-Json -InputObject $record -Depth 3 -Compress
    }
    return $state
}
function Assert-Blocked([string]$Reason) {
    $writes = $db.Writes
    $failed = $false
    try { Invoke-HotspotRecovery } catch { $failed = $true }
    Assert-Case ($failed -and !$db.Removed -and $writes -eq $db.Writes) $Reason
}

# Automatic startup must honor cancellation even after a slow lookup of
# the previous host's resources. A later standalone recovery can resume.
foreach ($limit in 0,1,2) {
    $state = New-InterruptedSession
    $raw = $db.Value
    $cancelled = $false
    try { Invoke-HotspotRecovery -ShouldStop { $db.Removed -ge $limit } }
    catch [OperationCanceledException] { $cancelled = $true }
    Assert-Case ($cancelled -and $db.Removed -eq $limit -and $db.Value -ceq $raw) "cancel recovery at change $limit"
    Assert-Case ((Invoke-HotspotRecovery -PassThru) -ceq 'Completed' -and $db.Removed -eq 2 -and !$db.Value) "resume after change $limit"
}

# The IPv4 link snapshot may omit a renamed adapter even while ActiveStore
# still exposes its gateway. An unrelated remaining link is not a clean bill.
foreach ($identity in 'Unknown','Original','NoCard','Foreign') {
    $state = New-InterruptedSession -IntentOnly
    $state.AddressAdded = $true
    Save-HotspotRecoveryRecord $state 'AddressAdded'
    $db.Links = @([pscustomobject]@{InterfaceIndex=9; InterfaceAlias='Test PPP'; Forwarding='Disabled'})
    $db.Cards = @([pscustomobject]@{InterfaceIndex=9; Name='Test PPP'; InterfaceGuid=[guid]::NewGuid()})
    $id = switch ($identity) {
        'Original' { $state.HotspotGuid }
        'Foreign' { [guid]::NewGuid() }
    }
    if ($identity -ne 'NoCard') {
        $db.Cards += [pscustomobject]@{InterfaceIndex=23; Name='Renumbered'; InterfaceGuid=$id}
    }
    $db.Gateway = [pscustomobject]@{InterfaceIndex=23; IPAddress='192.168.137.1'}
    if ($identity -ne 'Foreign') {
        $raw = $db.Value
        Assert-Case ((Get-HotspotRecoveryHint) -match '仍需检查') "preview incomplete link snapshot ($identity)"
        Assert-Blocked "retain gateway without corresponding IPv4 link ($identity)"
        Assert-Case ($db.Value -ceq $raw -and $db.Gateway.IPAddress -eq $state.Gateway) "preserve checkpoint and gateway ($identity)"
        $db.Gateway = $null
    }
    Invoke-HotspotRecovery
    Assert-Case (!$db.Value) "retire after gateway disappears or belongs to another interface ($identity)"
}

# Fixed Base32 vectors use the first ten hex digits in most-significant-bit
# order, not Guid.ToByteArray()'s little-endian field representation.
foreach ($pair in @(
    @('00000000000000000000000000000000','HSAAAAAAAA'),
    @('ffffffffffffffffffffffffffffffff','HS77777777'),
    @('80000000010000000000000000000000','HSQAAAAAAB'),
    @('00443214da634adf9f0673dac3d8bca2','HSABCDEFG2'),
    @('01234567890000000000000000000000','HSAERUKZ4J'),
    @('0123456789ffffffffffffffffffffff','HSAERUKZ4J')
)) {
    $name = Get-HotspotNatName $pair[0]
    Assert-Case ($name -is [string] -and $name -ceq $pair[1]) "known Base32 vector $($pair[0])"
}
$state = New-InterruptedSession
$record = Get-HotspotRecoveryRecord
Assert-Case ($state.Id -cmatch '\A[0-9a-f]{32}\z' -and $record.Id -ceq $state.Id) 'full hexadecimal journal ID'
Assert-Case ($state.NatName -cmatch '\AHS[A-Z2-7]{8}\z' -and $state.NatName.Length -eq 10 -and
    $state.NatName -ceq (Get-HotspotNatName $state.Id) -and $record.Name -ceq $state.NatName) 'session and journal use the derived short NAT name'
Assert-Case ($db.Rules[0].Name -ceq "DSH-$($state.Id)-DHCP") 'firewall names retain the complete session ID'

Reset-Fixture
Assert-Case (!(Get-HotspotRecoveryHint)) 'clean machine'
Invoke-HotspotRecovery
Assert-Case ((Invoke-HotspotRecovery -PassThru) -ceq 'NoRecord') 'no record is not cleanup'
Assert-Case (!$db.Writes -and !$db.Removed) 'no writes on clean start'
$db.Denied=$true
Assert-Case ((Get-HotspotRecoveryHint) -match '权限') 'unprivileged hint'
$evidence = @{}
$null = Get-HotspotRecoveryHint -Evidence $evidence
Assert-Case ($evidence.ReasonCode -ceq 'Permission' -and !$db.Writes) 'permission is not a sharing conflict'
Assert-Blocked 'denied elevated reads do not change anything'
$db.Denied=$false
foreach ($name in 'HSABCDEFG2','DSHHotspot','AnotherSharingTool','DSHHotspot-00000000000000000000000000000000') {
    $db.Nats = @([pscustomobject]@{Name=$name;InternalIPInterfaceAddressPrefix='192.168.137.0/24'})
    Assert-Blocked "no record: $name"
    $evidence = @{}
    try { $null = Get-HotspotRecoveryHint -Evidence $evidence } catch { }
    Assert-Case ($evidence.ReasonCode -ceq 'Conflict' -and !$db.Writes) "unowned NAT conflict: $name"
}
foreach ($reason in 'Recovery','Conflict','Unknown') {
    $state = New-InterruptedSession
    if ($reason -eq 'Conflict') { $db.Active = $true }
    if ($reason -eq 'Unknown') { $db.Nats[0].InstanceID = 'changed' }
    $evidence = @{}
    $writes = $db.Writes
    try { $null = Get-HotspotRecoveryHint -Evidence $evidence } catch { }
    Assert-Case ($evidence.ReasonCode -ceq $reason -and $db.Writes -eq $writes -and !$db.Removed) "read-only evidence: $reason"
}

$state = New-InterruptedSession
$outcome = Invoke-HotspotRecovery -PassThru
Assert-Case ($outcome -is [string] -and $outcome -ceq 'Completed' -and !$db.Value -and $db.Removed -eq 2) 'recovery outcome after verified cleanup'
Assert-Case ((Invoke-HotspotRecovery -PassThru) -ceq 'NoRecord' -and $db.Removed -eq 2) 'repeat does not claim another cleanup'
$state = New-InterruptedSession -LegacyName
$record = Get-HotspotRecoveryRecord
Assert-Case ($record.Name -ceq "DSHHotspot-$($state.Id)" -and $record.Id -ceq $state.Id) 'accept the previous full-length journal name'
Invoke-HotspotRecovery
Assert-Case (!$db.Nats.Count -and !$db.Value -and !$db.Rules.Count -and $db.Removed -eq 2) 'recover verified previous-release NAT and firewall rule'
$state = New-InterruptedSession -LegacyShortName -NetLuid '19984723363151872'
Assert-Case ((Get-HotspotRecoveryRecord).Version -eq 1) 'accept v1 short-name record with LUID'
Invoke-HotspotRecovery
Assert-Case (!$db.Value -and $db.Removed -eq 2 -and $db.CleanupLuid -ceq $state.NetLuid) 'recover verified v1.0.2 NAT and rules'

foreach ($legacy in $false,$true) {
    foreach ($fault in 'missing','otherId','wrongName','wrongCase','differentInstance') {
        $state = New-InterruptedSession -LegacyName:$legacy
        $record = ConvertFrom-Json -InputObject $db.Value
        # Change the first digit so that even the 40-bit derived name changes.
        $otherId = if ($state.Id[0] -eq '0') { 'f' + $state.Id.Substring(1) } else { '0' + $state.Id.Substring(1) }
        switch ($fault) {
            'otherId' { $record.Id = $otherId }
            'wrongName' {
                # Even matching NAT and journal names must correspond to the recorded ID.
                $record.Name = if ($legacy) { "DSHHotspot-$otherId" } else { Get-HotspotNatName $otherId }
                $db.Nats[0].Name = $record.Name
            }
            'wrongCase' { $record.Name = $db.Nats[0].Name = $state.NatName.ToLowerInvariant() }
            'differentInstance' { $db.Nats[0].InstanceID = 'foreign-instance' }
        }
        $db.Value = if ($fault -eq 'missing') { $null } else { ConvertTo-Json -InputObject $record -Depth 3 -Compress }
        Assert-Blocked "reject inconsistent ownership ($fault, legacy=$legacy)"
        Assert-Case ($db.Nats.Count -eq 1 -and $db.Rules.Count -eq 1) 'leave unverified resources intact'
    }
}
$state = New-InterruptedSession
$db.Race = 'rename'
Assert-Blocked 'journal changes from short to legacy name during preflight'

$state = New-InterruptedSession -NetLuid '19984723363151872'
$r = Get-HotspotRecoveryRecord
Assert-Case ($r.NetLuid -is [string] -and $r.NetLuid -ceq $state.NetLuid) 'preserve 64-bit interface ID as text'
Invoke-HotspotRecovery
Assert-Case ($db.PreviewLuid -ceq $state.NetLuid -and $db.CleanupLuid -ceq $state.NetLuid -and $db.Removed -eq 2) 'verify the recorded interface twice'
$state = New-InterruptedSession -NetLuid '19984723363151872'
$db.Race = 'adapter'
Assert-Blocked 'interface changed before removal'
foreach ($invalid in @($null,'','0','+1','001','18446744073709551616',123,@('123','45'))) {
    $state = New-InterruptedSession -NetLuid '19984723363151872'
    $r = Get-HotspotRecoveryRecord
    $r.NetLuid = $invalid
    $db.Value = ConvertTo-Json -InputObject $r -Depth 3 -Compress
    Assert-Blocked 'invalid LUID in journal'
}

$state = New-InterruptedSession
$before = $db.Writes
$hint = Get-HotspotRecoveryHint
Assert-Case ($hint -match '一键恢复' -and $hint -match '自动恢复' -and $db.Writes -eq $before -and !$db.Removed) 'read-only preview'
$db.Rules += [pscustomobject]@{Name='other-software'}
$db.Mappings = @([pscustomobject]@{NatName='other-software'})
$db.Addresses = @([pscustomobject]@{NatName='Default'})
Invoke-HotspotRecovery
Assert-Case (!$db.Nats.Count -and !$db.Value -and $db.Removed -eq 2 -and $db.Rules.Count -eq 1 -and $db.Rules[0].Name -eq 'other-software') 'recover own resources only'
Invoke-HotspotRecovery
Assert-Case ($db.Removed -eq 2) 'idempotent second start'
$state = New-InterruptedSession
$db.Addresses = @(
    [pscustomobject]@{NatName=$state.NatName;IPAddress='192.0.2.13';PortStart=51000;PortEnd=51099}
    [pscustomobject]@{NatName=$state.NatName;IPAddress='198.51.100.8';PortStart=14000;PortEnd=14127}
    [pscustomobject]@{NatName='unrelated';IPAddress='203.0.113.7';PortStart=3;PortEnd=4}
)
Invoke-HotspotRecovery
Assert-Case (!$db.Value -and !$db.Nats.Count -and $db.Removed -eq 2) 'automatic WinNAT host address pools on multiple interfaces'
foreach ($case in 'notLocal','duplicate','foreignPort','badRange','outOfRange') {
    $state = New-InterruptedSession
    $reserved = [pscustomobject]@{NatName=$state.NatName;IPAddress='192.0.2.13';PortStart=51000;PortEnd=51099}
    switch ($case) {
        'notLocal' { $reserved.IPAddress='203.0.113.9' }
        'duplicate' { $reserved.IPAddress='203.0.113.15' }
        'foreignPort' { $reserved.PortEnd=$reserved.PortStart }
        'badRange' { $reserved.PortStart=0 }
        'outOfRange' { $reserved.PortEnd=65536 }
    }
    $db.Addresses=@($reserved)
    Assert-Blocked $case
}
$state = New-InterruptedSession -IntentOnly
Invoke-HotspotRecovery
Assert-Case (!$db.Value -and !$db.Removed) 'crash before provider call'
$state = New-InterruptedSession -BeforeReturn
Assert-Blocked 'unconfirmed NAT instance during provider call'
Assert-Case ($db.Value -and $db.Nats.Count -eq 1) 'preserve ambiguous NAT when the instance ID is unknown'
foreach ($legacy in $true,$false) {
    $state = New-InterruptedSession -LegacyName:$legacy -LegacyShortName:(!$legacy)
    $record = Get-HotspotRecoveryRecord
    $record.Instance = ''
    $db.Value = ConvertTo-Json -InputObject $record -Depth 3 -Compress
    Assert-Blocked 'legacy intent without a confirmed NAT instance must not authorize removal'
}
$state = New-InterruptedSession -IntentOnly
$db.Rules = @([pscustomobject]@{Name="DSH-$($state.Id)-DHCP"})
Assert-Blocked 'firewall rule before the recorded rule stage'
foreach ($field in 'HotspotIndex','HotspotGuid','UpstreamIndex','UpstreamAlias','IcsPaused','Stage','RestoreDhcp','HotspotForwarded','UpstreamForwarded') {
    $state = New-InterruptedSession
    $record = Get-HotspotRecoveryRecord
    $record.$field = $null
    $db.Value = ConvertTo-Json -InputObject $record -Depth 3 -Compress
    Assert-Blocked "v2 missing field $field"
}
$state = New-InterruptedSession
$db.Value = $db.Value.Replace('"Version":2','"Version":1')
Assert-Blocked 'no downgrade of v2'
$state = New-InterruptedSession -IntentOnly
$db.Value = $db.Value.Replace('"Stage":"Nat"','"Stage":"Address"')
$before = $db.Writes
try { Save-HotspotRecoveryRecord $state 'NatCreated' } catch { }
try { Clear-HotspotRecoveryRecord $state.Id $state.JournalRaw } catch { }
Assert-Case ($db.Writes -eq $before -and (Get-HotspotRecoveryRecord).Stage -ceq 'Address') 'no overwrite or clear after same-session change'
$state = New-InterruptedSession
$db.Nats = @()
Invoke-HotspotRecovery
Assert-Case (!$db.Value -and !$db.Rules.Count -and $db.Removed -eq 1) 'orphan firewall rule'
$state = New-InterruptedSession
$db.Rules = @()
$db.Nats[0].Active=$false
Invoke-HotspotRecovery
Assert-Case (!$db.Value -and !$db.Nats.Count) 'orphan inactive NAT'
foreach ($change in 'name','instance','subnet','external','mapping','address','wfd','firewall','otherNat','race','broken','invalidId','invalidName','invalidService','arrayName','arrayPrefix','arrayVersion','missingRecord','loss') {
    $state = New-InterruptedSession
    switch ($change) {
        'name' { $db.Nats[0].Name = 'Other' }
        'instance' { $db.Nats[0].InstanceID = 'Other' }
        'subnet' { $db.Nats[0].InternalIPInterfaceAddressPrefix = '192.0.2.0/24' }
        'external' { $db.Nats[0].ExternalIPInterfaceAddressPrefix = '192.0.2.0/24' }
        'mapping' { $db.Mappings = @([pscustomobject]@{NatName=$state.NatName}) }
        'address' { $db.Addresses = @([pscustomobject]@{NatName=$state.NatName}) }
        'wfd' { $db.Active=$true }
        'firewall' { $db.RuleConflict=$true }
        'otherNat' { $db.Nats += [pscustomobject]@{Name='Other'} }
        'race' { $db.Race='replace' }
        'broken' { $db.Value='{' }
        'invalidId' { $db.Value=$db.Value.Replace($state.Id,'*') }
        'invalidName' { $db.Value=$db.Value.Replace($state.NatName,'Other'); $db.Nats[0].Name='Other' }
        'invalidService' { $db.Value=$db.Value.Replace('DHCP','*') }
        'arrayName' { $db.Value=$db.Value.Replace('"Name":"'+$state.NatName+'"','"Name":[]') }
        'arrayPrefix' { $db.Value=$db.Value.Replace('"Subnet":"192.168.137.0/24"','"Subnet":[]') }
        'arrayVersion' { $db.Value=$db.Value.Replace('"Version":2','"Version":[2]') }
        'missingRecord' { $db.Value=$null }
        'loss' { $db.NatFail=$true }
    }
    Assert-Blocked $change
}
$state = New-InterruptedSession
$db.RuleFail = $true
$failed=$false
try { Invoke-HotspotRecovery } catch { $failed=$true }
Assert-Case ($failed -and $db.Removed -eq 1 -and $db.Value -and $db.Rules.Count) 'preserve checkpoint after partial recovery'
$db.RuleFail=$false
Invoke-HotspotRecovery
Assert-Case (!$db.Value -and $db.Removed -eq 2) 'retry partial recovery'
$state = New-InterruptedSession -IntentOnly
$other = New-HotspotNetworkState 5 9
$failed=$false
try { Save-HotspotRecoveryRecord $other 'Nat' } catch { $failed=$true }
Assert-Case ($failed -and (Get-HotspotRecoveryRecord).Id -ceq $state.Id) 'never overwrite another session'
$failed=$false
try { Clear-HotspotRecoveryRecord $other.Id } catch { $failed=$true }
Assert-Case ($failed -and (Get-HotspotRecoveryRecord).Id -ceq $state.Id) 'never retire another session'
Reset-Fixture
$db.ReadOnly=$true
$failed=$false
$state.Journaled = $false
try { Save-HotspotRecoveryRecord $state 'Nat' } catch { $failed=$_.Exception.Message -match 'mock write failure' }
Assert-Case ($failed -and !$state.Journaled) 'failure to arm journal'
Write-Output "Recovery offline checks passed ($script:passed)."
