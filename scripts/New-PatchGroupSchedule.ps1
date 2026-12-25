<#
.SYNOPSIS
  Creates an Azure Update Manager schedule for one patch group.
.DESCRIPTION
  Creates a maintenance configuration, then a dynamic scope that picks up every machine with
  the patch group's tag in one subscription. Run once per patch group, per operating system.
  Running again with the same name updates the schedule.
.EXAMPLE
  ./New-PatchGroupSchedule.ps1 -ResourceGroupName rg-patching -Location eastus2 -PatchGroup Pilot -OSType Windows `
      -StartDateTime '2027-01-16 22:00' -RecurEvery 'Month Third Saturday' -WhatIf
.EXAMPLE
  ./New-PatchGroupSchedule.ps1 -ResourceGroupName rg-patching -Location eastus2 -PatchGroup Production -OSType Windows `
      -StartDateTime '2027-01-23 22:00' -RecurEvery 'Month Fourth Saturday' -Exclude 5034439
.NOTES
  Author: Shannon Eldridge-Kuehn
  Date:   December 2026
#>
#Requires -Version 7.2
#Requires -Modules Az.Accounts
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $ResourceGroupName,
    [Parameter(Mandatory)] [string] $Location,
    [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9 ._-]+$')] [string] $PatchGroup,
    [Parameter(Mandatory)] [ValidateSet('Windows', 'Linux')] [string] $OSType,
    # First run, in the time zone below.
    [Parameter(Mandatory)] [ValidatePattern('^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$')] [string] $StartDateTime,
    # Other cadences: '2Weeks Saturday', 'Month Second Tuesday Offset4'
    [Parameter(Mandatory)] [string] $RecurEvery,
    # Windows time zone name.
    [string] $TimeZone = 'Central Standard Time',
    # Between 01:30 and 03:55.
    [ValidateScript({ $_ -match '^\d{2}:\d{2}$' -and [timespan]$_ -ge [timespan]'01:30' -and [timespan]$_ -le [timespan]'03:55' })]
    [string] $Duration = '03:55',
    [string[]] $Classification = @('Critical', 'Security'),
    # KB numbers for Windows, package names for Linux.
    [string[]] $Exclude = @(),
    [ValidateSet('IfRequired', 'Never', 'Always')] [string] $RebootSetting = 'IfRequired',
    [string] $TagName = 'PatchRing',
    # Defaults to mc-<patch group>-<os>.
    [string] $Name,
    # Subscription for the schedule plus the machines. Defaults to the one you're signed in to.
    [string] $SubscriptionId
)
$ErrorActionPreference = 'Stop'
$api = '2023-04-01'

$allowed = if ($OSType -eq 'Windows') { 'Critical', 'Security', 'UpdateRollup', 'FeaturePack', 'ServicePack', 'Definition', 'Tools', 'Updates' } else { 'Critical', 'Security', 'Other' }
# With no classification or package named, Azure would install everything.
$unknown = @($Classification | Where-Object { $_ -notin $allowed })
if (-not $Classification -or $unknown) { throw "Classification must be one or more of: $($allowed -join ', ')" }
if (-not $Name) { $Name = "mc-$PatchGroup-$OSType".ToLowerInvariant() -replace '[^a-z0-9-]', '-' }
if (-not $SubscriptionId) { $SubscriptionId = (Get-AzContext).Subscription.Id }

function Send-Put([string] $Path, $Body) {
    $response = Invoke-AzRestMethod -Method PUT -Path "${Path}?api-version=$api" -Payload ($Body | ConvertTo-Json -Depth 10)
    if ($response.StatusCode -ge 400) {
        $message = try { ($response.Content | ConvertFrom-Json).error.message } catch { $response.Content }
        throw "HTTP $($response.StatusCode): $message"
    }
}

$patches = @{ rebootSetting = $RebootSetting }
if ($OSType -eq 'Windows') {
    $patches.windowsParameters = @{ classificationsToInclude = @($Classification); kbNumbersToExclude = @($Exclude -replace '^KB', '') }
}
else {
    $patches.linuxParameters = @{ classificationsToInclude = @($Classification); packageNameMasksToExclude = @($Exclude) }
}
$configId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Maintenance/maintenanceConfigurations/$Name"
$config = @{
    location   = $Location
    properties = @{
        namespace           = 'Microsoft.Maintenance'
        visibility          = 'Custom'
        maintenanceScope    = 'InGuestPatch'
        extensionProperties = @{ InGuestPatchMode = 'User' }
        maintenanceWindow   = @{ startDateTime = $StartDateTime; duration = $Duration; recurEvery = $RecurEvery; timeZone = $TimeZone }
        installPatches      = $patches
    }
}
$scope = @{
    properties = @{
        maintenanceConfigurationId = $configId
        filter                     = @{
            resourceTypes = @('Microsoft.Compute/virtualMachines', 'Microsoft.HybridCompute/machines')
            osTypes       = @($OSType)
            tagSettings   = @{ tags = @{ $TagName = @($PatchGroup) }; filterOperator = 'All' }
        }
    }
}

if (-not $PSCmdlet.ShouldProcess("$OSType machines tagged $TagName=$PatchGroup", "Install $($Classification -join ', ') updates, $RecurEvery at $($StartDateTime.Substring(11)) $TimeZone")) { return }
Send-Put $configId $config
Send-Put "/subscriptions/$SubscriptionId/providers/Microsoft.Maintenance/configurationAssignments/$Name" $scope
[pscustomobject]@{ Schedule = $Name; Machines = "$OSType, $TagName=$PatchGroup"; Installs = $Classification -join ', '; Repeats = $RecurEvery; FirstRun = "$StartDateTime $TimeZone" }
