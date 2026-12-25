# Offline tests, no Pester or administrator rights required.
# Run as a script to keep the command doubles local to the test scope.
$ErrorActionPreference = 'Stop'
$WarningPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot '..\win\Wireless.ps1')
. (Join-Path $PSScriptRoot '..\win\RecoveryRules.ps1')
function Resolve-HotspotInterfaceAlias([uint64]$Luid) { return $null }

function Assert-Test($Condition, $Message) {
    if (-not $Condition) { throw "Test failed: $Message" }
}
function Assert-Failure([scriptblock]$Action, $Pattern) {
    try { & $Action } catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw }
        return
    }
    throw "Expected failure matching $Pattern"
}
function New-TestSession {
    $script:fake = @{
        Adapter = [pscustomobject]@{ Name='Local* 10'; InterfaceGuid='test-card'; Status='Up'; InterfaceDescription='Microsoft Wi-Fi Direct Virtual Adapter'; NetLuid=$null }
        Links = @{
            5 = [pscustomobject]@{ InterfaceIndex=5; InterfaceAlias='Local* 10'; ConnectionState='Connected'; Dhcp='Enabled'; Forwarding='Disabled' }
            9 = [pscustomobject]@{ InterfaceIndex=9; InterfaceAlias='Test PPP'; ConnectionState='Connected'; Dhcp='Disabled'; Forwarding='Disabled' }
        }
        Addresses = @(); Nat = $null; Rules = @{}; Legacy = @(); Disabled = @()
        Routes = @([pscustomobject]@{InterfaceIndex=9; DestinationPrefix='0.0.0.0/0'})
        Busy = @(); Tcp = @(); Ics = 'Running'; IcsPid = 50; IcsStops = 0; IcsStarts = 0; Prompts = 0
        IcsMode = 'Normal'; AcceptStop = $true; StopCode = 0; StopPids = @()
        PendingReads = 0; StoppedReads = 0; ReleaseReads = 0; FreeSamples = 0
        Reclaim = $false; NatAttempts = 0; LegacyStops = 0
        FailRule = 0; FailureOnStop = $false; BadBinding = $false
    }
    New-HotspotNetworkState -HotspotIndex 5 -UpstreamIndex 9
}
function Get-NetAdapter { $fake.Adapter }
function Get-NetNat {
    param($Name)
    if ($fake.Nat) {
        if ($Name -and $fake.Delayed -and ++$fake.Polls -ge $fake.Delayed) { $fake.Nat.Active = $true }
        $fake.Nat
    }
}
function Get-NetRoute { $fake.Routes }
function Get-NetIPAddress { $fake.Addresses }
function Get-NetIPInterface {
    param($InterfaceIndex)
    if (-not $InterfaceIndex) { return $fake.Links.Values }
    if (-not $fake.Links.ContainsKey($InterfaceIndex)) { throw 'missing adapter' }
    $fake.Links[$InterfaceIndex]
}
function Set-NetIPInterface {
    param($InterfaceIndex, $AddressFamily, $PolicyStore, $Forwarding, $Dhcp)
    Assert-Test ($AddressFamily -eq 'IPv4' -and $PolicyStore -eq 'ActiveStore') 'only temporary IPv4 settings'
    if ($Dhcp) { $fake.Links[$InterfaceIndex].Dhcp = $Dhcp }
    if ($Forwarding) { $fake.Links[$InterfaceIndex].Forwarding = $Forwarding }
}
function New-NetIPAddress {
    param($InterfaceIndex, $IPAddress, $PrefixLength, $PolicyStore)
    Assert-Test ($PolicyStore -eq 'ActiveStore' -and $InterfaceIndex -eq 5) 'temporary address on AP only'
    $fake.Links[$InterfaceIndex].Dhcp = 'Disabled'
    $fake.Addresses += [pscustomobject]@{
        InterfaceIndex=$InterfaceIndex; IPAddress=$IPAddress; PrefixLength=$PrefixLength; AddressState='Preferred'
    }
}
function Remove-NetIPAddress {
    param($InterfaceIndex, $IPAddress, $PolicyStore)
    Assert-Test ($InterfaceIndex -eq 5 -and $IPAddress -eq '192.168.137.1' -and $PolicyStore -eq 'ActiveStore') 'address removal scope'
    $fake.Addresses = @($fake.Addresses | Where-Object { $_.InterfaceIndex -ne $InterfaceIndex -or $_.IPAddress -ne $IPAddress })
}
function Save-HotspotRecoveryRecord($State) {
    if ($State.Journaled) {
        Assert-Test ($fake.Intent -ceq $State.NatName -and $fake.Nat.InstanceID -eq $State.NatInstance) 'record created instance'
        $fake.Checkpoint = $State.NatInstance
    } else {
        Assert-Test (!$fake.Nat -and !$fake.Intent -and $State.NatName -ceq (Get-HotspotNatName $State.Id)) 'unique session name'
        $fake.Intent = $State.NatName
        $State.Journaled = $true
    }
}
function Clear-HotspotRecoveryRecord($Id) {
    Assert-Test (!$fake.Nat -and $fake.Intent -ceq (Get-HotspotNatName $Id)) 'clear only the finished session'
    $fake.Intent = $null
}
function Assert-HotspotNatOwner($Nat,$Name,$Instance) {
    if ($Nat.Name -cne $Name -or $Instance -cne $Nat.InstanceID -or $Nat.InternalIPInterfaceAddressPrefix -ne '192.168.137.0/24') { throw 'changed NAT' }
}
function New-NetNat {
    [CmdletBinding()]
    param($Name, $InternalIPInterfaceAddressPrefix)
    $fake.NatAttempts++
    if ($fake.IcsStops) {
        Assert-Test (!$fake.Busy.Count -and $fake.FreeSamples -ge 2) 'verify stable port release before creating NAT'
    }
    if ($fake.NameLimit -and $Name.Length -gt $fake.NameLimit) {
        $err = [Management.Automation.ErrorRecord]::new([ArgumentException]::new('invalid parameter'), 'Windows System Error 122', [Management.Automation.ErrorCategory]::InvalidArgument,$null)
        $PSCmdlet.ThrowTerminatingError($err)
    }
    Assert-Test (-not $fake.Nat -and $fake.Intent -ceq $Name) 'no existing NAT and intent already stored'
    $fake.Nat = [pscustomobject]@{Name=$Name; InstanceID='test-nat'; InternalIPInterfaceAddressPrefix=$InternalIPInterfaceAddressPrefix; Active=(!$fake.Delayed)}
    $fake.Nat
}
function Remove-NetNat {
    param($InputObject)
    Assert-Test ($InputObject.Name -ceq $fake.Intent -and $InputObject.InternalIPInterfaceAddressPrefix -eq '192.168.137.0/24') 'NAT ownership'
    $fake.Nat = $null
}
function Get-NetFirewallRule {
    param($PolicyStore, $Name)
    if ($PolicyStore -eq 'PersistentStore') {
        foreach ($id in $fake.Rules.Keys) {
            if ($id -like $Name) { [pscustomobject]@{Name=$id} }
        }
    } else { $fake.Legacy }
}
function Get-NetFirewallAddressFilter { [pscustomobject]@{ LocalAddress='Any'; RemoteAddress='Any' } }
function Get-NetFirewallPortFilter { [pscustomobject]@{ Protocol='UDP'; LocalPort='67'; RemotePort='Any' } }
function Get-NetFirewallInterfaceFilter {
    param($AssociatedNetFirewallRule)
    if ($fake.BadBinding -or $AssociatedNetFirewallRule.Name -like '{*') { return [pscustomobject]@{InterfaceAlias='Any'} }
    $AssociatedNetFirewallRule
}
function Get-NetFirewallApplicationFilter { [pscustomobject]@{Program='Any'} }
function Get-NetFirewallInterfaceTypeFilter { [pscustomobject]@{InterfaceType='Any'} }
function Get-NetFirewallSecurityFilter {
    [pscustomobject]@{Authentication='NotRequired'; Encryption='NotRequired'; LocalUser='Any'; RemoteUser='Any'; RemoteMachine='Any'}
}
function Get-NetFirewallServiceFilter { [pscustomobject]@{Service='Any'} }
function Disable-NetFirewallRule {
    param($Name, $PolicyStore)
    Assert-Test ($PolicyStore -eq 'PersistentStore') 'only disable local legacy rules'
    $fake.Disabled += $Name
}
function New-NetFirewallRule {
    param($Name, $LocalPort, $RemotePort, $LocalAddress, $RemoteAddress, $InterfaceAlias, $Program, $Protocol, $Direction)
    if ($LocalPort -eq $fake.FailRule) { throw 'mock firewall failure' }
    $pattern = [Management.Automation.WildcardPattern]::new($InterfaceAlias)
    Assert-Test ($pattern.IsMatch('Local* 10') -and -not $pattern.IsMatch('LocalABC 10')) 'literal interface alias'
    Assert-Test ($Program -and $Direction -eq 'Inbound') 'inbound program restriction'
    if ($LocalPort -eq 67) {
        Assert-Test ($Protocol -eq 'UDP' -and $RemotePort -eq 68 -and !$LocalAddress -and !$RemoteAddress) 'allow DHCP broadcast'
    } else {
        Assert-Test ($RemoteAddress -eq '192.168.137.0/24' -and $LocalAddress -eq '192.168.137.1') 'optional rule address scope'
        Assert-Test (($LocalPort -eq 53 -and $Protocol -eq 'UDP') -or ($LocalPort -eq 8080 -and $Protocol -eq 'TCP')) 'optional service'
    }
    $fake.Rules[$Name] = $LocalPort
    $binding = if ($fake.NumericBinding) { $fake.NumericBinding } else { 'Local* 10' }
    [pscustomobject]@{Name=$Name; InterfaceAlias=$binding}
}
function Remove-HotspotRecoveryRules($Id,$Services,$Alias,$Program,$NetLuid) {
    Assert-Test ($Alias -ceq 'Local* 10' -and $Program) 'validate bound rules even on a normal stop'
    Assert-Test ($NetLuid -ceq [string]$fake.Adapter.NetLuid) 'keep the original LUID on cleanup'
    foreach ($svc in $Services) {
        $name = "DSH-$Id-$svc"
        if ($fake.Rules.ContainsKey($name)) { Remove-NetFirewallRule -InputObject ([pscustomobject]@{Name=$name}) }
    }
}
function Remove-NetFirewallRule {
    param($InputObject)
    $Name=$InputObject.Name
    if ($fake.FailureOnStop) { throw 'mock cleanup failure' }
    if (!$fake.Rules.ContainsKey($Name)) { throw 'mock rule already removed' }
    $fake.Rules.Remove($Name)
}
function Start-Sleep { }
function Get-NetTCPConnection { $fake.Tcp }
# Service state and socket release are independent. Polls advance the synthetic
# timeline without timers, real ServiceController objects or calls to WMI.
function Get-NetUDPEndpoint {
    if ($fake.IcsStops -and $fake.IcsMode -eq 'DelayedRelease') {
        $fake.ReleaseReads++
        if ($fake.ReleaseReads -ge 3) { $fake.Busy = @() }
    }
    if ($fake.Busy.Count) {
        $fake.FreeSamples = 0
        return $fake.Busy
    }
    $fake.FreeSamples++
    if ($fake.Reclaim) {
        # One apparently clear sample, then a restarted ICS reclaims the port.
        $fake.Reclaim = $false
        $fake.Busy = @([pscustomobject]@{LocalPort=67; LocalAddress='0.0.0.0'; OwningProcess=$fake.IcsPid})
    }
}
function Get-CimInstance {
    [CmdletBinding()]
    param([string]$ClassName, [string]$Filter)
    Assert-Test ($ClassName -eq 'Win32_Service' -and $Filter -match '^Name\s*=\s*[''"]SharedAccess[''"]$') 'query only SharedAccess'
    if ($fake.Ics -in 'Stop Pending','Start Pending') {
        $fake.PendingReads++
        if ($fake.PendingReads -ge 3) {
            if ($fake.Ics -eq 'Stop Pending') {
                $fake.Ics = 'Stopped'
                $fake.IcsPid = 0
                $fake.Busy = @()
            } else { $fake.Ics = 'Running' }
        }
    }
    if ($fake.Ics -eq 'Stopped') { $fake.StoppedReads++ }
    [pscustomobject]@{
        Name='SharedAccess'; State=$fake.Ics; ProcessId=$fake.IcsPid
        AcceptStop=($fake.AcceptStop -and $fake.Ics -eq 'Running'); IsDouble=$true
    }
}
function Invoke-CimMethod {
    [CmdletBinding()]
    param($InputObject, [string]$MethodName, $Arguments)
    $fake.IcsStops++
    $fake.StopPids += $InputObject.ProcessId
    Assert-Test ($InputObject.IsDouble -and $InputObject.Name -eq 'SharedAccess' -and
        $MethodName -eq 'StopService' -and !$Arguments) 'only StopService on the in-memory SharedAccess double'
    Assert-Test ($fake.IcsStops -le 2 -and $fake.Ics -eq 'Running' -and $InputObject.AcceptStop -and
        $InputObject.State -eq 'Running' -and $InputObject.ProcessId -eq $fake.IcsPid) 'bounded requests to the current running owner'
    Assert-Test ($fake.Busy.Count -and !@($fake.Busy | Where-Object { $_.OwningProcess -ne $fake.IcsPid }).Count) 'no stop with free or foreign ports'
    if ($fake.StopCode) { return [pscustomobject]@{ReturnValue=[uint32]$fake.StopCode} }
    $fake.FreeSamples = 0
    if ($fake.IcsMode -eq 'Pending') {
        $fake.Ics = 'Stop Pending'
    } elseif ($fake.IcsMode -in 'DelayedRelease','StuckEndpoint') {
        $fake.Ics = 'Stopped'
        $fake.IcsPid = 0
    } elseif ($fake.IcsMode -in 'RestartFree','StartPending','Foreign','Repeat' -or
              ($fake.IcsMode -eq 'ReclaimOnce' -and $fake.IcsStops -eq 1)) {
        $fake.IcsPid++
        $fake.Busy = @()
        switch ($fake.IcsMode) {
            'StartPending' { $fake.Ics = 'Start Pending' }
            'ReclaimOnce' {
                $fake.Reclaim = $true
                if ($fake.ChangeDuringRestart) { $fake.Links[9].InterfaceAlias = 'other connection' }
            }
            'Repeat' { $fake.Busy = @([pscustomobject]@{LocalPort=67; LocalAddress='0.0.0.0'; OwningProcess=$fake.IcsPid}) }
            'Foreign' { $fake.Busy = @([pscustomobject]@{LocalPort=67; LocalAddress='0.0.0.0'; OwningProcess=999}) }
        }
    } else {
        $fake.Ics = 'Stopped'
        $fake.IcsPid = 0
        $fake.Busy = @()
    }
    [pscustomobject]@{ReturnValue=[uint32]0}
}
function Get-Service {
    param($Name)
    Assert-Test ($Name -eq 'SharedAccess') 'only check the ICS service during restore'
    [pscustomobject]@{Status=$fake.Ics.Replace(' ','')}
}
function Stop-Service {
    $fake.LegacyStops++
    throw 'Stop-Service must never be used to force or block on an ICS stop'
}
function Start-Service {
    param($Name)
    Assert-Test ($Name -eq 'SharedAccess' -and $fake.Ics -eq 'Stopped') 'only restore ICS after a successful pause'
    $fake.Ics = 'Running'
    $fake.IcsStarts++
}

