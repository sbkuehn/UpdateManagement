<#
.SYNOPSIS
  Installs or updates a published app on every machine in a patch group.
.DESCRIPTION
  Finds Azure VMs plus Arc-enabled servers by tag, skips any that can't take the app, starts
  the installs, then waits for the results. Other apps already on a machine are left alone.
  This installs the app on every machine it targets, including ones that never had the app.
.EXAMPLE
  ./Deploy-App.ps1 -GalleryResourceGroupName rg-apps -GalleryName appGallery -Name 7Zip -Version 24.9.0 -TagValue Pilot -WhatIf
.EXAMPLE
  ./Deploy-App.ps1 -GalleryResourceGroupName rg-apps -GalleryName appGallery -Name 7Zip -Version 24.9.0 -MachineId $vmId
.NOTES
  VM Applications for Arc-enabled servers were in preview as of December 2026.
  Author: Shannon Eldridge-Kuehn
  Date:   December 2026
#>
#Requires -Version 7.2
#Requires -Modules Az.Accounts, Az.ResourceGraph
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High', DefaultParameterSetName = 'Tag')]
param(
    [Parameter(Mandatory)] [string] $GalleryResourceGroupName,
    [Parameter(Mandatory)] [string] $GalleryName,
    [Parameter(Mandatory)] [string] $Name,
    [Parameter(Mandatory)] [ValidatePattern('^\d+\.\d+\.\d+$')] [string] $Version,

    [Parameter(ParameterSetName = 'Tag')]
    [ValidatePattern('^[A-Za-z0-9 ._-]+$')] [string] $TagName = 'PatchRing',
    [Parameter(Mandatory, ParameterSetName = 'Tag')]
    [ValidatePattern('^[A-Za-z0-9 ._-]+$')] [string] $TagValue,

    [Parameter(Mandatory, ParameterSetName = 'Id')]
    [ValidatePattern('^/subscriptions/[^/'']+/resourceGroups/[^/'']+/providers/(Microsoft\.Compute/virtualMachines|Microsoft\.HybridCompute/machines)/[^/'']+$')]
    [string[]] $MachineId,

    # Defaults to the subscription you're signed in to.
    [string] $GallerySubscriptionId,
    [string[]] $SubscriptionId,
    [ValidateRange(1, 1440)] [int] $TimeoutMinutes = 60,
    [ValidateRange(0, 600)] [int] $PollSeconds = 20
)
$ErrorActionPreference = 'Stop'
$vmApi = '2024-07-01'
$arcApi = '2026-09-01'
$galleryApi = '2024-03-03'

function Invoke-Arm([string] $Method, [string] $Path, $Body, [switch] $AllowNotFound) {
    $call = @{ Method = $Method; Path = $Path }
    if ($Body) { $call.Payload = $Body | ConvertTo-Json -Depth 20 }
    $response = Invoke-AzRestMethod @call
    if ($AllowNotFound -and $response.StatusCode -eq 404) { return $null }
    if ($response.StatusCode -ge 400) {
        $message = try { ($response.Content | ConvertFrom-Json).error.message } catch { $response.Content }
        throw "HTTP $($response.StatusCode): $message"
    }
    if ($response.Content) { $response.Content | ConvertFrom-Json }
}

if (-not $GallerySubscriptionId) { $GallerySubscriptionId = (Get-AzContext).Subscription.Id }
$appId = "/subscriptions/$GallerySubscriptionId/resourceGroups/$GalleryResourceGroupName/providers/Microsoft.Compute/galleries/$GalleryName/applications/$Name"
$packageId = "$appId/versions/$Version"
$appOS = (Invoke-Arm GET "${appId}?api-version=$galleryApi").properties.supportedOSType
$published = (Invoke-Arm GET "${packageId}?api-version=$galleryApi").properties
if ($published.provisioningState -ne 'Succeeded') { throw "$Name $Version isn't ready in the gallery: $($published.provisioningState)" }
$regions = @($published.publishingProfile.targetRegions.name | ForEach-Object { "$_".Replace(' ', '').ToLowerInvariant() })

$filter = if ($MachineId) { "tolower(id) in ($(($MachineId | ForEach-Object { "'$($_.ToLowerInvariant())'" }) -join ', '))" }
else { "tostring(tags['$TagName']) =~ '$TagValue'" }
$kql = @"
resources
| where type in~ ('microsoft.compute/virtualmachines', 'microsoft.hybridcompute/machines')
| where $filter
| extend isArc = type =~ 'microsoft.hybridcompute/machines'
| project id, name, location, isArc,
    osType = iff(isArc, tostring(properties.osType), tostring(properties.storageProfile.osDisk.osType)),
    status = iff(isArc, tostring(properties.status), tostring(properties.extended.instanceView.powerState.displayStatus)),
    agentVersion = tostring(properties.agentVersion)
