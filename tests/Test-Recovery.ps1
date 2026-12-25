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
    if ($db.Read -eq 2 -and $db.Race) {
        $n = $db.Nats[0].PSObject.Copy()
        $n.InstanceID = 'replaced'
        $db.Nats = @($n)
    }
    $db.Nats
}
function Get-NetNatStaticMapping { $db.Mappings }
function Get-NetNatExternalAddress { $db.Addresses }
function Get-ActiveWfd { if ($db.Active) { 'active' } }
function Get-NetFirewallRule { $db.Rules }
function Get-HotspotRecoveryRules($Id,$Services,$Alias,$Program) {
    if ($db.RuleConflict) { throw 'modified rule' }
    $db.Rules | Where-Object { $_.Name -ceq "DSH-$Id-DHCP" }
}
function Remove-HotspotRecoveryRules($Id,$Services,$Alias,$Program) {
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
function New-InterruptedSession([switch]$IntentOnly, [switch]$BeforeReturn) {
    Reset-Fixture
    $state = New-HotspotNetworkState 5 9
    $state.HotspotAlias = 'Test* adapter'
    $state.Program = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $state.Services = @('DHCP')
    Save-HotspotRecoveryRecord $state
    if ($IntentOnly) { return $state }
    $db.Nats = @([pscustomobject]@{
        Name=$state.NatName; InstanceID='unique-id'; InternalIPInterfaceAddressPrefix=$state.Subnet
        ExternalIPInterfaceAddressPrefix=$null; Active=$true
    })
    if ($BeforeReturn) { return $state }
    $state.NatInstance = 'unique-id'
    Save-HotspotRecoveryRecord $state
    $db.Rules = @([pscustomobject]@{Name="DSH-$($state.Id)-DHCP"})
    return $state
}
function Assert-Blocked([string]$Reason) {
    $writes = $db.Writes
    $failed = $false
    try { Invoke-HotspotRecovery } catch { $failed = $true }
    Assert-Case ($failed -and !$db.Removed -and $writes -eq $db.Writes) $Reason
}

Reset-Fixture
Assert-Case (!(Get-HotspotRecoveryHint)) 'clean machine'
Invoke-HotspotRecovery
Assert-Case (!$db.Writes -and !$db.Removed) 'no writes on clean start'
$db.Denied=$true
Assert-Case ((Get-HotspotRecoveryHint) -match '权限') 'unprivileged hint'
Assert-Blocked 'denied elevated reads do not change anything'
$db.Denied=$false
foreach ($name in 'DSHHotspot','AnotherSharingTool','DSHHotspot-00000000000000000000000000000000') {
    $db.Nats = @([pscustomobject]@{Name=$name;InternalIPInterfaceAddressPrefix='192.168.137.0/24'})
    Assert-Blocked "no record: $name"
}

$state = New-InterruptedSession
$before = $db.Writes
Assert-Case ((Get-HotspotRecoveryHint) -match '自动恢复' -and $db.Writes -eq $before -and !$db.Removed) 'read-only preview'
$db.Rules += [pscustomobject]@{Name='other-software'}
$db.Mappings = @([pscustomobject]@{NatName='other-software'})
$db.Addresses = @([pscustomobject]@{NatName='Default'})
Invoke-HotspotRecovery
Assert-Case (!$db.Nats.Count -and !$db.Value -and $db.Removed -eq 2 -and $db.Rules.Count -eq 1 -and $db.Rules[0].Name -eq 'other-software') 'recover own resources only'
Invoke-HotspotRecovery
Assert-Case ($db.Removed -eq 2) 'idempotent second start'
$state = New-InterruptedSession -IntentOnly
Invoke-HotspotRecovery
Assert-Case (!$db.Value -and !$db.Removed) 'crash before provider call'
$state = New-InterruptedSession -BeforeReturn
Invoke-HotspotRecovery
Assert-Case (!$db.Value -and !$db.Nats.Count -and $db.Removed -eq 1) 'crash inside provider call'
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
        'arrayVersion' { $db.Value=$db.Value.Replace('"Version":1','"Version":[1]') }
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
try { Save-HotspotRecoveryRecord $other } catch { $failed=$true }
Assert-Case ($failed -and (Get-HotspotRecoveryRecord).Id -ceq $state.Id) 'never overwrite another session'
$failed=$false
try { Clear-HotspotRecoveryRecord $other.Id } catch { $failed=$true }
Assert-Case ($failed -and (Get-HotspotRecoveryRecord).Id -ceq $state.Id) 'never retire another session'
Reset-Fixture
$db.ReadOnly=$true
$failed=$false
try { Save-HotspotRecoveryRecord $other } catch { $failed=$true }
Assert-Case ($failed -and !$other.Journaled) 'failure to arm journal'
Write-Output "Recovery offline checks passed ($script:passed)."
