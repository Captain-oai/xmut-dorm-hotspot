# Offline tests, no Pester or administrator rights required.
# Run as a script to keep the command doubles local to the test scope.
$ErrorActionPreference = 'Stop'
$WarningPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot '..\win\Wireless.ps1')
. (Join-Path $PSScriptRoot '..\win\RecoveryRules.ps1')
. (Join-Path $PSScriptRoot '..\win\Recovery.ps1')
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
        Adapter = [pscustomobject]@{ InterfaceIndex=5; Name='Local* 10'; InterfaceGuid='{04e06104-34fd-46e4-a6c7-6835aebbd0ab}'; Status='Up'; InterfaceDescription='Microsoft Wi-Fi Direct Virtual Adapter'; NetLuid=$null }
        UplinkGuid = '{de72cf4a-2580-4bf7-8478-0c67a02f1e03}'; UplinkIndex = 9; History = @(); PppWrites = @()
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
        Changes=@(); Cancelled=$false; Checks=0
    }
    $session = New-HotspotNetworkState -HotspotIndex 5 -UpstreamIndex 9
    $session.UpstreamAlias = $fake.Links[9].InterfaceAlias
    $session.UpstreamGuid = $fake.UplinkGuid
    $session.Program = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    return $session
}
function Get-NetAdapter($InterfaceIndex) {
    if ($fake.ReadFailures -gt 0) { $fake.ReadFailures--; throw 'temporary provider read failure' }
    @($fake.Adapter,$fake.Replacement) | Where-Object { $_ -and (!$InterfaceIndex -or $_.InterfaceIndex -eq $InterfaceIndex) }
}
function Get-NetNat {
    param($Name)
    if ($fake.Nat) {
        if ($Name -and $fake.Delayed -and ++$fake.Polls -ge $fake.Delayed) { $fake.Nat.Active = $true }
        $fake.Nat
    }
}
function Get-NetRoute { $fake.Routes }
function Get-NetIPAddress {
    if ($fake.OnReadAddress) { & $fake.OnReadAddress }
    $fake.Addresses
}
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
    if ($Forwarding) {
        if ($Forwarding -eq 'Enabled') {
            $target = if ($InterfaceIndex -eq 5) { 'Hotspot' } else { 'Upstream' }
            Assert-Test ($fake.Stage -ceq "Forward$target") 'write intent before changing forwarding'
            $fake.Changes += "Forward$target"
            if ($fake.OnApply) { & $fake.OnApply "Forward$target" }
        }
        if ($InterfaceIndex -ne 5) { $fake.PppWrites += $Forwarding }
        $fake.Links[$InterfaceIndex].Forwarding = $Forwarding
        if ($Forwarding -eq 'Enabled' -and $fake.ThrowAfter -eq $fake.Stage) { throw 'late provider failure' }
    }
}
function New-NetIPAddress {
    param($InterfaceIndex, $IPAddress, $PrefixLength, $PolicyStore)
    Assert-Test ($PolicyStore -eq 'ActiveStore' -and $InterfaceIndex -eq 5) 'temporary address on AP only'
    if (!$fake.SeedAddress) { Assert-Test ($fake.Stage -ceq 'Address') 'record before gateway and DHCP changes' }
    $fake.Changes += 'Address'
    if ($fake.OnApply) { & $fake.OnApply 'Address' }
    $fake.Links[$InterfaceIndex].Dhcp = 'Disabled'
    $fake.Addresses += [pscustomobject]@{
        InterfaceIndex=$InterfaceIndex; IPAddress=$IPAddress; PrefixLength=$PrefixLength; AddressState='Preferred'
    }
    if ($fake.ThrowAfter -eq 'Address') { throw 'late provider failure' }
}
function Remove-NetIPAddress {
    param($InterfaceIndex, $IPAddress, $PolicyStore)
    Assert-Test ($InterfaceIndex -eq 5 -and $IPAddress -eq '192.168.137.1' -and $PolicyStore -eq 'ActiveStore') 'address removal scope'
    $fake.Addresses = @($fake.Addresses | Where-Object { $_.InterfaceIndex -ne $InterfaceIndex -or $_.IPAddress -ne $IPAddress })
}
function Get-HotspotStoredValue { $fake.Journal }
function Set-HotspotStoredValue([string]$Value) {
    if (!$Value) {
        Assert-Test (!$fake.Nat -and $fake.Intent) 'clear only the finished session'
        $fake.Intent = $fake.Journal = $null
        return
    }
    $record = ConvertFrom-Json -InputObject $Value
    if ($fake.FailAt -and $fake.FailAt -ceq $record.Stage) { throw 'mock journal failure' }
    $fake.Intent = $record.Name
    $fake.Stage = $record.Stage
    $fake.Checkpoint = $record.Instance
    $fake.Journal = $Value
    $fake.History += $record
    if ($fake.SwitchAt -eq $record.Stage) { $fake.UplinkGuid = [guid]::NewGuid().ToString('B') }
    if ($fake.OnJournal) { & $fake.OnJournal $record.Stage }
}
function Get-ActiveWfd { }
function Get-HotspotRecoveryRules($Id) { Get-NetFirewallRule -PolicyStore PersistentStore -Name "DSH-$Id-*" }
function Assert-HotspotNatOwner($Nat,$Name,$Instance) {
    if ($Nat.Name -cne $Name -or $Instance -cne $Nat.InstanceID -or $Nat.InternalIPInterfaceAddressPrefix -ne '192.168.137.0/24') { throw 'changed NAT' }
}
function New-NetNat {
    [CmdletBinding()]
    param($Name, $InternalIPInterfaceAddressPrefix)
    $fake.NatAttempts++
    $fake.Changes += 'Nat'
    if ($fake.IcsStops) {
        Assert-Test (!$fake.Busy.Count -and $fake.FreeSamples -ge 2) 'verify stable port release before creating NAT'
    }
    if ($fake.NameLimit -and $Name.Length -gt $fake.NameLimit) {
        $err = [Management.Automation.ErrorRecord]::new([ArgumentException]::new('invalid parameter'), 'Windows System Error 122', [Management.Automation.ErrorCategory]::InvalidArgument,$null)
        $PSCmdlet.ThrowTerminatingError($err)
    }
    Assert-Test (-not $fake.Nat -and $fake.Intent -ceq $Name) 'no existing NAT and intent already stored'
    Assert-Test ($fake.Stage -ceq 'Nat') 'record prior to NAT creation'
    $fake.Nat = [pscustomobject]@{Name=$Name; InstanceID='test-nat'; InternalIPInterfaceAddressPrefix=$InternalIPInterfaceAddressPrefix; Active=(!$fake.Delayed)}
    if ($fake.MissingInstance) { $fake.Nat.InstanceID = '' }
    if ($fake.ThrowAfter -eq 'Nat') { throw 'late provider failure' }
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
    } else {
        if ($fake.CancelDuringLookup -and $fake.Approved) { $fake.Cancelled = $true }
        $fake.Legacy
    }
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
    Assert-Test ($fake.Stage -ceq 'Legacy') 'record before legacy migration'
    Assert-Test ($PolicyStore -eq 'PersistentStore') 'only disable local legacy rules'
    $fake.Changes += 'Legacy'
    $fake.Disabled += $Name
}
function New-NetFirewallRule {
    param($Name, $LocalPort, $RemotePort, $LocalAddress, $RemoteAddress, $InterfaceAlias, $Program, $Protocol, $Direction)
    Assert-Test ($fake.Stage -ceq 'Rules') 'record before rule creation'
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
    $fake.Changes += "Rule$LocalPort"
    $fake.Rules[$Name] = $LocalPort
    if ($fake.ThrowAfter -eq 'Rules') { throw 'late provider failure' }
    $binding = if ($fake.NumericBinding) { $fake.NumericBinding } else { 'Local* 10' }
    [pscustomobject]@{Name=$Name; InterfaceAlias=$binding}
}
function Remove-HotspotRecoveryRules($Id,$Services,$Alias,$Program,[string]$NetLuid) {
    Assert-Test ($Alias -ceq 'Local* 10' -and $Program) 'validate bound rules even on a normal stop'
    Assert-Test ($NetLuid -ceq [string]$fake.History[0].NetLuid) 'keep the original LUID on cleanup'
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
    $fake.Changes += 'PauseIcs'
    Assert-Test ($fake.Stage -ceq 'PauseIcs') 'record consented pause before sending the service request'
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
    if ($fake.ThrowAfter -eq 'PauseIcs') { throw 'late provider failure' }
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
    if ($name -in $localNames -or $name -in @('Write-Warning','Out-Null','Where-Object','Test-HotspotWfdAdapter','Test-HotspotRuleBinding','Save-HotspotRecoveryRecord','Clear-HotspotRecoveryRecord')) { continue }
    if ($cmd.Extent.Text -cin '& $ConfirmIcsPause','& $ShouldStop','& $OnProgress') { continue } # Only test-owned callbacks below.
    $resolved = Get-Command -Name $name -ErrorAction Stop
    Assert-Test ($resolved.CommandType -eq 'Function' -and $resolved.ScriptBlock.File -eq $PSCommandPath) "missing offline double: $name"
}
. $file
function Get-HotspotUplinkGuid($Index,$Alias) {
    if ($Index -eq $fake.UplinkIndex) { return $fake.UplinkGuid }
    if ($Index -eq 9) { return $fake.Replacement.InterfaceGuid }
    return ''
}