# Refuse to run if production code adds any command not covered by a local
# test double, except for the allowlisted built-ins and local functions.
$file = Join-Path $PSScriptRoot '..\win\NetworkState.ps1'
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
Assert-Test (!$errors) 'PowerShell syntax'
$localNames = @($ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst]}, $true) | ForEach-Object { $_.Name })
foreach ($cmd in $ast.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst]}, $true)) {
    $name = $cmd.GetCommandName()
    if ($name -in $localNames -or $name -in @('Write-Warning','Out-Null','Where-Object','Test-HotspotWfdAdapter','Test-HotspotRuleBinding')) { continue }
    if ($cmd.Extent.Text -eq '& $ConfirmIcsPause') { continue } # Only test-owned callbacks below.
    $resolved = Get-Command -Name $name -ErrorAction Stop
    Assert-Test ($resolved.CommandType -eq 'Function' -and $resolved.ScriptBlock.File -eq $PSCommandPath) "missing offline double: $name"
}
. $file

# Simulate providers with different name buffers. Never assume a particular
# Windows release or a hard-coded adapter name. No real NAT is created here.
foreach ($limit in 10,15,31,32,64) {
    $state = New-TestSession
    $fake.NameLimit = $limit
    Assert-Test ($state.NatName.Length -eq 10 -and $state.NatName -cmatch '^HS[A-Z2-7]{8}$') 'portable alphanumeric NAT name'
    Enable-HotspotNetwork $state
    Restore-HotspotNetwork $state
    Assert-Test ($state.Restored -and !$fake.Nat -and !$fake.Intent -and !$fake.Rules.Count) "clean stop under length cap $limit"
}
$state = New-TestSession
$fake.NameLimit = 9
Assert-Failure { Enable-HotspotNetwork $state } 'New-NetNat.*122'
Assert-Test ($state.FailedOperation -eq 'WinNAT' -and $state.FailureCode -eq '0x0000007A' -and $state.Restored -and !$fake.Intent -and !$fake.Nat) 'surface native error 122 and roll back'
$state = New-TestSession
$fake.Delayed=3
$fake.Polls=0
Enable-HotspotNetwork $state
Assert-Test ($fake.Polls -eq 3 -and $fake.Nat.Active) 'delayed NAT activation'
Restore-HotspotNetwork $state
$state = New-TestSession
$fake.Delayed=99
$fake.Polls=0
Assert-Failure { Enable-HotspotNetwork $state } 'WinNAT 未及时激活'
Assert-Test ($state.Restored -and !$fake.Nat -and !$fake.Intent -and $fake.Polls -eq 12) 'bounded activation timeout'

