<#
.SYNOPSIS
  Rolls back one Windows KB, or moves one Linux package to an earlier version.
.DESCRIPTION
  Finds the affected machines in the last 30 days of Update Manager history, or takes
  the resource IDs you pass in. Uses Run Command, so no inbound ports are needed.
  Never reboots a machine. Asks before touching each one.
.EXAMPLE
  ./Undo-Patch.ps1 -KB 5034439 -WhatIf
.EXAMPLE
  ./Undo-Patch.ps1 -PackageName openssl -PackageVersion 3.0.2-0ubuntu1.15 -MachineId $vmId
.NOTES
  Run Command for Arc-enabled servers was in preview as of December 2026.
  Author: Shannon Eldridge-Kuehn
  Date:   December 2026
#>
#Requires -Version 7.2
#Requires -Modules Az.Accounts, Az.ResourceGraph, Az.Compute
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Windows')]
    [ValidatePattern('^(KB)?\d{6,8}$')] [string] $KB,

    [Parameter(Mandatory, ParameterSetName = 'Linux')]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9.+_-]*$')] [string] $PackageName,

    [Parameter(Mandatory, ParameterSetName = 'Linux')]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9.+_:~-]*$')] [string] $PackageVersion,

    # Azure VM or Arc-enabled server resource IDs. Leave out to search the install history.
    [string[]] $MachineId,
    [string[]] $SubscriptionId
)
$ErrorActionPreference = 'Stop'

if ($PSCmdlet.ParameterSetName -eq 'Windows') {
    $number = $KB -replace '^KB', ''
    $match = "tostring(properties.kbId) in~ ('$number', 'KB$number')"
    $commandId = 'RunPowerShellScript'
    $body = (Get-Content (Join-Path $PSScriptRoot 'remove-kb.ps1') -Raw).Replace('__KB__', $number)
    $action = "Uninstall KB$number"
}
else {
    $match = "tostring(properties.patchName) =~ '$PackageName' and isnotempty(tostring(properties.version))"
    $commandId = 'RunShellScript'
    $body = (Get-Content (Join-Path $PSScriptRoot 'downgrade-package.sh') -Raw).Replace('__PACKAGE__', $PackageName).Replace('__VERSION__', $PackageVersion)
    $action = "Downgrade $PackageName to $PackageVersion"
}

if (-not $MachineId) {
    $kql = @"
patchinstallationresources
| where type has 'softwarepatches'
| where $match
| where tostring(properties.installationState) =~ 'Installed'
| extend machineId = tostring(split(tolower(id), '/patchinstallationresults/')[0])
| summarize installs = count() by id = machineId
| order by id asc
"@
    $scope = if ($SubscriptionId) { @{ Subscription = $SubscriptionId } } else { @{ UseTenantScope = $true } }
    $result = Search-AzGraph -Query $kql -First 1000 @scope
    if ($result.SkipToken) { throw 'More than 1,000 machines matched. Narrow the search with -SubscriptionId.' }
    $MachineId = @($result.Data | ForEach-Object { $_.id })
}
if (-not $MachineId) {
    Write-Warning 'No matching machines in the last 30 days of history. Pass -MachineId for older installs.'
    return
}
Write-Verbose "$($MachineId.Count) machine(s) matched."

foreach ($id in $MachineId) {
    $parts = $id.Trim('/') -split '/'
    if ($parts.Count -ne 8) { Write-Warning "Skipping, not a machine resource ID: $id"; continue }
    if (-not $PSCmdlet.ShouldProcess($id, $action)) { continue }
    $output = $null
    try {
        $null = Set-AzContext -Subscription $parts[1]
        if ($parts[5] -eq 'Microsoft.HybridCompute') {
            $target = @{ ResourceGroupName = $parts[3]; MachineName = $parts[7] }
            $location = (Get-AzConnectedMachine -ResourceGroupName $parts[3] -Name $parts[7]).Location
            $run = New-AzConnectedMachineRunCommand @target -RunCommandName 'undo-patch' -Location $location -SourceScript $body
            $output = "$($run.InstanceViewOutput)`n$($run.InstanceViewError)".Trim()
        }
        else {
            $run = Invoke-AzVMRunCommand -ResourceGroupName $parts[3] -VMName $parts[7] -CommandId $commandId -ScriptString $body
            $output = ($run.Value.Message -join "`n").Trim()
        }
        # Both payloads print RESULT: when they finish. Without the marker, assume the worst.
        $status = if ($output -match 'RESULT: (\S+)') { $Matches[1] } else { 'Failed' }
    }
    catch {
        $status = 'Failed'
        $output = $_.Exception.Message
    }
    [pscustomobject]@{ Machine = $parts[7]; Status = $status; Output = $output }
}
