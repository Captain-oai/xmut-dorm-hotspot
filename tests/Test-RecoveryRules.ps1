#requires -Version 5.1
# Offline only. All NetSecurity commands below operate on synthetic objects.
$ErrorActionPreference = 'Stop'
$script:checks = 0
function Assert-RecoveryTest([bool]$Ok, [string]$Label) {
    if (!$Ok) { throw "RecoveryRules test failed: $Label" }
    $script:checks++
}

$record = @{
    Id='0123456789abcdef0123456789abcdef'
    Services=@('DHCP','DNS','Proxy')
    Alias='本地连接* 12 [USB]?'
    Program='C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
}
function New-FakeRecoveryRule([string]$Service) {
    $name = "DSH-$($record.Id)-$Service"
    $port = [pscustomobject]@{ Protocol='UDP'; LocalPort=@('53'); RemotePort=@('Any'); IcmpType='Any'; DynamicTarget='Any' }
    $address = [pscustomobject]@{ LocalAddress=@('192.168.137.1'); RemoteAddress=@('192.168.137.0/24') }
    if ($Service -eq 'DHCP') {
        $port.LocalPort = @('67')
        $port.RemotePort = @('68')
        $address.LocalAddress = @('Any')
        $address.RemoteAddress = @('Any')
    } elseif ($Service -eq 'Proxy') {
        $port.Protocol = 'TCP'
        $port.LocalPort = @('8080')
    }
    [pscustomobject]@{
        Name=$name; DisplayName=$name; PolicyStoreSourceType='Local'; PolicyStoreSource='PersistentStore'
        Direction='Inbound'; Action='Allow'; Enabled='True'; Profile='Any'; EdgeTraversalPolicy='Block'
        Group=''; Description=''; Owner=''; Platform=@(); RemoteDynamicKeywordAddresses=@()
        LocalOnlyMapping=$false; LooseSourceMapping=$false; PolicyAppId=''
        Port=$port; Address=$address
        Bound=[pscustomobject]@{InterfaceAlias=@($record.Alias)}
        Media=[pscustomobject]@{InterfaceType='Any'}
        App=[pscustomobject]@{Program=$record.Program.ToLowerInvariant(); Package=''; PolicyAppId=''}
        ServiceFilter=[pscustomobject]@{Service='Any'}
        Security=[pscustomobject]@{Authentication='NotRequired'; Encryption='NotRequired'; LocalUser='Any'
            RemoteUser='Any'; RemoteMachine='Any'; OverrideBlockRules=$false}
    }
}
function Reset-RecoveryMocks {
    $script:fake = @{ Reads=0; Removed=@(); FailRead=$false; FailRemove=$false; Aliases=@{}; Lookups=@()
        Rules=@(foreach ($entry in $record.Services) { New-FakeRecoveryRule $entry }) }
}
function Get-NetFirewallRule {
    param($PolicyStore, $Name, $ErrorAction)
    $fake.Reads++
    if ($fake.FailRead) { throw 'mock read failure' }
    if ($PolicyStore -cne 'PersistentStore' -or $Name -cne "DSH-$($record.Id)-*" -or $ErrorAction -ne 'Stop' -or $args.Count) {
        throw 'unexpected firewall query'
    }
    $fake.Rules | Where-Object { $_.Name -like $Name }
}
function Get-NetFirewallPortFilter { param($AssociatedNetFirewallRule) $AssociatedNetFirewallRule.Port }
function Get-NetFirewallAddressFilter { param($AssociatedNetFirewallRule) $AssociatedNetFirewallRule.Address }
function Get-NetFirewallInterfaceFilter { param($AssociatedNetFirewallRule) $AssociatedNetFirewallRule.Bound }
function Get-NetFirewallInterfaceTypeFilter { param($AssociatedNetFirewallRule) $AssociatedNetFirewallRule.Media }
function Get-NetFirewallApplicationFilter { param($AssociatedNetFirewallRule) $AssociatedNetFirewallRule.App }
function Get-NetFirewallServiceFilter { param($AssociatedNetFirewallRule) $AssociatedNetFirewallRule.ServiceFilter }
function Get-NetFirewallSecurityFilter { param($AssociatedNetFirewallRule) $AssociatedNetFirewallRule.Security }
function Remove-NetFirewallRule {
    param($InputObject, [switch]$Confirm, $ErrorAction)
    if (!$PSBoundParameters.ContainsKey('Confirm') -or $Confirm -or $ErrorAction -ne 'Stop' -or
        $args.Count -or $null -eq $InputObject -or $InputObject -is [array]) { throw 'unexpected delete parameters' }
    if (@($fake.Rules | Where-Object { [object]::ReferenceEquals($InputObject, $_) }).Count -ne 1) {
        throw 'expected the original individual mock CIM object'
    }
    if ($fake.FailRemove) { throw 'mock remove failure' }
    $fake.Removed += $InputObject.Name
    $fake.Rules = @($fake.Rules | Where-Object { ![object]::ReferenceEquals($InputObject, $_) })
}