| order by id asc
"@
$scope = if ($SubscriptionId) { @{ Subscription = $SubscriptionId } } else { @{ UseTenantScope = $true } }
$machines = [System.Collections.Generic.List[object]]::new()
$skipToken = $null
do {
    $page = @{ Query = $kql; First = 1000 } + $scope
    if ($skipToken) { $page.SkipToken = $skipToken }
    $result = Search-AzGraph @page
    foreach ($row in $result.Data) { $machines.Add($row) }
    $skipToken = $result.SkipToken
} while ($skipToken)
if (-not $machines.Count) { Write-Warning 'No machines matched.'; return }

function New-Result($Machine, $Status, $Detail) {
    [pscustomobject]@{ Machine = $Machine.name; App = $Name; Version = $Version; Status = $Status; Detail = $Detail }
}

$pending = [System.Collections.Generic.List[object]]::new()
foreach ($machine in $machines) {
    $isArc = [bool]$machine.isArc
    $agent = $null
    $skip = if ($machine.osType -ne $appOS) { "App is for $appOS" }
    elseif ($isArc -and $machine.status -ne 'Connected') { "Arc agent is $($machine.status)" }
    elseif (-not $isArc -and $machine.status -ne 'VM running') { 'VM is not running' }
    elseif ($isArc -and -not ([version]::TryParse($machine.agentVersion, [ref]$agent) -and $agent -ge [version]'1.69')) { "Arc agent $($machine.agentVersion) is older than 1.69" }
    elseif ("$($machine.location)".Replace(' ', '').ToLowerInvariant() -notin $regions) { "App isn't replicated to $($machine.location)" }
    if ($skip) { New-Result $machine 'Skipped' $skip; continue }

    try {
        $options = @{ packageReferenceId = $packageId; treatFailureAsDeploymentFailure = $true }
        if ($isArc) {
            $path = "$($machine.id)/applications/${Name}?api-version=$arcApi"
            $current = Invoke-Arm GET $path -AllowNotFound
            if ($current.properties.packageReferenceId -eq $packageId -and $current.properties.provisioningState -eq 'Succeeded') {
                New-Result $machine 'AlreadyCurrent' ''; continue
            }
            $method = if ($current) { 'PATCH' } else { 'PUT' }
            $body = @{ properties = $options }
            if (-not $current) { $body.location = $machine.location }
        }
        else {
            $path = "$($machine.id)?api-version=$vmApi"
            $assigned = @((Invoke-Arm GET $path).properties.applicationProfile.galleryApplications | Where-Object { $_ })
            if ($assigned.packageReferenceId -contains $packageId) {
                New-Result $machine 'AlreadyAssigned' 'To retry a failed install, remove the app from the VM first'; continue
            }
            # The API replaces the whole list, so send the other apps back unchanged.
            $keep = @($assigned | Where-Object { $_.packageReferenceId -notlike "$appId/versions/*" })
            $method = 'PATCH'
            $body = @{ properties = @{ applicationProfile = @{ galleryApplications = @($keep) + $options } } }
        }
        if (-not $PSCmdlet.ShouldProcess($machine.id, "Install $Name $Version")) { continue }
        $null = Invoke-Arm $method $path $body
        $pending.Add([pscustomobject]@{ Machine = $machine; Path = $path })
    }
    catch { New-Result $machine 'Failed' $_.Exception.Message }
}

$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
while ($pending.Count) {
    Start-Sleep -Seconds $PollSeconds
    foreach ($item in @($pending)) {
        try { $state = (Invoke-Arm GET $item.Path).properties.provisioningState }
        catch { Write-Verbose "$($item.Machine.name): $($_.Exception.Message)"; $state = 'Unknown' }
        if ($state -eq 'Succeeded') { New-Result $item.Machine 'Installed' '' }
        elseif ($state -in 'Failed', 'Canceled') { New-Result $item.Machine 'Failed' 'Check the app status on the machine in the Azure portal' }
        elseif ((Get-Date) -ge $deadline) { New-Result $item.Machine 'TimedOut' "Last state: $state" }
        else { continue }
        $null = $pending.Remove($item)
    }
}
