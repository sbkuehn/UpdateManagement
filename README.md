# Update Management

Shannon Eldridge-Kuehn
<br>December 2026

Patching servers is one job. Proving you patched them is another. This kit handles the second one for Azure Update Manager: who's missing updates, which machines can't be reached, what got installed, plus a CSV trail for the auditors.

This repo began as a set of scripts I wrote between 2018 and 2020 while working at Microsoft. Those scripts targeted Azure Automation Update Management, which [retired on August 31, 2024](https://learn.microsoft.com/azure/update-manager/migration-overview). The code here now is new, written for the service that replaced the old one. The original scripts live in [`archive`](archive) if you want to see how we did patching back then.

## What's in the box

| File | What you get |
|---|---|
| `queries/missing-updates.kql` | Critical or security updates waiting on each machine |
| `queries/noncompliant-machines.kql` | Machines behind on patches, worst first |
| `queries/machine-readiness.kql` | Ready, not running, disconnected, or never assessed |
| `queries/installed-updates.kql` | Every update installed or failed in the last 30 days |
| `queries/patch-runs.kql` | Each patch run with counts, reboot status, errors |
| `queries/deployed-apps.kql` | Third-party apps with their versions on each machine |
| `scripts/Export-PatchCompliance.ps1` | Runs the queries, then saves dated CSVs |
| `scripts/Set-PatchGroupTag.ps1` | Tags machines with a patch group from a CSV |
| `scripts/Invoke-MaintenanceEvent.ps1` | Starts stopped VMs before a window, stops the same ones after |
| `scripts/Undo-Patch.ps1` | Rolls back one KB or one Linux package |
| `scripts/Publish-App.ps1` | Publishes third-party installers to Azure Compute Gallery |
| `scripts/Deploy-App.ps1` | Installs or updates a published app across a patch group |

`remove-kb.ps1` and `downgrade-package.sh` are the pieces `Undo-Patch.ps1` sends to each machine. You won't run either one directly.

Need the maintenance schedules themselves? Those live in [azure-update-manager-config](https://github.com/sbkuehn/azure-update-manager-config).

## Before you start

- PowerShell 7.2 or later
- `Install-Module Az.Accounts, Az.ResourceGraph, Az.Resources, Az.Compute, Az.ConnectedMachine, Az.Storage`
- `Connect-AzAccount`
- Reader on the subscriptions you want to report on

Servers in AWS, Google Cloud, or your own datacenter show up in the same reports once they're [connected through Azure Arc](https://learn.microsoft.com/azure/azure-arc/servers/overview).

## Run a report

```powershell
./scripts/Export-PatchCompliance.ps1 -OutputFolder ./reports
```

You can also paste any `.kql` file straight into Azure Resource Graph Explorer in the portal.

**Put the export on a schedule.** Azure Resource Graph keeps [assessments for 7 days, installs for 30](https://learn.microsoft.com/azure/update-manager/query-logs). If your auditors ask about last quarter, the CSVs are the only copy. Every two weeks gives you some overlap in case a run fails.

## Tag your patch groups

```powershell
./scripts/Set-PatchGroupTag.ps1 -Path ./patch-groups.example.csv -WhatIf
```

The default tag is `PatchRing`. Point a [dynamic scope](https://learn.microsoft.com/azure/update-manager/dynamic-scope-overview) at the tag, then group membership takes care of itself. Tagging needs the Tag Contributor role.

## Wake up sleeping VMs

1. Import `Invoke-MaintenanceEvent.ps1` as a PowerShell 7.4 runbook in an Automation account.
2. Give the account's managed identity Reader, Virtual Machine Contributor, plus Tag Contributor on the VMs in scope.
3. Create a webhook for the runbook. Treat the URL like a password.
4. Subscribe the webhook to the pre maintenance event, then again for the post event. Microsoft has [a walkthrough](https://learn.microsoft.com/azure/update-manager/tutorial-webhooks-using-runbooks).

Each VM the runbook starts gets a `StartedForPatching` tag. Only tagged machines are deallocated afterward, which means anything already running stays up.

## Roll back a bad patch

```powershell
./scripts/Undo-Patch.ps1 -KB 5034439 -WhatIf
./scripts/Undo-Patch.ps1 -PackageName openssl -PackageVersion 3.0.2-0ubuntu1.15 -MachineId $vmId
```

Always start with `-WhatIf`, then try a single test machine using `-MachineId`. The script asks before each machine, never reboots one, and reports `NotFound` if Windows doesn't list the KB. Some updates can't be removed at all. Exclude the bad update from your maintenance configuration too, or the next window will put the same patch right back.

You need Virtual Machine Contributor for Azure VMs. Arc-enabled servers need Azure Connected Machine Resource Administrator, and Run Command for Arc is [still in preview](https://learn.microsoft.com/azure/azure-arc/servers/run-command).

## Patch third-party apps

7-Zip, Java, Wireshark: the operating system gets patched while these quietly fall behind. The kit uses [VM Applications](https://learn.microsoft.com/azure/virtual-machines/vm-applications), where you publish a versioned installer once, then deploy to as many machines as you need.

**Already running WSUS?** Azure Update Manager can install third-party updates [published into WSUS](https://learn.microsoft.com/azure/update-manager/support-matrix), right alongside your Windows patches. Stick with that setup if you have one. Microsoft has [deprecated WSUS](https://techcommunity.microsoft.com/blog/windows-itpro-blog/windows-server-update-services-wsus-deprecation/4250436), though, which is why I wouldn't stand up a new server just for this job.

1. Create an [Azure Compute Gallery](https://learn.microsoft.com/azure/virtual-machines/create-gallery), a storage account, plus a private blob container.
2. Copy `apps.example.csv` to `apps.csv`. Fill in the version, file name, and SHA-256 hash from each vendor. Commands for `.msi`, `.deb`, or `.rpm` files are written for you.
3. Publish, then deploy to your pilot group first:

```powershell
./scripts/Publish-App.ps1 -Path ./apps.csv -InstallerFolder ~/installers -ResourceGroupName rg-apps `
    -GalleryName appGallery -Location eastus2 -StorageAccountName stapps -ContainerName installers

./scripts/Deploy-App.ps1 -GalleryResourceGroupName rg-apps -GalleryName appGallery `
    -Name 7Zip -Version 24.9.0 -TagValue Pilot -WhatIf
```

A few things worth knowing:

- **The app lands on every machine you target**, even one that never had a copy. Use `-MachineId` or a tag of its own through `-TagName` when only some servers need the app.
- Machines that are off, disconnected, on the wrong operating system, or outside the published regions are skipped with a reason.
- Check each vendor's license before you host an installer. Oracle's Java terms changed in 2019, for example, so the sample CSV assumes an OpenJDK build.
- You need Contributor on the gallery, Storage Blob Data Contributor on the storage account, plus Virtual Machine Contributor on the VMs.
- Arc-enabled servers are [in preview](https://learn.microsoft.com/azure/azure-arc/servers/overview-vm-app-on-arc). They need agent 1.69 or later plus the Azure Connected Machine Resource Administrator role.

## Where the old scripts went

| 2018 to 2020 | Now |
|---|---|
| Log Analytics queries | Azure Resource Graph queries |
| Bearer token helper | `Search-AzGraph` signs in for you |
| Run As account certificates | Managed identity |
| AD security groups, server lists | Tags with dynamic scopes |
| Hybrid worker readiness check | `machine-readiness.kql` |
| Third-party app installers | VM Applications with `Publish-App.ps1` plus `Deploy-App.ps1` |
| WSUS 3.0 SP2 guide | [Microsoft's WSUS docs](https://learn.microsoft.com/windows-server/administration/windows-server-update-services/deploy/deploy-windows-server-update-services) |

## License

MIT. See [LICENSE](LICENSE.md).