$state = New-TestSession
Enable-HotspotNetwork -State $state -EnableDns -EnableProxy
Assert-Test ($fake.Rules.Count -eq 3 -and $fake.Nat.Active -and !$state.Restored -and $fake.Checkpoint -eq 'test-nat') 'enable all services'
Assert-Test ($fake.Links[5].Forwarding -eq 'Enabled' -and $fake.Links[9].Forwarding -eq 'Enabled') 'forwarding enabled'
Restore-HotspotNetwork $state
Restore-HotspotNetwork $state
Assert-Test ($state.Restored -and !$fake.Rules.Count -and !$fake.Addresses.Count -and !$fake.Nat -and !$fake.Intent) 'idempotent rollback'
Assert-Test ($fake.Links[5].Dhcp -eq 'Enabled' -and $fake.Links[9].Forwarding -eq 'Disabled' -and !$fake.IcsStops) 'original state restored'

$state = New-TestSession
$fake.Links[9].Forwarding = 'Enabled'
New-NetIPAddress -InterfaceIndex 5 -IPAddress '192.168.137.1' -PrefixLength 24 -PolicyStore ActiveStore
Enable-HotspotNetwork $state
Assert-Test ($fake.Rules.Count -eq 1 -and !$state.AddressAdded) 'minimal defaults'
Restore-HotspotNetwork $state
Assert-Test ($state.Restored -and $fake.Links[9].Forwarding -eq 'Enabled' -and $fake.Addresses.Count -eq 1) 'preserve pre-existing settings'