# Simulate providers with different name buffers. Never assume a particular
# Windows release or a hard-coded adapter name. No real NAT is created here.
$state = New-TestSession
$state.HotspotGuid = [guid]::NewGuid().ToString('B')
Assert-Failure { Enable-HotspotNetwork $state } '热点网卡已变化'
Assert-Test (!$fake.History.Count -and !$fake.NatAttempts -and !$fake.Addresses.Count -and $state.Restored) 'reject reused index after publishing'
$state = New-TestSession
$state.UpstreamAlias = 'Test PPP'
$fake.Links[9].InterfaceAlias = 'Another connection'
Assert-Failure { Enable-HotspotNetwork $state } '宽带连接已变化'
Assert-Test (!$fake.History.Count -and !$fake.NatAttempts -and !$fake.Addresses.Count -and
    !$fake.IcsStops -and $fake.Links[9].Forwarding -eq 'Disabled') 'reject recycled PPP index before any network changes'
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
$fake.SeedAddress = $true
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
    $state.UpstreamGuid = $fake.UplinkGuid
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
$evidence = @{}
Assert-Failure { Assert-HotspotSubnetAvailable $state -Evidence $evidence } '上联网卡已断开'
Assert-Test ($evidence.ReasonCode -ceq 'UplinkConflict') 'separate uplink change from subnet conflict'
Assert-Failure { Enable-HotspotNetwork $state } '上联网卡已断开'
Assert-Test ($state.Restored -and !$fake.Nat -and !$fake.Rules.Count) 'lost upstream caught before mutation'