# Fail closed before loading the production file if a real command could be called.
$file = Join-Path $PSScriptRoot '..\win\RecoveryRules.ps1'
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
Assert-RecoveryTest (!$errors) 'PowerShell syntax'
foreach ($cmd in $ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true)) {
    $name = $cmd.GetCommandName()
    if ($name -in 'Assert-HotspotRecoveryFields','Get-HotspotRecoveryRules','Test-HotspotRuleBinding',
                  'Resolve-HotspotInterfaceAlias','Where-Object','Out-Null','Assert-HotspotStartAllowed') { continue }
    if ($name -eq 'Add-Type') {
        $owner = $cmd.Parent
        while ($owner -and $owner -isnot [Management.Automation.Language.FunctionDefinitionAst]) {
            $owner = $owner.Parent
        }
        if ($owner.Name -eq 'Resolve-HotspotInterfaceAlias') { continue }
    }
    if (!$name -or $name -notmatch '^(Get|Remove)-NetFirewall\w+$') { throw "Unexpected command $name" }
    $resolved = Get-Command -Name $name -ErrorAction Stop
    Assert-RecoveryTest ($resolved.CommandType -eq 'Function' -and $resolved.ScriptBlock.File -eq $PSCommandPath) "mock $name"
}
. $file
# Never load the native resolver. The mapping can change between preview and removal.
function Resolve-HotspotInterfaceAlias([uint64]$Luid) {
    $fake.Lookups += [string]$Luid
    return $fake.Aliases[[string]$Luid]
}

function Assert-RecoveryDenied([hashtable]$Params, [string]$Label, [string]$Reason='无法确认归属') {
    $caught = ''
    try { Remove-HotspotRecoveryRules @Params }
    catch { $caught = $_.Exception.Message }
    Assert-RecoveryTest ($caught.Contains($Reason) -and !$fake.Removed.Count) "$Label ($caught)"
}

# Test cancellation between two prior-session rule removals. Never
# interrupt normal rollback of the current session.
$network = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '..\win\NetworkState.ps1'),[ref]$tokens,[ref]$errors)
$guard = $network.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-HotspotStartAllowed'},$false)
. ([scriptblock]::Create($guard.Extent.Text))
Reset-RecoveryMocks
$cancelled = $false
try { Remove-HotspotRecoveryRules @record -ShouldStop { $fake.Removed.Count -eq 1 } }
catch [OperationCanceledException] { $cancelled = $true }
Assert-RecoveryTest ($cancelled -and $fake.Removed.Count -eq 1 -and $fake.Rules.Count -eq 2) 'cancel pending prior-session removals'
Remove-HotspotRecoveryRules @record
Assert-RecoveryTest ($fake.Removed.Count -eq 3 -and !$fake.Rules.Count) 'recovery safely resumes'

Reset-RecoveryMocks
$other = New-FakeRecoveryRule 'DNS'
$other.Name = $other.Name + '-extra'
$old = New-FakeRecoveryRule 'DHCP'
$old.Name = 'DSH-Hotspot-DHCP'
$fake.Rules += $other, $old
$fake.Rules[1].Address.RemoteAddress = @('192.168.137.0/255.255.255.0')
$verified = @(Get-HotspotRecoveryRules @record)
Assert-RecoveryTest ($verified.Count -eq 3 -and $fake.Reads -eq 1 -and !$fake.Removed.Count) 'read-only preview'
Assert-RecoveryTest ([object]::ReferenceEquals($verified[1], $fake.Rules[1])) 'returns the original rule'
Remove-HotspotRecoveryRules @record
Assert-RecoveryTest ($fake.Reads -eq 2 -and $fake.Removed.Count -eq 3) 'read again and remove three objects'
Assert-RecoveryTest ($fake.Rules.Count -eq 2 -and $fake.Rules[0] -eq $other -and $fake.Rules[1] -eq $old) 'unrelated rules preserved'
Remove-HotspotRecoveryRules @record
Assert-RecoveryTest ($fake.Removed.Count -eq 3 -and @(Get-HotspotRecoveryRules @record).Count -eq 0) 'idempotent on no matches'