$state = New-TestSession
$fake.Nat = [pscustomobject]@{Name='DSHHotspot'; InternalIPInterfaceAddressPrefix='192.168.137.0/24'}
Assert-Failure { Enable-HotspotNetwork $state } 'WinNAT'
Assert-Test ($state.Restored -and $fake.Nat -and !$fake.Addresses.Count) 'same-name NAT left alone'
foreach ($prefix in @('192.168.0.0/16','192.168.136.0/23','192.168.137.128/25','192.168.137.42/32')) {
    $state = New-TestSession
    $fake.Routes += [pscustomobject]@{InterfaceIndex=9; DestinationPrefix=$prefix}
    Assert-Failure { Enable-HotspotNetwork $state } '冲突'
    Assert-Test ($state.Restored -and !$fake.Nat) "refuse overlapping route $prefix"
}
$state = New-TestSession
$fake.Addresses = @([pscustomobject]@{InterfaceIndex=5; IPAddress='10.11.1.1'; PrefixLength=24})
Assert-Failure { Enable-HotspotNetwork $state } '未覆盖'
Assert-Test ($fake.Addresses[0].IPAddress -eq '10.11.1.1') 'unrelated AP address preserved'

# A disconnected WFD interface can retain the same tentative gateway as the
# new adapter. Keep it untouched across startup failures and repeated toggles.
$state = New-TestSession
$fake.Links[17] = [pscustomobject]@{ InterfaceIndex=17; ConnectionState='Disconnected' }
$fake.Addresses = @([pscustomobject]@{InterfaceIndex=17; IPAddress=$state.Gateway; PrefixLength=24; AddressState='Tentative'})
$fake.Routes += [pscustomobject]@{InterfaceIndex=17; DestinationPrefix=$state.Subnet; State='Alive'}
$fake.FailRule = 67
Assert-Failure { Enable-HotspotNetwork $state } 'mock firewall failure'
Assert-Test ($state.Restored -and $fake.Addresses.Count -eq 1 -and $fake.Addresses[0].InterfaceIndex -eq 17) 'do not remove a stale gateway on a different adapter'
$fake.FailRule = 0
foreach ($pass in 1..2) {
    $state = New-HotspotNetworkState -HotspotIndex 5 -UpstreamIndex 9
    Enable-HotspotNetwork $state
    Assert-Test ($fake.Addresses.Count -eq 2 -and $fake.Rules.Count -eq 1) 'repeated activation with disconnected WFD'
    Restore-HotspotNetwork $state
    Assert-Test ($state.Restored -and !$fake.Nat -and !$fake.Rules.Count -and $fake.Addresses.Count -eq 1 -and $fake.Addresses[0].InterfaceIndex -eq 17) 'repeated stop preserves foreign address'
}
foreach ($ifIndex in 9,42) {
    foreach ($addressState in 'Preferred','Tentative','Deprecated') {
        $state = New-TestSession
        $fake.Addresses = @([pscustomobject]@{InterfaceIndex=$ifIndex; IPAddress=$state.Gateway; PrefixLength=24; AddressState=$addressState})
        Assert-Failure { Enable-HotspotNetwork $state } '冲突'
        Assert-Test ($state.Restored -and !$fake.Nat -and $fake.Addresses.Count -eq 1) 'connected and unknown interface conflicts preserved'
    }
    $state = New-TestSession
    $fake.Routes += [pscustomobject]@{InterfaceIndex=$ifIndex; DestinationPrefix=$state.Subnet; State='Probe'}
    Assert-Failure { Enable-HotspotNetwork $state } '冲突'
}
$state = New-TestSession
$fake.Routes += [pscustomobject]@{InterfaceIndex=9; DestinationPrefix=$state.Subnet; State='Dead'}
$fake.Routes += [pscustomobject]@{InterfaceIndex=9; DestinationPrefix=$state.Subnet; State='Alive'; ValidLifetime=[TimeSpan]::Zero}
foreach ($invalid in 'Invalid','Duplicate') {
    $fake.Addresses += [pscustomobject]@{InterfaceIndex=9; IPAddress=$state.Gateway; PrefixLength=24; AddressState=$invalid}
}
Assert-HotspotAvailable $state
$fake.Links[9].ConnectionState = 'Disconnected'
Assert-Failure { Enable-HotspotNetwork $state } '上联网卡已断开'
Assert-Test ($state.Restored -and !$fake.Nat -and !$fake.Rules.Count) 'lost upstream caught before mutation'