$occupied = [pscustomobject]@{LocalPort=67; LocalAddress='0.0.0.0'; OwningProcess=50}
$state = New-TestSession
$fake.Busy = @($occupied)
$fake.IcsMode = 'Pending'
$fake.Delayed = 3
$fake.Polls = $fake.DadReads = 0
$fake.OnReadAddress = {
    if ($fake.Stage -eq 'AddressAdded') {
        $fake.Addresses[0].AddressState = if (++$fake.DadReads -lt 3) { 'Tentative' } else { 'Preferred' }
    }
}
$fake.Progress = @()
$output = Enable-HotspotNetwork $state -AllowIcsPause -OnProgress { $fake.Progress += $fake.Stage; 'ignored' }
foreach ($stage in 'IcsPaused','AddressAdded','NatCreated') {
    Assert-Test (@($fake.Progress -eq $stage).Count -ge 3) "report progress while waiting at $stage"
}
Assert-Test ($null -eq $output -and $fake.IcsStops -eq 1 -and $fake.Nat.Active) 'ignore progress output during startup'
Restore-HotspotNetwork $state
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
$fake.UplinkIndex = 23
$fake.UplinkGuid = [guid]::NewGuid().ToString('B')
$fake.Links[23] = [pscustomobject]@{ InterfaceIndex=23; InterfaceAlias='Test PPP'; ConnectionState='Connected'; Forwarding='Disabled' }
$reconnected = New-HotspotNetworkState 5 23
$reconnected.UpstreamGuid = $fake.UplinkGuid
Enable-HotspotNetwork $reconnected
Restore-HotspotNetwork $reconnected
Assert-Test ($reconnected.Restored -and !$fake.Journal -and $fake.Links[23].Forwarding -eq 'Disabled' -and
    ($fake.PppWrites -join ',') -eq 'Enabled,Enabled,Disabled') 'new PPP index and GUID on reconnect'

# The verified PPP can disappear before Enable reads its first adapter.
# Never adopt the new occupant even if alias, index and address match.
foreach ($original in 'missing','known') {
    $state = New-TestSession
    if ($original -eq 'missing') { $state.UpstreamGuid = '' }
    $fake.UplinkGuid = [guid]::NewGuid().ToString('B')
    Assert-Failure { Enable-HotspotNetwork $state } '宽带.*身份|宽带连接已变化'
    Assert-Test (!$fake.History.Count -and !$fake.PppWrites.Count -and !$fake.NatAttempts -and
        !$fake.Addresses.Count -and !$fake.IcsStops) "replacement before Enable, original ID=$original"
}
$state = New-TestSession
$state.UpstreamGuid = ''
$fake.Links[9].Forwarding = 'Enabled'
Enable-HotspotNetwork $state
Restore-HotspotNetwork $state
Assert-Test ($state.Restored -and !$state.UpstreamGuid -and !$fake.PppWrites.Count) 'no late adoption for pre-enabled PPP'

# With no initial ID a later occupant of the same index and alias cannot be
# distinguished from the original. No unrelated interface may be written.
foreach ($missingId in '','{00000000-0000-0000-0000-000000000000}') {
    $state = New-TestSession
    $fake.UplinkGuid = $missingId
    $fake.SwitchAt = 'NatCreated'
    Assert-Failure { Enable-HotspotNetwork $state } '宽带.*身份'
    Assert-Test ($state.Restored -and !$fake.History.Count -and !$fake.PppWrites.Count -and !$fake.IcsStops -and
        !$fake.NatAttempts -and !$fake.Addresses.Count) 'unidentified uplink must fail before changes'
    $state = New-TestSession
    $fake.UplinkGuid = $missingId
    $fake.Links[9].Forwarding = 'Enabled'
    Enable-HotspotNetwork $state
    $fake.UplinkGuid = [guid]::NewGuid().ToString('B')
    Restore-HotspotNetwork $state
    Assert-Test ($state.Restored -and !$fake.Journal -and !$fake.PppWrites.Count -and
        $fake.Links[9].Forwarding -eq 'Enabled') 'pre-enabled forwarding needs no uplink write'
}
$state = New-TestSession
$fake.SwitchAt = 'ForwardUpstream'
Assert-Failure { Enable-HotspotNetwork $state } '宽带连接已变化'
Assert-Test (!$fake.PppWrites.Count -and !$fake.Nat -and !$fake.Rules.Count -and
    $fake.Links[9].Forwarding -eq 'Disabled') 'recheck identity after writing the intent'