Reset-RecoveryMocks
$subset = $record.Clone()
$subset.Services = @('DHCP','Proxy')
$fake.Rules = @($fake.Rules[1],$fake.Rules[2])
Remove-HotspotRecoveryRules @subset
Assert-RecoveryTest ($fake.Removed.Count -eq 1 -and $fake.Removed[0] -ceq "DSH-$($record.Id)-Proxy" -and $fake.Rules.Count -eq 1) 'skip absent and unrecorded services'
Reset-RecoveryMocks
$subset.Services = @()
Remove-HotspotRecoveryRules @subset
Assert-RecoveryTest (!$fake.Reads -and !$fake.Removed.Count) 'empty list does nothing'

foreach ($invalid in @(
    @{Id='*'}, @{Id=$record.Id.ToUpperInvariant()}, @{Id=$record.Id + [char]10}, @{Id='123'},
    @{Services=@('DNS','*')}, @{Services=@('DHCP','DHCP')}, @{Services=@('PROXY')},
    @{Alias='Any'}, @{Alias=''}, @{Program='Any'}, @{Program='powershell.exe'}, @{Program='C:\Temp\*.exe'}
)) {
    $bad = $record.Clone()
    foreach ($field in $invalid.Keys) { $bad[$field] = $invalid[$field] }
    Assert-RecoveryDenied $bad 'invalid record' '防火墙恢复记录'
    Assert-RecoveryTest (!$fake.Reads) 'reject malformed records before query'
}

# A persistent rule may expose the interface LUID instead of its alias after reboot.
# Adjacent values beyond 2^53 must remain distinct throughout validation.
$number = '19984723363151872'
$otherNumber = '19984723363151873'
$withId = $record.Clone()
$withId.NetLuid = $number
foreach ($aliasText in @($record.Alias, 'Local Area Connection* 10')) {
    Reset-RecoveryMocks
    $legacy = $record.Clone()
    $legacy.Alias = $aliasText
    $fake.Aliases[$number] = $aliasText
    foreach ($rule in $fake.Rules) { $rule.Bound.InterfaceAlias = @($number) }
    $verified = @(Get-HotspotRecoveryRules @legacy)
    Assert-RecoveryTest ($verified.Count -eq 3 -and !$fake.Removed.Count -and $number -cin $fake.Lookups) 'legacy LUID resolves to literal alias'
    $fake.Aliases[$number] = 'Ethernet'
    Assert-RecoveryDenied $legacy 'alias mapping changed after preview'
    $fake.Aliases[$number] = $aliasText
    Remove-HotspotRecoveryRules @legacy
    Assert-RecoveryTest ($fake.Removed.Count -eq 3) 'legacy recovery after mapping is verified'
}
Reset-RecoveryMocks
$fake.Rules[2].Bound.InterfaceAlias = @($number)
Assert-RecoveryDenied $record 'unknown LUID without recorded identity'
$fake.Aliases[$number] = '本地连接ABC 12 Ux'
Assert-RecoveryDenied $record 'resolved alias must not be wildcard matched'
Assert-RecoveryDenied $withId 'recorded LUID cannot override a conflicting alias'

Reset-RecoveryMocks
$fake.Rules[2].Bound.InterfaceAlias = @($number)
$verified = @(Get-HotspotRecoveryRules @withId)
Assert-RecoveryTest ($verified.Count -eq 3 -and !$fake.Removed.Count) 'mixed exact aliases and recorded LUID with no remaining mapping'
$fake.Rules[2].Bound.InterfaceAlias = @($otherNumber)
$fake.Aliases[$otherNumber] = $record.Alias
Assert-RecoveryDenied $withId 'changed LUID cannot reuse the original alias after preview'
$fake.Rules[2].Bound.InterfaceAlias = @($number,$otherNumber)
Assert-RecoveryDenied $withId 'multiple LUIDs are not a single binding'
$fake.Rules[2].Bound.InterfaceAlias = @($number)
Remove-HotspotRecoveryRules @withId
Assert-RecoveryTest ($fake.Removed.Count -eq 3) 'remove by validated original rules when adapter disappeared'