$occupied = [pscustomobject]@{LocalPort=67; LocalAddress='0.0.0.0'; OwningProcess=50}
$state = New-TestSession
$fake.Busy = @($occupied)
Assert-Failure { Enable-HotspotNetwork $state } '系统共享占用热点端口'
Assert-Test (!$fake.IcsStops -and !$fake.LegacyStops -and !$fake.NatAttempts -and $state.Restored) 'pause requires consent'
foreach ($response in @({$false}, {'yes'}, {}, {$true; $true})) {
    $state = New-TestSession
    $fake.Busy = @($occupied)
    Assert-Failure { Enable-HotspotNetwork $state -ConfirmIcsPause $response } '未同意'
    Assert-Test (!$fake.IcsStops -and !$fake.LegacyStops -and !$fake.IcsStarts -and !$fake.NatAttempts -and $state.Restored) 'only a single explicit true is consent'
}
$state = New-TestSession
$fake.Busy = @($occupied)
Enable-HotspotNetwork $state -ConfirmIcsPause { $fake.Prompts++; return $true }
Assert-Test ($fake.Prompts -eq 1 -and $fake.IcsStops -eq 1 -and $state.IcsPaused) 'one-time consent'
Restore-HotspotNetwork $state
Assert-Test ($state.Restored -and $fake.IcsStarts -eq 1) 'restore original ICS state after consent'
$state = New-TestSession
$fake.Busy = @($occupied)
Enable-HotspotNetwork $state -ConfirmIcsPause { $fake.Busy = @(); return $true }
Assert-Test (!$fake.IcsStops -and !$state.IcsPaused -and $fake.Nat.Active) 'port freed during consent'
Restore-HotspotNetwork $state
Assert-Test ($state.Restored -and !$fake.IcsStarts) 'do not start an unchanged ICS service'
$state = New-TestSession
Enable-HotspotNetwork $state -ConfirmIcsPause { throw 'unexpected prompt for free ports' }
Restore-HotspotNetwork $state
Assert-Test ($state.Restored -and !$fake.IcsStops) 'free ports skip confirmation'
$state = New-TestSession
$fake.Busy = @($occupied)
Enable-HotspotNetwork $state -AllowIcsPause -ConfirmIcsPause { throw 'unexpected prompt after prior consent' }
Restore-HotspotNetwork $state
Assert-Test ($state.Restored -and $fake.IcsStops -eq 1 -and $fake.IcsStarts -eq 1) 'prior consent skips confirmation'
foreach ($change in @(
    @{Pattern='其他程序'; Action={ $fake.Busy += [pscustomobject]@{LocalPort=53; LocalAddress='0.0.0.0'; OwningProcess=99}; $true }},
    @{Pattern='TCP 8080'; Action={ $fake.Tcp = @([pscustomobject]@{LocalPort=8080; LocalAddress='0.0.0.0'}); $true }},
    @{Pattern='服务已重新启动'; Action={ $fake.IcsPid = 99; $fake.Busy = @([pscustomobject]@{LocalPort=67; LocalAddress='0.0.0.0'; OwningProcess=99}); $true }},
    @{Pattern='已变化'; Action={ $fake.Adapter.InterfaceGuid = 'replacement'; $true }},
    @{Pattern='已变化'; Action={ $fake.Adapter.Status = 'Down'; $true }},
    @{Pattern='已变化'; Action={ $fake.Links[9].InterfaceAlias = 'replacement'; $true }},
    @{Pattern='冲突'; Action={ $fake.Routes += [pscustomobject]@{InterfaceIndex=9; DestinationPrefix='192.168.137.0/24'}; $true }}
)) {
    $state = New-TestSession
    $fake.Busy = @($occupied)
    Assert-Failure { Enable-HotspotNetwork $state -EnableDns -EnableProxy -ConfirmIcsPause $change.Action } $change.Pattern
    Assert-Test ($state.Restored -and !$fake.IcsStops -and !$fake.IcsStarts -and !$fake.Nat) 'revalidate ownership before pausing ICS'
}
$state = New-TestSession
$fake.Busy = @([pscustomobject]@{LocalPort=67; LocalAddress='192.168.137.1'; OwningProcess=999})
Assert-Failure { Enable-HotspotNetwork $state -ConfirmIcsPause { throw 'unexpected prompt for foreign port' } } '其他程序'
Assert-Test (!$fake.IcsStops) 'foreign listener left alone'
$state = New-TestSession
$fake.Busy = @($occupied)
$fake.FailRule = 53
Assert-Failure { Enable-HotspotNetwork $state -AllowIcsPause -EnableDns } 'mock firewall failure'
Assert-Test ($state.Restored -and $fake.IcsStops -eq 1 -and $fake.IcsStarts -eq 1 -and !$fake.Rules.Count -and !$fake.Nat -and !$fake.Addresses.Count) 'failed startup rolled back'