foreach ($lost in 'original','current') {
    $state = New-TestSession
    Enable-HotspotNetwork $state
    if ($lost -eq 'original') {
        # Simulate an earlier host that allowed forwarding without an ID.
        $state.UpstreamGuid = ''
        Save-HotspotRecoveryRecord $state 'Ready'
        $fake.UplinkGuid = [guid]::NewGuid().ToString('B')
    } else { $fake.UplinkGuid = '' }
    $raw = $fake.Journal
    Restore-HotspotNetwork $state
    Assert-Test (!$state.Restored -and $fake.Journal -ceq $raw -and $fake.PppWrites.Count -eq 1 -and
        $fake.Links[9].Forwarding -eq 'Enabled') "no rollback with missing $lost PPP ID"
    Assert-Failure { Invoke-HotspotRecovery } '仍需检查'
    Assert-Test ($fake.Journal -ceq $raw -and $fake.PppWrites.Count -eq 1) "no retirement with missing $lost PPP ID"
}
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

$state = New-TestSession
$fake.MissingInstance = $true
Assert-Failure { Enable-HotspotNetwork $state } '归属'
Assert-Test (!$state.Restored -and $fake.Intent -and $fake.Nat -and !$fake.Rules.Count) 'retain unconfirmed NAT and recovery record'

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

# The real journal writer runs over the in-memory registry double. Fail every
# checkpoint in turn, including writes after the corresponding provider call.
foreach ($stage in 'PauseIcs','IcsPaused','Address','AddressAdded','Nat','NatCreated','ForwardHotspot','ForwardUpstream','Rules','Ready') {
    $state = New-TestSession
    $fake.Busy = @($occupied)
    $fake.FailAt = $stage
    Assert-Failure { Enable-HotspotNetwork $state -AllowIcsPause } 'mock journal failure'
    Assert-Test ($state.Restored -and !$fake.Journal -and !$fake.Addresses.Count -and !$fake.Nat -and !$fake.Rules.Count -and
        $fake.Ics -eq 'Running' -and $fake.Links[5].Dhcp -eq 'Enabled' -and $fake.Links[5].Forwarding -eq 'Disabled' -and
        $fake.Links[9].Forwarding -eq 'Disabled') "restore on write failure at $stage"
    if ($stage -eq 'PauseIcs') { Assert-Test (!$fake.IcsStops) 'failed first write blocks service request' }
}

# A provider may apply a setting, then report an error before returning its
# object. The failure path may not erase the only record of this possibility.
foreach ($stage in 'PauseIcs','Address','Nat','ForwardHotspot','ForwardUpstream','Rules') {
    $state = New-TestSession
    $fake.ThrowAfter = $stage
    if ($stage -eq 'PauseIcs') { $fake.Busy = @($occupied) }
    if ($stage -eq 'Address') { $fake.Links[5].Dhcp = 'Disabled' }
    Assert-Failure { Enable-HotspotNetwork $state -AllowIcsPause } 'late provider failure'
    Assert-Test (!$state.Restored -and $fake.Journal -and $fake.Stage -ceq $stage) "retain possible late provider changes at $stage"
}

# Simulate loss of process state at different points, with only the durable
# record and provider results available. No volatile setting can be assigned
# to this program across processes with certainty.
foreach ($stage in 'PauseIcs','IcsPaused','Address','AddressAdded','Nat','NatCreated','ForwardHotspot','ForwardUpstream','Rules','Ready') {
    $state = New-TestSession
    $fake.Busy = @($occupied)
    Enable-HotspotNetwork $state -AllowIcsPause
    $record = $fake.History | Where-Object { $_.Stage -ceq $stage }
    Assert-Test (@($record).Count -eq 1 -and $record.Version -eq 2) "checkpoint at $stage"
    $fake.Journal = ConvertTo-Json -InputObject $record -Depth 3 -Compress
    if ($stage -notin 'Rules','Ready') { $fake.Rules.Clear() }
    if (!$record.Instance) { $fake.Nat = $null }
    if ($stage -in 'PauseIcs','IcsPaused') { $fake.Addresses = @(); $fake.Links[5].Dhcp = 'Enabled' }
    if ($stage -notin 'ForwardHotspot','ForwardUpstream','Rules','Ready') { $fake.Links[5].Forwarding = 'Disabled' }
    if ($stage -notin 'ForwardUpstream','Rules','Ready') { $fake.Links[9].Forwarding = 'Disabled' }
    $fake.Ics = 'Running'
    if ($stage -in 'PauseIcs','IcsPaused') { $fake.Ics = 'Stopped' }
    $hint = Get-HotspotRecoveryHint
    Assert-Test ($hint -match '仍需检查' -and $fake.Journal -and !$fake.IcsStarts) "read-only recovery hint at $stage"
    Assert-Failure { Invoke-HotspotRecovery } '系统共享|网关|地址|转发'
    Assert-Test ($fake.Journal -and !$fake.IcsStarts -and !$fake.Nat -and !$fake.Rules.Count) "retain unverified changes after $stage"
    if ($stage -in 'ForwardUpstream','Rules','Ready') { Assert-Test ($fake.Links[9].Forwarding -eq 'Enabled') 'no blind forwarding rollback' }
    if ($stage -notin 'PauseIcs','IcsPaused') { Assert-Test ($fake.Addresses.Count -eq 1) 'do not remove an unowned gateway' }
    $fake.Ics = 'Running'
    $fake.Addresses = @()
    $fake.Links[5].Dhcp = 'Enabled'
    $fake.Links[5].Forwarding = $fake.Links[9].Forwarding = 'Disabled'
    Invoke-HotspotRecovery
    Assert-Test (!$fake.Journal) "retire only after rechecking $stage"
}
$state = New-TestSession
Enable-HotspotNetwork $state
$fake.Links.Clear()
Assert-Failure { Invoke-HotspotRecovery } '仍需检查'
Assert-Test ($fake.Journal -and $fake.Addresses.Count) 'empty IPv4 snapshot cannot confirm cleanup'