Reset-RecoveryMocks
$maxId = $record.Clone()
$maxId.NetLuid = '18446744073709551615'
$fake.Rules[0].Bound.InterfaceAlias = @($maxId.NetLuid)
$fake.Aliases[$maxId.NetLuid] = $record.Alias
Remove-HotspotRecoveryRules @maxId
Assert-RecoveryTest ($fake.Removed.Count -eq 3) 'full UInt64 range with matching resolved alias'

foreach ($invalidNumber in @('0', '01', '+1', '-1', ' 1', '1 ', ('1' + [char]10), '1.0', '1e4', '0x01', '18446744073709551616')) {
    Reset-RecoveryMocks
    $bad = $record.Clone()
    $bad.NetLuid = $invalidNumber
    Assert-RecoveryDenied $bad "invalid recorded LUID $invalidNumber" '防火墙恢复记录'
    Assert-RecoveryTest (!$fake.Reads) 'reject invalid LUID before query'
    $fake.Rules[2].Bound.InterfaceAlias = @($invalidNumber)
    $fake.Aliases['1'] = $record.Alias
    Assert-RecoveryDenied $record "invalid LUID in interface filter $invalidNumber"
    Assert-RecoveryTest (!$fake.Lookups.Count) 'malformed LUID never reaches the resolver'
}

# A changed final rule must not allow any of the earlier rules to be removed.
foreach ($change in @(
    { $r.Name = $r.Name.ToLowerInvariant() }, { $r.DisplayName = 'edited' },
    { $r.PolicyStoreSourceType = 'GroupPolicy' }, { $r.PolicyStoreSource = 'ActiveStore' },
    { $r.PolicyStoreSource = $null }, { $r.Direction = 'Outbound' }, { $r.Action = 'Block' },
    { $r.Enabled = 'False' }, { $r.Profile = 'Private' }, { $r.EdgeTraversalPolicy = 'Allow' },
    { $r.Description = 'edited' }, { $r.Group = 'custom' }, { $r.Owner = 'other' },
    { $r.LooseSourceMapping = $true }, { $r.LocalOnlyMapping = $true },
    { $r.Platform = @('other') }, { $r.RemoteDynamicKeywordAddresses = @('other') },
    { $r.Port.LocalPort = @('8080','443') }, { $r.Port.RemotePort = '53' }, { $r.Port.Protocol = 'UDP' },
    { $r.Port.DynamicTarget = 'ProximityApps' }, { $r.Port = $null },
    { $r.Address.LocalAddress = 'Any' }, { $r.Address.RemoteAddress = @('192.168.137.0/24','10.0.0.0/8') },
    { $r.Bound.InterfaceAlias = '本地连接ABC 12 Ux' }, { $r.Bound.InterfaceAlias = @($record.Alias,'Ethernet') },
    { $r.Bound = @($r.Bound,$r.Bound) }, { $r.Media.InterfaceType = 'Wireless' },
    { $r.App.Program = 'Any' }, { $r.App.Program = 'C:\Temp\powershell.exe' }, { $r.App.Package = 'other' },
    { $r.App.PolicyAppId = 'other' }, { $r.PolicyAppId = 'other' }, { $r.ServiceFilter.Service = 'other' },
    { $r.Security.LocalUser = 'other' }, { $r.Security.Authentication = 'Required' },
    { $r.Security.OverrideBlockRules = $true }, { $r.Security = $null },
    { $fake.Rules += $r }
)) {
    Reset-RecoveryMocks
    $r = $fake.Rules[2]
    & $change
    Assert-RecoveryDenied $record "changed rule $change"
}
Reset-RecoveryMocks
$fake.Rules[0].Port.RemotePort = 'Any'
Assert-RecoveryDenied $record 'DHCP must be restricted to client port 68'
Reset-RecoveryMocks
$null = Get-HotspotRecoveryRules @record
$fake.Rules[1].Port.LocalPort = '5353'
Assert-RecoveryDenied $record 'detect changes between preview and removal'
Assert-RecoveryTest ($fake.Reads -eq 2) 'removal rechecked the live mock state'
Reset-RecoveryMocks
$fake.FailRead = $true
Assert-RecoveryDenied $record 'query failures propagate' 'mock read failure'
Reset-RecoveryMocks
$fake.FailRemove = $true
Assert-RecoveryDenied $record 'deletion failures propagate' 'mock remove failure'
Write-Output "Firewall recovery offline checks passed ($script:checks)."
