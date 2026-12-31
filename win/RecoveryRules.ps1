#requires -Version 5.1
# Validate recovered firewall objects against Add-HotspotRule in NetworkState.ps1.
# Dot-sourcing has no side effects. The caller owns the recovery record and lock.
function Assert-HotspotRecoveryFields {
    param($Item, [hashtable]$Expected, [string]$Reason)
    if ($null -eq $Item -or @($Item).Count -ne 1) { throw $Reason }
    foreach ($field in $Expected.Keys) {
        # Several filters expose arrays. A multi-value filter is not equivalent
        # to one that contains just the recorded alias, port or address.
        $values = @($Item.$field)
        if ($values.Count -ne 1) { throw "$Reason ($field)" }
        $value = [string]$values[0]
        if ($field -eq 'Program') {
            if (![string]::Equals($value, $Expected[$field], [StringComparison]::OrdinalIgnoreCase)) { throw "$Reason ($field)" }
        } elseif ($field -eq 'RemoteAddress' -and $Expected[$field] -eq '192.168.137.0/24' -and
                  $value -ceq '192.168.137.0/255.255.255.0') {
            # Some NetSecurity versions return the equivalent dotted subnet mask.
            continue
        } elseif (![string]::Equals($value, $Expected[$field], [StringComparison]::Ordinal)) {
            throw "$Reason ($field)"
        }
    }
}

# NetSecurity can return the decimal NET_LUID instead of the friendly name
# after the Wi-Fi Direct miniport goes offline. This is NOT an ifIndex.
function Resolve-HotspotInterfaceAlias([uint64]$Luid) {
    if (!('HotspotIpHelper' -as [type])) {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class HotspotIpHelper {
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("iphlpapi.dll", ExactSpelling=true, CharSet=CharSet.Unicode)]
    private static extern uint ConvertInterfaceLuidToAlias(ref ulong luid, StringBuilder alias, UIntPtr length);

    public static string GetAlias(ulong luid) {
        var alias = new StringBuilder(257); // NDIS_IF_MAX_STRING_SIZE + 1
        return ConvertInterfaceLuidToAlias(ref luid, alias, (UIntPtr)257) == 0 ? alias.ToString() : null;
    }
}
'@
    }
    return [HotspotIpHelper]::GetAlias($Luid)
}

function Test-HotspotRuleBinding($Filter, [string]$Alias, [string]$NetLuid) {
    if (@($Filter).Count -ne 1 -or @($Filter.InterfaceAlias).Count -ne 1) { return $false }
    $actual = [string]@($Filter.InterfaceAlias)[0]
    if ([string]::Equals($actual, $Alias, [StringComparison]::Ordinal)) { return $true }
    [uint64]$number = 0
    if ($actual -cnotmatch '\A[1-9][0-9]{0,19}\z' -or ![uint64]::TryParse($actual, [ref]$number) -or
        ($NetLuid -and $actual -cne $NetLuid)) { return $false }

    # Older journals contain only an alias. Never accept an unresolved number
    # for them, nor a number that Windows now maps to a different adapter.
    $resolved = Resolve-HotspotInterfaceAlias $number
    if (!$resolved) { return ($actual -ceq $NetLuid) }
    return [string]::Equals($resolved, $Alias, [StringComparison]::Ordinal)
}