# A rename cannot retire a pending record. Conversely, a replacement with a
# different GUID is unrelated even if both its index and alias were reused.
foreach ($change in 'renameAP','renamePPP','replaceAP','replacePPP','unknownAP','unknownPPP') {
    $state = New-TestSession
    $state.UpstreamAlias = $fake.Links[9].InterfaceAlias
    Enable-HotspotNetwork $state
    if ($change -like '*AP') {
        $fake.Links[9].Forwarding = 'Disabled'
        if ($change -eq 'replaceAP') { $fake.Adapter.InterfaceGuid = [guid]::NewGuid().ToString('B') }
        else { $fake.Adapter.Name = $fake.Links[5].InterfaceAlias = 'Renamed AP' }
        if ($change -eq 'unknownAP') { $fake.Adapter.InterfaceGuid = $null }
    } else {
        $fake.Links[5].Forwarding = 'Disabled'
        $fake.Links[5].Dhcp = 'Enabled'
        $fake.Addresses = @()
        if ($change -eq 'replacePPP') { $fake.UplinkGuid = [guid]::NewGuid().ToString('B') }
        else { $fake.Links[9].InterfaceAlias = 'Renamed PPP' }
        if ($change -eq 'unknownPPP') { $fake.UplinkGuid = '' }
    }
    if ($change -like 'replace*') {
        Invoke-HotspotRecovery
        Assert-Test (!$fake.Journal) "do not attribute an unrelated interface to this session ($change)"
    } else {
        Assert-Failure { Invoke-HotspotRecovery } '仍需检查'
        Assert-Test ($fake.Journal) "keep unresolved settings after $change"
    }
    if ($change -like '*AP') {
        Assert-Test ($fake.Links[5].Forwarding -eq 'Enabled' -and $fake.Addresses.Count -eq 1) "never change AP on $change"
    } else { Assert-Test ($fake.Links[9].Forwarding -eq 'Enabled') "never change uplink on $change" }
}
# Renumbering can leave the same GUID and pending settings on a new index.
# The old index can disappear or be assigned to an unrelated interface.
foreach ($kind in 'Gateway','Dhcp','Hotspot','Upstream') {
    foreach ($reuse in $false,$true) {
        $state = New-TestSession
        Enable-HotspotNetwork $state
        $raw = $fake.Journal
        $old = if ($kind -eq 'Upstream') { 9 } else { 5 }
        $fake.Links[5].Forwarding = $fake.Links[9].Forwarding = 'Disabled'
        $fake.Links[5].Dhcp = 'Enabled'
        $moved = $fake.Links[$old]
        $fake.Links.Remove($old)
        $fake.Links[23] = $moved
        $moved.InterfaceIndex = 23
        $moved.InterfaceAlias = 'Renumbered'
        if ($old -eq 5) { $fake.Adapter.InterfaceIndex = 23; $fake.Adapter.Name = $moved.InterfaceAlias }
        else { $fake.UplinkIndex = 23 }
        if ($kind -eq 'Gateway') { $fake.Addresses[0].InterfaceIndex = 23 } else { $fake.Addresses = @() }
        if ($kind -eq 'Dhcp') { $moved.Dhcp = 'Disabled' }
        if ($kind -in 'Hotspot','Upstream') { $moved.Forwarding = 'Enabled' }
        if ($reuse) {
            $fake.Replacement = [pscustomobject]@{ InterfaceIndex=$old; InterfaceGuid=[guid]::NewGuid().ToString('B') }
            $fake.Links[$old] = [pscustomobject]@{ InterfaceIndex=$old; InterfaceAlias='Other'; Dhcp='Disabled'; Forwarding='Enabled' }
        }
        $before = ConvertTo-Json @($fake.Links.Values + $fake.Addresses) -Compress
        $apGuid = $fake.Adapter.InterfaceGuid
        $pppGuid = $fake.UplinkGuid
        if ($old -eq 5) { $fake.Adapter.InterfaceGuid = $null } else { $fake.UplinkGuid = '' }
        Assert-Test ((Get-HotspotRecoveryHint) -match '仍需检查') "anonymous moved $kind, reuse=$reuse"
        Assert-Failure { Invoke-HotspotRecovery } '仍需检查'
        Assert-Test ($fake.Journal -ceq $raw -and
            (ConvertTo-Json @($fake.Links.Values + $fake.Addresses) -Compress) -ceq $before) "retain anonymous $kind, reuse=$reuse"
        $fake.Adapter.InterfaceGuid = $apGuid
        $fake.UplinkGuid = $pppGuid
        $fake.Links[77] = [pscustomobject]@{ InterfaceIndex=77; InterfaceAlias='Other VPN'; Forwarding='Enabled' }
        $before = ConvertTo-Json @($fake.Links.Values + $fake.Addresses) -Compress
        Assert-Test ((Get-HotspotRecoveryHint) -match '仍需检查') "preview after $kind renumbering, reuse=$reuse"
        Assert-Failure { Invoke-HotspotRecovery } '仍需检查'
        Assert-Test ($fake.Journal -ceq $raw -and !$fake.Nat -and !$fake.Rules.Count -and
            (ConvertTo-Json @($fake.Links.Values + $fake.Addresses) -Compress) -ceq $before) "preserve $kind after renumbering, reuse=$reuse"
        $fake.Addresses = @()
        $moved.Dhcp = 'Enabled'
        $moved.Forwarding = 'Disabled'
        Invoke-HotspotRecovery
        Assert-Test (!$fake.Journal) "ignore unrelated forwarding after $kind review, reuse=$reuse"
    }
}
$state = New-TestSession
Enable-HotspotNetwork $state
$fake.UplinkIndex = 23
$fake.Links[23] = $fake.Links[9]
$fake.Links[23].InterfaceIndex = 23
$fake.Links.Remove(9)
foreach ($missing in $true,$false) {
    $fake.UplinkGuid = if ($missing) { '' } else { $state.UpstreamGuid }
    $fake.Links[23].InterfaceAlias = if ($missing) { 'Renumbered PPP' } else { $state.UpstreamAlias }
    foreach ($attempt in 1,2) {
        Restore-HotspotNetwork $state
        Assert-Test (!$state.Restored -and $fake.Journal -and $fake.Links[23].Forwarding -eq 'Enabled') "renumbered PPP attempt $attempt, missing GUID=$missing"
    }
}
$fake.Links[23].Forwarding = 'Disabled'
Restore-HotspotNetwork $state
Assert-Test ($state.Restored -and !$fake.Journal) 'finish after checking renumbered PPP'

