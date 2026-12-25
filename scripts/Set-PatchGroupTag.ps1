<#
.SYNOPSIS
  Tags Azure VMs or Arc-enabled servers with a patch group from a CSV.
.DESCRIPTION
  An Azure Update Manager dynamic scope can filter on the tag, so group membership
  follows the tag instead of a hard-coded server list. Other tags are left alone.
.EXAMPLE
  ./Set-PatchGroupTag.ps1 -Path ../patch-groups.example.csv -WhatIf
.NOTES
  Author: Shannon Eldridge-Kuehn
  Date:   December 2026
#>
#Requires -Version 7.2
#Requires -Modules Az.Accounts, Az.ResourceGraph, Az.Resources
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $Path,
    [string] $TagName = 'PatchRing',
    [string[]] $SubscriptionId
)
$ErrorActionPreference = 'Stop'

$scope = if ($SubscriptionId) { @{ Subscription = $SubscriptionId } } else { @{ UseTenantScope = $true } }

foreach ($row in Import-Csv -Path $Path) {
    $name = "$($row.machineName)".Trim()
    $group = "$($row.patchGroup)".Trim()
    if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$' -or -not $group) {
        Write-Warning "Skipping a row with a missing or invalid value: '$name', '$group'"
        continue
    }
    $kql = "resources | where type in~ ('microsoft.compute/virtualmachines', 'microsoft.hybridcompute/machines') | where name =~ '$name' | project id"
    $found = @((Search-AzGraph -Query $kql @scope).Data)
    if ($found.Count -ne 1) {
        Write-Warning "Skipping '$name': expected 1 machine, found $($found.Count)"
        continue
    }
    if ($PSCmdlet.ShouldProcess($found[0].id, "Set tag $TagName=$group")) {
        $null = Update-AzTag -ResourceId $found[0].id -Tag @{ $TagName = $group } -Operation Merge
        [pscustomobject]@{ Machine = $name; Tag = $TagName; Value = $group }
    }
}
