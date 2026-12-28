#requires -Version 5.1
# Exercise the production wait loop, including the gap between first Up and
# network setup. Stop at the boundary. No real network or publisher is used.
$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..\win'
. (Join-Path $root 'Common.ps1')
. (Join-Path $root 'Upstream.ps1')
. (Join-Path $root 'Wireless.ps1')
Add-Type -TypeDefinition 'public static class DshDhcp { public static void CheckLeaseFile(string dir) {} }'
$tree = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Activate-Hotspot.ps1'),[ref]$null,[ref]$null)
$fn = $tree.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-SharingSession' }, $false)
. ([scriptblock]::Create($fn.Extent.Text))
function Assert-HotspotRadio {}
function Set-HostStatus($Phase, $Message) {}
function Get-HotspotWlanFailureCode { return '' }
function New-HotspotPublisher($Options) { return $script:publisher }
function Get-HotspotUplink($Alias) { return $script:uplink }
function Test-HostStop { return ($script:scenario -eq 'Cancel' -and $script:poll -ge 2) }
function Start-Sleep($Milliseconds) {
    if ($Milliseconds -eq 500) { $script:poll++ }
    if ($Milliseconds -eq 1200) { $script:settled = $true }
    if ($script:poll -gt 30) { throw 'Wait exceeded 30 polls' }
}
function Get-NetAdapter {
    param([switch]$IncludeHidden, $ErrorAction)
    if (!$IncludeHidden) { throw 'Missing hidden adapters' }
    [pscustomobject]@{Status='Up'; HardwareInterface=$true; InterfaceDescription='Wi-Fi Direct Virtual Adapter'}
    [pscustomobject]@{Status='Up'; HardwareInterface=$true; InterfaceDescription='无线网卡'}
    if ($script:scenario -eq 'Busy') { $script:other; return }
    if ($script:publisher.Status -ne 'Started') { return }
    if ($script:scenario -eq 'Late' -and $script:poll -lt 30) { return }
    if ($script:scenario -eq 'Timeout' -or $script:scenario -eq 'Cancel') { return }
    if ($script:settled -and $script:scenario -eq 'Removed') { return }
    $item = $script:wfd.PSObject.Copy()
    if ($script:scenario -eq 'NoIds') { $item.PnPDeviceID = '' }
    if ($script:scenario -eq 'NoGuid') { $item.InterfaceGuid = '' }
    if ($script:settled -and $script:scenario -eq 'ReusedIndex') { $item.InterfaceGuid = $script:other.InterfaceGuid }
    $item
    if ($script:scenario -eq 'Two' -or ($script:settled -and $script:scenario -eq 'SecondAfterUp')) { $script:other }
}
function New-HotspotNetworkState($HotspotIndex, $UpstreamIndex) {
    $script:selected = $HotspotIndex
    throw 'selection-only'
}
$script:uplink = [pscustomobject]@{Index=55;Address='192.0.2.2';Name='test';Dns=@('192.0.2.53');Mtu=1492}
$script:wfd = [pscustomobject]@{
    Status='Up';ifIndex=71;InterfaceGuid=[guid]::NewGuid();InterfaceDescription='Carte virtuelle'
    PnPDeviceID='vwifimp_wfd\sample'; HardwareInterface=$false
}
$script:other = [pscustomobject]@{Status='Up';ifIndex=72;InterfaceGuid=[guid]::NewGuid();ComponentID='vwifimp_wfd'}
$options = Get-HotspotSettings -Fresh
$cases = @{
    Late='selection-only'; Busy='已有|占用'; Two='多块'; NoIds='没有启动'; Timeout='没有启动'; Cancel=''
    Removed='变化|已断开'; ReusedIndex='变化'; SecondAfterUp='多块'; NoGuid='身份|标识'
}
foreach ($script:scenario in $cases.Keys) {
    $script:poll = 0
    $script:selected = 0
    $script:settled = $false
    $script:publisher = [pscustomobject]@{Status='Created'}
    $script:publisher | Add-Member ScriptMethod Start { $this.Status='Started' }
    $script:publisher | Add-Member ScriptMethod Stop { $this.Status='Stopped' }
    $failure = ''
    try { $null = Invoke-SharingSession $script:uplink $options } catch { $failure = $_.Exception.Message }
    if ($failure -notmatch $cases[$script:scenario] -or ($script:scenario -eq 'Cancel' -and $failure)) {
        throw "Unexpected outcome for $script:scenario - $failure"
    }
    if ($script:scenario -eq 'Late') {
        if ($script:poll -ne 30 -or $script:selected -ne 71) { throw 'Late adapter missed at final poll' }
    } elseif ($script:selected) { throw "Unexpected adapter selection during $script:scenario" }
    if ($script:scenario -in 'Timeout','NoIds' -and $script:poll -ne 30) { throw 'Wait bound changed' }
    if ($script:publisher.Status -eq 'Started') { throw 'Leaked publisher' }
}
Write-Output "Wi-Fi Direct wait and ownership checks passed ($($cases.Count) simulations)."