foreach ($change in 'unplugged','guid','luid','upstream','prefix','foreignAddress','origin') {
    $state = New-TestSession
    $fake.Adapter.NetLuid = [uint64]19984723363151872
    Enable-HotspotNetwork $state
    switch ($change) {
        'unplugged' { $fake.Adapter = $null }
        'guid' { $fake.Adapter.InterfaceGuid = [guid]::NewGuid().ToString('B') }
        'luid' { $fake.Adapter.NetLuid++ }
        'upstream' { $fake.UplinkGuid = [guid]::NewGuid().ToString('B') }
        'prefix' { $fake.Addresses[0].PrefixLength = 25 }
        'origin' { $fake.Addresses[0] | Add-Member -NotePropertyName PrefixOrigin -NotePropertyValue 'Dhcp' }
        'foreignAddress' { $fake.Addresses += [pscustomobject]@{InterfaceIndex=5;IPAddress='10.3.3.3';PrefixLength=24} }
    }
    Restore-HotspotNetwork $state
    Assert-Test (!$state.Restored -and $fake.Journal -and !$fake.Nat -and !$fake.Rules.Count) "retain record for $change"
    if ($change -eq 'upstream') { Assert-Test ($fake.Links[9].Forwarding -eq 'Enabled') 'protect recycled PPP interface' }
    else { Assert-Test ($fake.Addresses.Count -and $fake.Links[5].Dhcp -eq 'Disabled') "protect adapter and DHCP for $change" }
}
# An adapter can be replaced or reconfigured while the intent is being
# persisted. Revalidate the full identity and expected value before the call.
function Set-TestReplacement {
    $fake.Adapter = $fake.Adapter.PSObject.Copy()
    $fake.Adapter.InterfaceGuid = [guid]::NewGuid().ToString('B')
    $fake.Links[5] = $fake.Links[5].PSObject.Copy()
    $fake.Links[5].Dhcp = 'Enabled'
    $fake.Links[5].Forwarding = 'Disabled'
    $fake.Addresses = @()
}
foreach ($checkpoint in 'Address','ForwardHotspot') {
    foreach ($change in 'guid','luid','alias','down','disconnected','setting') {
        $state = New-TestSession
        $fake.Adapter.NetLuid = [uint64]19984723363151872
        $fake.OnJournal = {
            param($stage)
            if ($stage -ne $checkpoint) { return }
            switch ($change) {
                'guid' { Set-TestReplacement }
                'luid' { $fake.Adapter.NetLuid++ }
                'alias' { $fake.Links[5].InterfaceAlias = 'Different' }
                'down' { $fake.Adapter.Status = 'Down' }
                'disconnected' { $fake.Links[5].ConnectionState = 'Disconnected' }
                'setting' {
                    if ($stage -eq 'Address') { $fake.Links[5].Dhcp = 'Disabled' }
                    else { $fake.Links[5].Forwarding = 'Enabled' }
                }
            }
        }
        Assert-Failure { Enable-HotspotNetwork $state } '热点网卡已变化'
        Assert-Test ($fake.Changes -notcontains $checkpoint -and !$fake.Nat -and !$fake.Rules.Count) "no stale $checkpoint write: $change"
        if ($change -eq 'guid') {
            Assert-Test (!$fake.Addresses.Count -and $fake.Links[5].Dhcp -eq 'Enabled' -and
                $fake.Links[5].Forwarding -eq 'Disabled') "replacement left intact at $checkpoint"
        } elseif ($change -eq 'setting') {
            if ($checkpoint -eq 'Address') { Assert-Test ($fake.Links[5].Dhcp -eq 'Disabled') 'never roll back another DHCP change' }
            else { Assert-Test ($fake.Links[5].Forwarding -eq 'Enabled') 'never roll back another forwarding change' }
        }
    }
}
$state = New-TestSession
$fake.OnJournal = {
    param($stage)
    if ($stage -eq 'Address') { $fake.Addresses = @([pscustomobject]@{InterfaceIndex=5;IPAddress='192.168.137.1';PrefixLength=24}) }
}
Assert-Failure { Enable-HotspotNetwork $state } '已有新地址'
Assert-Test (!$fake.Changes.Count -and $fake.Addresses.Count -eq 1) 'a gateway created by another program is not ours'