function Get-HotspotRecoveryRules {
    param([string]$Id, [string[]]$Services, [string]$Alias, [string]$Program, [string]$NetLuid)
    if ($Id -cnotmatch '\A[0-9a-f]{32}\z') { throw '防火墙恢复记录中的会话编号无效。' }
    if (!$Services.Count) { return }
    [uint64]$number = 0
    if ($NetLuid -and ($NetLuid -cnotmatch '\A[1-9][0-9]{0,19}\z' -or ![uint64]::TryParse($NetLuid, [ref]$number))) {
        throw '防火墙恢复记录中的网卡标识无效。'
    }
    if ([string]::IsNullOrWhiteSpace($Alias) -or $Alias -in @('Any','*') -or $Alias -match '[\x00-\x1F]' -or
        $Program -cnotmatch '\A[A-Za-z]:\\[^:*?"<>|\x00-\x1F]+\z' -or
        ![string]::Equals([IO.Path]::GetFullPath($Program), $Program, [StringComparison]::OrdinalIgnoreCase)) {
        throw '防火墙恢复记录缺少明确的网卡名称或程序路径。'
    }

    $ports = @{ DHCP='67'; DNS='53'; Proxy='8080' }
    $seen = @{}
    foreach ($service in $Services) {
        if ($service -cnotmatch '\A(DHCP|DNS|Proxy)\z' -or $seen.ContainsKey($service)) {
            throw '防火墙恢复记录包含未知或重复的服务。'
        }
        $seen[$service] = $true
    }

    # Wildcard only for a read, so an already removed rule is a normal case.
    # Never select by DisplayName or accept an alias as a wildcard pattern.
    $candidates = @(Get-NetFirewallRule -PolicyStore PersistentStore -Name "DSH-$Id-*" -ErrorAction Stop)
    $verified = @()
    foreach ($service in $Services) {
        $name = "DSH-$Id-$service"
        $found = @($candidates | Where-Object { $_.Name -eq $name })
        if (!$found.Count) { continue }
        $reason = "上次热点的 $service 防火墙规则已变化或无法确认归属，已保留。"
        if ($found.Count -ne 1) { throw $reason }
        $rule = $found[0]
        Assert-HotspotRecoveryFields $rule @{
            Name=$name; DisplayName=$name; PolicyStoreSourceType='Local'; PolicyStoreSource='PersistentStore'
            Direction='Inbound'; Action='Allow'; Enabled='True'; Profile='Any'; EdgeTraversalPolicy='Block'
        } $reason
        if ($rule.Description -or $rule.Group -or $rule.Owner -or $rule.Platform -or $rule.PolicyAppId -or
            $rule.RemoteDynamicKeywordAddresses -or [string]$rule.LocalOnlyMapping -eq 'True' -or
            [string]$rule.LooseSourceMapping -eq 'True') { throw $reason }

        $port = @{ Protocol='UDP'; LocalPort=$ports[$service]; RemotePort='Any' }
        $address = @{ LocalAddress='192.168.137.1'; RemoteAddress='192.168.137.0/24' }
        if ($service -eq 'DHCP') {
            $port.RemotePort = '68'
            $address = @{ LocalAddress='Any'; RemoteAddress='Any' }
        } elseif ($service -eq 'Proxy') {
            $port.Protocol = 'TCP'
        }

        $filter = @{ AssociatedNetFirewallRule=$rule; ErrorAction='Stop' }
        $portFilter = Get-NetFirewallPortFilter @filter
        Assert-HotspotRecoveryFields $portFilter $port $reason
        if (($portFilter.IcmpType -and $portFilter.IcmpType -ne 'Any') -or
            ($portFilter.DynamicTarget -and $portFilter.DynamicTarget -ne 'Any')) { throw $reason }
        Assert-HotspotRecoveryFields (Get-NetFirewallAddressFilter @filter) $address $reason
        $binding = Get-NetFirewallInterfaceFilter @filter
        if (!(Test-HotspotRuleBinding $binding $Alias $NetLuid)) { throw "$reason 请核对网卡绑定。" }
        Assert-HotspotRecoveryFields (Get-NetFirewallInterfaceTypeFilter @filter) @{ InterfaceType='Any' } $reason
        $app = Get-NetFirewallApplicationFilter @filter
        Assert-HotspotRecoveryFields $app @{ Program=$Program } $reason
        if ($app.Package -or $app.PolicyAppId) { throw $reason }
        Assert-HotspotRecoveryFields (Get-NetFirewallServiceFilter @filter) @{ Service='Any' } $reason
        $security = Get-NetFirewallSecurityFilter @filter
        Assert-HotspotRecoveryFields $security @{
            Authentication='NotRequired'; Encryption='NotRequired'; LocalUser='Any'
            RemoteUser='Any'; RemoteMachine='Any'
        } $reason
        if ([string]$security.OverrideBlockRules -eq 'True') { throw $reason }
        $verified += $rule
    }

    # Publish no partial result if a later rule failed inspection.
    return $verified
}

function Remove-HotspotRecoveryRules {
    param([string]$Id, [string[]]$Services, [string]$Alias, [string]$Program, [string]$NetLuid, [scriptblock]$ShouldStop)
    # Freshly validate the full set before the first removal. The InputObject
    # parameter set targets the retrieved local CIM object, without wildcard lookup.
    $rules = @(Get-HotspotRecoveryRules -Id $Id -Services $Services -Alias $Alias -Program $Program -NetLuid $NetLuid)
    foreach ($rule in $rules) {
        if ($ShouldStop) { Assert-HotspotStartAllowed $ShouldStop }
        Remove-NetFirewallRule -InputObject $rule -Confirm:$false -ErrorAction Stop | Out-Null
    }
}
