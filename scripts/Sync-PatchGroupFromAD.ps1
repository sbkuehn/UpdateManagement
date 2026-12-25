<#
.SYNOPSIS
  Copies Active Directory group membership to patch group tags in Azure.
.DESCRIPTION
  Azure Update Manager can't read AD groups, but its dynamic scopes can filter on tags. This
  script reads the members of each AD group in a CSV, nested groups included, then sets the
  matching tag on the Azure VM or Arc-enabled server. AD stays the place you manage groups.

  ReportOnly is on by default: the first run lists what would change without changing a tag.
  A server in two mapped groups is reported, never guessed at. A server that has left every
  group keeps its tag unless you pass ClearRemoved, because clearing the tag stops patching.
.EXAMPLE
  ./Sync-PatchGroupFromAD.ps1 -MapPath ./ad-groups.csv
.EXAMPLE
  ./Sync-PatchGroupFromAD.ps1 -MapPath ./ad-groups.csv -ReportOnly $false
.NOTES
  Runtime:  Windows PowerShell 5.1 or later on a domain-joined machine, such as a Hybrid Runbook Worker
  Modules:  ActiveDirectory (RSAT), Az.Accounts, Az.ResourceGraph, Az.Resources
  Access:   Read in AD, plus Reader and Tag Contributor in Azure
  Author:   Shannon Eldridge-Kuehn
  Date:     December 2026
#>
#Requires -Version 5.1
#Requires -Modules ActiveDirectory, Az.Accounts, Az.ResourceGraph, Az.Resources
param(
    # CSV with the columns adGroup, patchGroup
    [Parameter(Mandatory = $true)] [string] $MapPath,
    [ValidatePattern('^[A-Za-z0-9 ._-]+$')] [string] $TagName = 'PatchRing',
    [string[]] $SubscriptionId,
    [bool] $ReportOnly = $true,
    # Remove the tag from servers that are no longer in any mapped group.
    [bool] $ClearRemoved = $false
)
$ErrorActionPreference = 'Stop'

function New-Result($Server, $PatchGroup, $Status, $Detail) {
    [pscustomobject]@{ Server = $Server; PatchGroup = $PatchGroup; Status = $Status; Detail = $Detail }
}

$map = @(Import-Csv -Path $MapPath)
if (-not $map) { throw 'The CSV has no rows.' }
foreach ($row in $map) {
    if (-not $row.adGroup -or "$($row.patchGroup)" -notmatch '^[A-Za-z0-9 ._-]+$') { throw "Each row needs adGroup plus patchGroup. Check: '$($row.adGroup)', '$($row.patchGroup)'" }
}