# A provider call is not atomic with a PowerShell identity check. A change
# inside it must remain visible after a fresh invocation, even on an error.
foreach ($checkpoint in 'Address','ForwardHotspot','ForwardUpstream') {
    foreach ($lateFailure in $false,$true) {
        $state = New-TestSession
        if ($lateFailure) { $fake.ThrowAfter = $checkpoint }
        $fake.OnApply = {
            param($stage)
            if ($stage -ne $checkpoint) { return }
            if ($stage -eq 'ForwardUpstream') { $fake.UplinkGuid = [guid]::NewGuid().ToString('B') }
            else { Set-TestReplacement }
        }
        Assert-Failure { Enable-HotspotNetwork $state } '写入归属'
        $prior = $fake.Journal
        Assert-Test (!$state.Restored -and (Get-HotspotRecoveryRecord).UnverifiedWrite -and !$fake.Nat -and !$fake.Rules.Count) "persist unverified $checkpoint target, exception=$lateFailure"
        Assert-Failure { Invoke-HotspotRecovery -PassThru } '人工核对'
        Assert-Test ($fake.Journal -ceq $prior) "never silently retire uncertain $checkpoint target"
    }
}

# If the process disappears inside a write, only its original intent may
# have been flushed. A reused index with the changed setting is inconclusive.
foreach ($checkpoint in 'Address','ForwardHotspot','ForwardUpstream') {
    $state = New-TestSession
    Enable-HotspotNetwork $state
    $intent = $fake.History | Where-Object { $_.Stage -ceq $checkpoint }
    $fake.Journal = ConvertTo-Json -InputObject $intent -Compress -Depth 3
    $fake.Rules.Clear()
    $fake.Nat = $null
    $fake.Links[9].Forwarding = 'Disabled'
    Set-TestReplacement
    if ($checkpoint -eq 'Address') {
        $fake.Links[5].Dhcp = 'Disabled'
    } elseif ($checkpoint -eq 'ForwardHotspot') { $fake.Links[5].Forwarding = 'Enabled' }
    else {
        $fake.UplinkGuid = [guid]::NewGuid().ToString('B')
        $fake.Links[9].Forwarding = 'Enabled'
    }
    Assert-Failure { Invoke-HotspotRecovery -PassThru } '仍需检查'
    Assert-Test ([bool]$fake.Journal) "preserve intent after in-call interruption at $checkpoint"
    $fake.Links[5].Dhcp = 'Enabled'
    $fake.Links[5].Forwarding = $fake.Links[9].Forwarding = 'Disabled'
    Assert-Test ((Invoke-HotspotRecovery -PassThru) -ceq 'Completed' -and !$fake.Journal) "stable review after interruption at $checkpoint"
}
$state = New-TestSession
$fake.OnApply = { param($stage) if ($stage -eq 'Address') { $fake.ReadFailures = 2 } }
Enable-HotspotNetwork $state
Restore-HotspotNetwork $state
Assert-Test ($state.Restored -and !$state.UnverifiedWrite -and !$fake.Journal) 'temporary provider read errors do not permanently block startup'

