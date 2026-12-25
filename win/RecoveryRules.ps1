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
        if ($values.Count -ne 1) { throw $Reason }
        $value = [string]$values[0]
        if ($field -eq 'Program') {
            if (![string]::Equals($value, $Expected[$field], [StringComparison]::OrdinalIgnoreCase)) { throw $Reason }
        } elseif ($field -eq 'RemoteAddress' -and $Expected[$field] -eq '192.168.137.0/24' -and
                  $value -ceq '192.168.137.0/255.255.255.0') {
            # Some NetSecurity versions return the equivalent dotted subnet mask.
            continue
        } elseif (![string]::Equals($value, $Expected[$field], [StringComparison]::Ordinal)) {
            throw $Reason
        }
    }
}

function Get-HotspotRecoveryRules {
    param([string]$Id, [string[]]$Services, [string]$Alias, [string]$Program)
    if ($Id -cnotmatch '\A[0-9a-f]{32}\z') { throw '防火墙恢复记录中的会话编号无效。' }
    if (!$Services.Count) { return }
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
        $reason = "防火墙规则 $name 已变化或无法确认归属，未自动移除。"
        if ($found.Count -ne 1) { throw $reason }
        $rule = $found[0]
        Assert-HotspotRecoveryFields $rule @{
            Name=$name; DisplayName=$name; PolicyStoreSourceType='Local'; PolicyStoreSource='PersistentStore'
            Direction='Inbound'; Action='Allow'; Enabled='True'; Profile='Any'; EdgeTraversalPolicy='Block'
        } $reason
        if ($rule.Description -or $rule.Group -or $rule.Owner -or $rule.Platform -or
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
        Assert-HotspotRecoveryFields (Get-NetFirewallInterfaceFilter @filter) @{ InterfaceAlias=$Alias } $reason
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
    param([string]$Id, [string[]]$Services, [string]$Alias, [string]$Program)
    # Freshly validate the full set before the first removal. The InputObject
    # parameter set targets the retrieved local CIM object, without wildcard lookup.
    $rules = @(Get-HotspotRecoveryRules -Id $Id -Services $Services -Alias $Alias -Program $Program)
    foreach ($rule in $rules) {
        Remove-NetFirewallRule -InputObject $rule -Confirm:$false -ErrorAction Stop | Out-Null
    }
}
