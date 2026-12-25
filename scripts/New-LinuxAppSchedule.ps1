<#
.SYNOPSIS
  Creates an Azure Update Manager schedule that updates only the Linux packages you name.
.DESCRIPTION
  Covers apps installed from a vendor's apt, yum, dnf, or zypper repo. Creates a maintenance
  configuration, then a dynamic scope that picks up tagged Linux machines in one subscription.
  Your regular Critical plus Security schedule is not changed.

  No classification is selected on purpose. In Update Manager, named packages are installed in
  addition to the selected classifications, which means choosing Other would update everything.
.EXAMPLE
  ./New-LinuxAppSchedule.ps1 -ResourceGroupName rg-patching -Location eastus2 -TagValue Pilot `
      -PackageName 'docker-ce*', 'containerd.io', 'google-chrome-stable' -StartDateTime '2027-01-16 21:00' -WhatIf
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
    # Package names as apt or dnf shows them. A * at the end matches a family, such as docker-ce*
    [Parameter(Mandatory)] [string[]] $PackageName,
    [Parameter(Mandatory)] [string] $TagValue,
    [string] $TagName = 'PatchRing',
    # First run, in the time zone below.
    [Parameter(Mandatory)] [ValidatePattern('^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$')] [string] $StartDateTime,
    # Windows time zone name.
    [string] $TimeZone = 'Central Standard Time',
    # Other cadences: '2Months First Sunday', '6Weeks Saturday'
    [string] $RecurEvery = '3Months Third Saturday',
    # Between 01:30 and 03:55.
    [ValidateScript({ $_ -match '^\d{2}:\d{2}$' -and [timespan]$_ -ge [timespan]'01:30' -and [timespan]$_ -le [timespan]'03:55' })]
    [string] $Duration = '03:00',
    [ValidateSet('Never', 'IfRequired', 'Always')] [string] $RebootSetting = 'Never',
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_-]*$')] [string] $Name = 'mc-linux-apps',
    # Subscription for the schedule plus the machines. Defaults to the one you're signed in to.
    [string] $SubscriptionId
)
$ErrorActionPreference = 'Stop'
$api = '2023-04-01'

foreach ($package in $PackageName) {
    # A bare * would update the whole server.
    if ($package -notmatch '^[A-Za-z0-9][A-Za-z0-9.+_-]+\*?$') { throw "Not a usable package name: '$package'. Use at least two characters, with * only at the end." }
}
if (-not $SubscriptionId) { $SubscriptionId = (Get-AzContext).Subscription.Id }

function Send-Put([string] $Path, $Body) {
    $response = Invoke-AzRestMethod -Method PUT -Path "${Path}?api-version=$api" -Payload ($Body | ConvertTo-Json -Depth 10)
    if ($response.StatusCode -ge 400) {
        $message = try { ($response.Content | ConvertFrom-Json).error.message } catch { $response.Content }
        throw "HTTP $($response.StatusCode): $message"
    }
    $response.Content | ConvertFrom-Json
}

$configId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Maintenance/maintenanceConfigurations/$Name"
$config = @{
    location   = $Location
    properties = @{
        namespace           = 'Microsoft.Maintenance'
        visibility          = 'Custom'
        maintenanceScope    = 'InGuestPatch'
        extensionProperties = @{ InGuestPatchMode = 'User' }
        maintenanceWindow   = @{
            startDateTime = $StartDateTime
            duration      = $Duration
            recurEvery    = $RecurEvery
            timeZone      = $TimeZone
        }
        installPatches      = @{
            rebootSetting   = $RebootSetting
            linuxParameters = @{
                classificationsToInclude  = @()
                packageNameMasksToInclude = @($PackageName)
            }
        }
    }
}
$scope = @{
    properties = @{
        maintenanceConfigurationId = $configId
        filter                     = @{
            resourceTypes = @('Microsoft.Compute/virtualMachines', 'Microsoft.HybridCompute/machines')
            osTypes       = @('Linux')
            tagSettings   = @{ tags = @{ $TagName = @($TagValue) }; filterOperator = 'All' }
        }
    }
}

if (-not $PSCmdlet.ShouldProcess("Linux machines tagged $TagName=$TagValue", "Update $($PackageName -join ', ') every $RecurEvery at $($StartDateTime.Substring(11)) $TimeZone")) { return }

$saved = (Send-Put $configId $config).properties.installPatches.linuxParameters
# Stop before any machine is attached if Azure saved something broader than requested.
if (@($saved.classificationsToInclude | Where-Object { $_ }).Count -or @($saved.packageNameMasksToInclude).Count -ne $PackageName.Count) {
    throw "Azure saved different package filters than requested. No machines were attached. Review $Name in the portal."
}
$null = Send-Put "/subscriptions/$SubscriptionId/providers/Microsoft.Maintenance/configurationAssignments/$Name" $scope
[pscustomobject]@{ Schedule = $Name; Packages = $PackageName -join ', '; Machines = "$TagName=$TagValue"; Repeats = $RecurEvery; FirstRun = "$StartDateTime $TimeZone" }