# The same GUID moves after Get-NetIPInterface and Get-NetAdapter but
# before Get-NetIPAddress. Test both an unused and a previously occupied ID.
foreach ($reuse in $false,$true) {
    $state = New-TestSession
    $fake.Links[5].Dhcp = 'Disabled'
    Enable-HotspotNetwork $state
    $fake.Links[5].Forwarding = $fake.Links[9].Forwarding = 'Disabled'
    $fake.Adapter.Status = $fake.Links[5].ConnectionState = 'Disconnected'
    if ($reuse) {
        $fake.Links[23] = [pscustomobject]@{InterfaceIndex=23; InterfaceAlias='Other'; Forwarding='Disabled'; Dhcp='Enabled'}
        $fake.Replacement = [pscustomobject]@{InterfaceIndex=23; InterfaceGuid=[guid]::NewGuid().ToString('B'); Name='Other'}
    }
    $fake.OnReadAddress = {
        $fake.OnReadAddress = $null
        $fake.Replacement = $null
        $fake.Links[23] = $fake.Links[5].PSObject.Copy()
        $fake.Links[23].InterfaceIndex = 23
        $fake.Links.Remove(5)
        $fake.Adapter = $fake.Adapter.PSObject.Copy()
        $fake.Adapter.InterfaceIndex = $fake.Addresses[0].InterfaceIndex = 23
    }
    $prior = $fake.Journal
    Assert-Failure { Invoke-HotspotRecovery -PassThru } '仍需检查'
    Assert-Test ($fake.Journal -ceq $prior -and $fake.Addresses[0].InterfaceIndex -eq 23) "preserve gateway after mid-query move, reuse=$reuse"
    $fake.Addresses = @()
    Assert-Test ((Invoke-HotspotRecovery -PassThru) -ceq 'Completed' -and !$fake.Journal) 'retire after stable recheck'
}

# The stop request may be received after an affirmative consent. Observe
# actual mutating calls, not just the final state after compensating cleanup.
$shouldStop = { $fake.Checks++; return $fake.Cancelled }
$legacyRule = [pscustomobject]@{
    Name=[guid]::NewGuid().ToString('B'); DisplayName='DSH-Hotspot-DHCP'; Enabled='True'
    Action='Allow'; Direction='Inbound'; Profile='Any'; PolicyStoreSourceType='Local'; EdgeTraversalPolicy='Block'
}
$state = New-TestSession
$fake.Busy = @($occupied)
$fake.Legacy = @($legacyRule)
$fake.CancelDuringLookup = $true
$cancelled = $false
try { Enable-HotspotNetwork $state -ShouldStop $shouldStop -ConfirmIcsPause { $fake.Approved = $true; return $true } }
catch { $cancelled = $_.Exception.GetBaseException() -is [OperationCanceledException] }
Assert-Test ($cancelled -and $fake.Checks -and $fake.Cancelled -and !$fake.Changes.Count -and !$fake.Journal -and $state.Restored) 'cancel during a slow query prevents all network changes'
foreach ($checkpoint in 'PauseIcs','IcsPaused','SecondPause','Legacy','Address','AddressAdded','Nat','NatCreated','ForwardHotspot','ForwardUpstream','Rules','SecondRule') {
    $state = New-TestSession
    $fake.Busy = @($occupied)
    if ($checkpoint -eq 'Legacy') { $fake.Legacy = @($legacyRule) }
    if ($checkpoint -eq 'SecondPause') { $fake.IcsMode = 'ReclaimOnce' }
    $fake.OnJournal = {
        param($stage)
        if ($stage -eq $checkpoint -or ($checkpoint -eq 'SecondPause' -and $stage -eq 'PauseIcs' -and $fake.IcsStops -eq 1)) {
            $fake.BeforeCancel = $fake.Changes -join ','
            $fake.Cancelled = $true
        }
    }
    $stop = {
        if (!$fake.Cancelled -and $checkpoint -eq 'SecondRule' -and $fake.Rules.Count) {
            $fake.BeforeCancel = $fake.Changes -join ','
            $fake.Cancelled = $true
        }
        return $fake.Cancelled
    }
    Assert-Failure { Enable-HotspotNetwork $state -EnableDns -AllowIcsPause -ShouldStop $stop } '已取消启动热点'
    Assert-Test ($fake.Cancelled -and ($fake.Changes -join ',') -ceq $fake.BeforeCancel -and !$fake.Disabled.Count) "zero new changes after cancellation at $checkpoint"
    Assert-Test ($state.Restored -and !$fake.Journal -and !$fake.Rules.Count -and !$fake.Nat -and !$fake.Addresses.Count -and
        $fake.Links[5].Dhcp -eq 'Enabled' -and $fake.Links[5].Forwarding -eq 'Disabled' -and
        $fake.Links[9].Forwarding -eq 'Disabled' -and $fake.Ics -eq 'Running') "cancelled setup rolls back at $checkpoint"
}
Write-Output 'NetworkState offline tests passed.'
