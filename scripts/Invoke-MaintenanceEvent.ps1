<#
.SYNOPSIS
  Runbook that starts stopped VMs before a maintenance window, then stops the same VMs after.
.DESCRIPTION
  Point both the Pre Maintenance Event plus the Post Maintenance Event at this runbook's webhook.
  Each VM started here gets a tag holding the run ID. The post event only deallocates VMs
  carrying that tag, so machines that were already running stay up.
  Arc-enabled servers are skipped because Azure can't power them on.
.NOTES
  Runtime:  PowerShell 7.4 in Azure Automation, with a managed identity
  Access:   Reader, Virtual Machine Contributor, plus Tag Contributor on the VMs in scope
  Author:   Shannon Eldridge-Kuehn
  Date:     December 2026
#>
param(
    [Parameter(Mandatory)] [object] $WebhookData
)
$ErrorActionPreference = 'Stop'
$tagName = 'StartedForPatching'

$payload = @($WebhookData.RequestBody | ConvertFrom-Json)[0]
$isPre = $payload.eventType -eq 'Microsoft.Maintenance.PreMaintenanceEvent'
$isPost = $payload.eventType -eq 'Microsoft.Maintenance.PostMaintenanceEvent'
if (-not ($isPre -or $isPost)) {
    Write-Output "Ignoring event type '$($payload.eventType)'."
    return
}

$correlationId = [string]$payload.data.CorrelationId
if ($correlationId -notmatch '^[A-Za-z0-9/._()-]+$') { throw 'Missing or unexpected CorrelationId in the event.' }
$runId = ($correlationId -split '/')[-1]
$subscriptions = @($payload.data.ResourceSubscriptionIds)

$null = Disable-AzContextAutosave -Scope Process
$null = Connect-AzAccount -Identity

$kql = @"
maintenanceresources
| where type =~ 'microsoft.maintenance/applyupdates'
| where properties.correlationId =~ '$correlationId'
| where id has '/providers/microsoft.compute/virtualmachines/'
| project id, resourceId = tostring(properties.resourceId)
| order by id asc
"@
$vmIds = [System.Collections.Generic.List[string]]::new()
$skipToken = $null
do {
    $page = @{ Query = $kql; First = 1000; Subscription = $subscriptions }
    if ($skipToken) { $page.SkipToken = $skipToken }
    $result = Search-AzGraph @page
    foreach ($row in $result.Data) { $vmIds.Add($row.resourceId) }
    $skipToken = $result.SkipToken
} while ($skipToken)
Write-Output "$($vmIds.Count) Azure VM(s) in run $runId."

$failed = [System.Collections.Generic.List[string]]::new()
$work = foreach ($group in ($vmIds | Sort-Object -Unique | Group-Object { ($_ -split '/')[2] })) {
    $context = Set-AzContext -Subscription $group.Name
    foreach ($vmId in $group.Group) {
        $parts = $vmId -split '/'
        $vm = @{ ResourceGroupName = $parts[4]; Name = $parts[8]; DefaultProfile = $context }
        try {
            if ($isPre) {
                $power = (Get-AzVM @vm -Status).Statuses.Code | Where-Object { $_ -like 'PowerState/*' }
                if ($power -notin 'PowerState/stopped', 'PowerState/deallocated') { continue }
                # Tag first: if anything fails later, the post event still knows to clean up.
                $null = Update-AzTag -ResourceId $vmId -Tag @{ $tagName = $runId } -Operation Merge -DefaultProfile $context
                [pscustomobject]@{ Id = $vmId; Context = $context; Job = Start-AzVM @vm -AsJob }
            }
            elseif ((Get-AzVM @vm).Tags[$tagName] -eq $runId) {
                [pscustomobject]@{ Id = $vmId; Context = $context; Job = Stop-AzVM @vm -Force -AsJob }
            }
        }
        catch {
            $failed.Add($vmId)
            Write-Warning "$($vm.Name): $($_.Exception.Message)"
        }
    }
}

foreach ($item in $work) {
    try {
        $null = $item.Job | Wait-Job | Receive-Job -ErrorAction Stop
        if ($isPost) {
            $null = Update-AzTag -ResourceId $item.Id -Tag @{ $tagName = $runId } -Operation Delete -DefaultProfile $item.Context
        }
        Write-Output "$(if ($isPre) { 'Started' } else { 'Stopped' }) $(($item.Id -split '/')[-1])"
    }
    catch {
        $failed.Add($item.Id)
        Write-Warning "$(($item.Id -split '/')[-1]): $($_.Exception.Message)"
    }
}
if ($failed.Count) { throw "$($failed.Count) VM(s) failed. See the warnings above." }