# A successful request alone is insufficient. Sample both UDP ports before
# configuring sharing, including when Windows immediately starts ICS again.
$paired = @($occupied, [pscustomobject]@{LocalPort=53; LocalAddress='192.168.137.1'; OwningProcess=50})
foreach ($mode in 'Pending','DelayedRelease','RestartFree','StartPending','ReclaimOnce') {
    $state = New-TestSession
    $fake.IcsMode = $mode
    $fake.Busy = $paired
    Enable-HotspotNetwork $state -EnableDns -ConfirmIcsPause { $fake.Prompts++; $true }
    $expectedPids = if ($mode -eq 'ReclaimOnce') { '50,51' } else { '50' }
    Assert-Test ($fake.Prompts -eq 1 -and !$fake.LegacyStops -and ($fake.StopPids -join ',') -ceq $expectedPids) "stop only confirmed owners in $mode"
    Assert-Test ($fake.NatAttempts -eq 1 -and $fake.Nat.Active -and $fake.FreeSamples -ge 2) "stable port release in $mode"
    switch ($mode) {
        'Pending' { Assert-Test ($fake.PendingReads -ge 3 -and $fake.StoppedReads -ge 2) 'wait through Stop Pending to Stopped' }
        'DelayedRelease' { Assert-Test ($fake.ReleaseReads -ge 4) 'wait for lingering sockets to disappear' }
        'StartPending' { Assert-Test ($fake.PendingReads -ge 3) 'wait through Start Pending' }
    }
    $restarted = $mode -in 'RestartFree','StartPending'
    Restore-HotspotNetwork $state
    Assert-Test ($state.Restored -and !$state.IcsPaused -and !$fake.Nat -and !$fake.Rules.Count -and
        $fake.Ics -eq 'Running' -and $fake.IcsStarts -eq [int](!$restarted)) "restore only if ICS stayed stopped in $mode"
}

