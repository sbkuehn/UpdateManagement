<#
.SYNOPSIS
  Runs the queries in this repo and saves each result as a dated CSV.
.DESCRIPTION
  Azure Resource Graph keeps patch install history for 30 days. Schedule this script
  at least every two weeks to build a record that outlasts the retention window.

  Also works as a runbook on a Hybrid Runbook Worker. Put the queries folder on a share, then
  pass its path as QueryFolder. The worker's managed identity needs Reader.
.EXAMPLE
  ./Export-PatchCompliance.ps1 -OutputFolder ./reports
.EXAMPLE
  ./Export-PatchCompliance.ps1 -OutputFolder ./reports -SubscriptionId $subA, $subB -Query installed-updates
.EXAMPLE
  ./Export-PatchCompliance.ps1 -OutputFolder ./reports -PatchGroup Pilot -Query missing-updates
.NOTES
  Author: Shannon Eldridge-Kuehn
  Date:   December 2026
#>
#Requires -Version 5.1
#Requires -Modules Az.Accounts, Az.ResourceGraph
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $OutputFolder,
    # Leave out to query every subscription you can read in the current tenant.
    [string[]] $SubscriptionId,
    # Query file names without the extension. Defaults to all of them.
    [string[]] $Query,
    # Only machines whose PatchRing tag has this value.
    [ValidatePattern('^[A-Za-z0-9 ._-]*$')] [string] $PatchGroup,
    [string] $QueryFolder = (Join-Path $PSScriptRoot '../queries')
)
$ErrorActionPreference = 'Stop'

if (-not (Get-AzContext)) {
    # No one is signed in, which is normal for a runbook. Use the managed identity.
    try { $null = Connect-AzAccount -Identity }
    catch { throw 'Not signed in. Run Connect-AzAccount first, or use a machine with a managed identity.' }
}

$files = @(Get-ChildItem -Path $QueryFolder -Filter '*.kql' | Sort-Object Name)
if ($Query) {
    $unknown = @($Query | Where-Object { $_ -notin $files.BaseName })
    if ($unknown) { throw "Unknown query: $($unknown -join ', '). Choose from: $($files.BaseName -join ', ')" }
    $files = @($files | Where-Object { $_.BaseName -in $Query })
}
if (-not $files) { throw "No .kql files found in $QueryFolder" }

$scope = if ($SubscriptionId) { @{ Subscription = $SubscriptionId } } else { @{ UseTenantScope = $true } }
$null = New-Item -ItemType Directory -Path $OutputFolder -Force
$stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHHmmZ')

foreach ($file in $files) {
    $text = Get-Content -Path $file.FullName -Raw
    if ($PatchGroup) { $text += "`n| where patchGroup =~ '$PatchGroup'" }
    $rows = [System.Collections.Generic.List[object]]::new()
    $skipToken = $null
    do {
        $page = @{ Query = $text; First = 1000 } + $scope
        if ($skipToken) { $page.SkipToken = $skipToken }
        $result = Search-AzGraph @page
        foreach ($row in $result.Data) { $rows.Add($row) }
        $skipToken = $result.SkipToken
    } while ($skipToken)

    $path = Join-Path $OutputFolder "$($file.BaseName)$(if ($PatchGroup) { "_$PatchGroup" })_$stamp.csv"
    if ($rows.Count) {
        $rows | Export-Csv -Path $path -NoTypeInformation
    }
    else {
        # An empty result is still evidence, so record that the query ran.
        Set-Content -Path $path -Value "No rows returned at $stamp"
    }
    [pscustomobject]@{ Query = $file.BaseName; Rows = $rows.Count; File = $path }
}