# 1. Read every group first. If one can't be read, stop before any tag changes.
$wanted = @{}
foreach ($row in $map) {
    $dn = (Get-ADGroup -Identity $row.adGroup).DistinguishedName
    $safe = $dn.Replace('\', '\5c').Replace('*', '\2a').Replace('(', '\28').Replace(')', '\29')
    # This matching rule includes members of nested groups.
    foreach ($computer in Get-ADComputer -LDAPFilter "(memberOf:1.2.840.113556.1.4.1941:=$safe)" -Properties DNSHostName) {
        if (-not $computer.Enabled) { continue }
        $key = "$(if ($computer.DNSHostName) { $computer.DNSHostName } else { $computer.Name })".ToLowerInvariant()
        if (-not $wanted.ContainsKey($key)) { $wanted[$key] = @() }
        $wanted[$key] = @($wanted[$key] + $row.patchGroup | Sort-Object -Unique)
    }
}

# 2. Read every machine from Azure.
if (-not (Get-AzContext)) {
    # No one is signed in, which is normal for a runbook. Use the managed identity.
    try { $null = Connect-AzAccount -Identity }
    catch { throw 'Not signed in. Run Connect-AzAccount first, or use a machine with a managed identity.' }
}
$kql = @"
resources
| where type in~ ('microsoft.compute/virtualmachines', 'microsoft.hybridcompute/machines')
| extend isArc = type =~ 'microsoft.hybridcompute/machines'
| project id, name, current = tostring(tags['$TagName']),
    fqdn = iff(isArc, iff(isnotempty(properties.adFqdn), tostring(properties.adFqdn), tostring(properties.dnsFqdn)), ''),
    computerName = iff(isArc, '', tostring(properties.osProfile.computerName))
| order by id asc
"@
if ($SubscriptionId) { $scope = @{ Subscription = $SubscriptionId } } else { $scope = @{ UseTenantScope = $true } }
$byName = @{}
$skipToken = $null
do {
    $page = @{ Query = $kql; First = 1000 } + $scope
    if ($skipToken) { $page.SkipToken = $skipToken }
    $result = Search-AzGraph @page
    foreach ($machine in $result.Data) {
        # Arc reports a full name. Azure VMs only report the short one.
        $key = "$(if ($machine.fqdn -like '*.*') { $machine.fqdn } elseif ($machine.computerName) { $machine.computerName } else { $machine.name })".ToLowerInvariant()
        $byName[$key] = @(@($byName[$key]) + $machine | Where-Object { $_ })
    }
    $skipToken = $result.SkipToken
} while ($skipToken)

# 3. Compare the two, then update tags.
$results = New-Object System.Collections.Generic.List[object]
$handled = @{}
$shortCounts = @{}
foreach ($server in $wanted.Keys) { $shortCounts[$server.Split('.')[0]]++ }

foreach ($server in $wanted.Keys | Sort-Object) {
    $short = $server.Split('.')[0]
    $found = @($byName[$server] | Where-Object { $_ })
    if (-not $found) { $found = @($byName[$short] | Where-Object { $_ }) }
    foreach ($machine in $found) { $handled[$machine.id] = $true }
    $groups = @($wanted[$server])

    if (-not $found) { $results.Add((New-Result $server ($groups -join ', ') 'NotInAzure' 'Not an Azure VM or Arc-enabled server that this account can see')); continue }
    if ($found.Count -gt 1 -or ($found[0].fqdn -notlike '*.*' -and $shortCounts[$short] -gt 1)) { $results.Add((New-Result $server ($groups -join ', ') 'Ambiguous' "More than one machine is named $short")); continue }
    if ($groups.Count -gt 1) { $results.Add((New-Result $server ($groups -join ', ') 'Conflict' "In more than one patch group. The tag is still '$($found[0].current)'")); continue }

    $target = $groups[0]
    if ($found[0].current -ceq $target) { $results.Add((New-Result $server $target 'Current' '')); continue }
    $change = "Was '$($found[0].current)'"
    if ($ReportOnly) { $results.Add((New-Result $server $target 'NeedsTag' $change)); continue }
    try {
        $null = Update-AzTag -ResourceId $found[0].id -Tag @{ $TagName = $target } -Operation Merge
        $results.Add((New-Result $server $target 'Tagged' $change))
    }
    catch { $results.Add((New-Result $server $target 'Failed' $_.Exception.Message)) }
}

# 4. Look for tagged servers that have left every group.
$managed = @($map.patchGroup)
foreach ($machine in $byName.Values | ForEach-Object { $_ }) {
    if ($handled[$machine.id] -or $machine.current -notin $managed) { continue }
    $short = "$(if ($machine.fqdn) { $machine.fqdn } elseif ($machine.computerName) { $machine.computerName } else { $machine.name })".Split('.')[0]
    # Skip machines that aren't in AD. They were tagged some other way, such as the CSV.
    if ($short -notmatch '^[A-Za-z0-9_-]+$' -or -not (Get-ADComputer -Filter "Name -eq '$short'")) { continue }
    if ($ReportOnly -or -not $ClearRemoved) { $results.Add((New-Result $short $machine.current 'NoLongerInGroup' 'The tag is still on, so the server is still patched')); continue }
    try {
        $null = Update-AzTag -ResourceId $machine.id -Tag @{ $TagName = $machine.current } -Operation Delete
        $results.Add((New-Result $short $machine.current 'Cleared' 'No longer in a patch group'))
    }
    catch { $results.Add((New-Result $short $machine.current 'Failed' $_.Exception.Message)) }
}

$results
$failed = @($results | Where-Object { $_.Status -eq 'Failed' })
if ($failed) { throw "$($failed.Count) tag update(s) failed: $($failed.Server -join ', ')" }