# A rejected request or loss of ownership must never trigger a force stop or
# proceed to NAT. Only a successful pause that left ICS stopped needs a start.
foreach ($case in @(
    @{Mode='Normal'; Code=2; Pattern='权限'; Pids='50'},
    @{Mode='Normal'; Code=3; Pattern='依赖'; Pids='50'},
    @{Mode='NoStop'; Pattern='不允许停止'; Pids=''},
    @{Mode='Foreign'; Pattern='其他程序'; Pids='50'},
    @{Mode='Repeat'; Pattern='仍在?占用|反复'; Pids='50,51'},
    @{Mode='StuckEndpoint'; Pattern='仍在?占用|反复'; Pids='50'; Starts=1},
    @{Mode='ReclaimOnce'; Pattern='宽带连接已变化'; Pids='50'; Change=$true}
)) {
    $state = New-TestSession
    $fake.Busy = $paired
    $fake.IcsMode = $case.Mode
    $fake.AcceptStop = $case.Mode -ne 'NoStop'
    $fake.StopCode = [int]$case.Code
    $fake.ChangeDuringRestart = $case.Change
    Assert-Failure { Enable-HotspotNetwork $state -EnableDns -AllowIcsPause } $case.Pattern
    Assert-Test (!$fake.LegacyStops -and ($fake.StopPids -join ',') -ceq $case.Pids -and
        $fake.IcsStarts -eq [int]$case.Starts -and $fake.Ics -eq 'Running') "safe stop and recovery for $($case.Mode) $($case.Code)"
    Assert-Test ($state.Restored -and !$state.IcsPaused -and !$fake.NatAttempts -and !$fake.Intent -and
        !$fake.Rules.Count -and !$fake.Addresses.Count) "no sharing changes after $($case.Mode) $($case.Code)"
    if ($case.Code) {
        Assert-Test ($state.FailedOperation -eq 'SharedAccess' -and $state.FailureCode -eq ('0x{0:X8}' -f $case.Code)) 'retain the service return code'
    }
}

$state = New-TestSession
$fake.BadBinding = $true
Assert-Failure { Enable-HotspotNetwork $state } '未正确绑定'
Assert-Test ($state.Restored -and !$fake.Rules.Count) 'invalid binding rolled back'
$state = New-TestSession
$fake.Adapter.NetLuid = [uint64]19984723363151872
$fake.Adapter.InterfaceDescription = '无线虚拟网卡'
$fake.Adapter | Add-Member -NotePropertyName ComponentID -NotePropertyValue 'vwifimp_wfd'
$fake.NumericBinding = '19984723363151872'
Enable-HotspotNetwork $state -EnableDns -EnableProxy
Assert-Test ($state.NetLuid -ceq $fake.NumericBinding -and $fake.Rules.Count -eq 3) 'numeric binding across all services'
Restore-HotspotNetwork $state
Assert-Test ($state.Restored -and !$fake.Rules.Count) 'restore numeric bindings'
$state = New-TestSession
$fake.Adapter.NetLuid = [uint64]19984723363151872
$fake.NumericBinding = '19984723363151873'
Assert-Failure { Enable-HotspotNetwork $state } '未正确绑定'
Assert-Test ($state.Restored -and !$fake.Rules.Count) 'reject numeric binding to another interface'
$state = New-TestSession
Enable-HotspotNetwork $state
$fake.Links.Remove(9)
Restore-HotspotNetwork $state
Assert-Test ($state.Restored -and !$fake.Rules.Count) 'vanished PPP interface does not block reconnect'
$state = New-TestSession
Enable-HotspotNetwork $state
$fake.FailureOnStop = $true
Restore-HotspotNetwork $state
Assert-Test (!$state.Restored -and $state.RestoreErrors.Count -eq 1 -and !$fake.Nat -and !$fake.Addresses.Count) 'cleanup errors do not block other restoration'
$fake.FailureOnStop = $false
Restore-HotspotNetwork $state
Assert-Test ($state.Restored -and !$fake.Rules.Count) 'partial cleanup retry'

$state = New-TestSession
Enable-HotspotNetwork $state -EnableDns
$fake.Rules.Remove($state.Rules[0])
$fake.Rules['unrelated'] = 67
Restore-HotspotNetwork $state
Assert-Test ($state.Restored -and $fake.Rules.Count -eq 1 -and $fake.Rules.ContainsKey('unrelated')) 'externally removed rule does not prevent cleanup'

$state = New-TestSession
Enable-HotspotNetwork $state
$fake.Nat.InstanceID = 'replacement'
Restore-HotspotNetwork $state
Assert-Test (!$state.Restored -and $fake.Intent -and $fake.Nat.InstanceID -eq 'replacement' -and !$fake.Rules.Count) 'same-name replacement NAT not removed'

$old = [pscustomobject]@{
    Name=[guid]::NewGuid().ToString('B'); DisplayName='DSH-Hotspot-DHCP'; Enabled='True'
    Action='Allow'; Direction='Inbound'; Profile='Any'; PolicyStoreSourceType='Local'; EdgeTraversalPolicy='Block'
}
$state = New-TestSession
$fake.Legacy = @($old)
Enable-HotspotNetwork $state
Restore-HotspotNetwork $state
Assert-Test ($state.Restored -and $fake.Disabled.Count -eq 1 -and $fake.Disabled[0] -eq $old.Name) 'disable only exact legacy match'
$state = New-TestSession
$old.PolicyStoreSourceType = 'GroupPolicy'
$fake.Legacy = @($old)
Assert-Failure { Enable-HotspotNetwork $state } '归属'
Assert-Test (!$fake.Disabled.Count -and !$fake.Nat) 'unrecognized rule preserved'
Write-Output 'NetworkState offline tests passed.'
