# Update Management

Shannon Eldridge-Kuehn
<br>December 2026

Patching servers is one job. Proving you patched them is another. This kit helps with both alongside Azure Update Manager: compliance reports, patch groups, rollbacks, plus the third-party apps that never seem to get updated.

This repo began as a set of scripts I wrote between 2018 and 2020 while working at Microsoft. Those scripts targeted Azure Automation Update Management, which [retired on August 31, 2024](https://learn.microsoft.com/azure/automation/update-management/enable-from-runbook). The code here now is new, written for the service that replaced the old one. The original scripts live in [`archive`](archive) if you want to see how we did patching back then.

## Start here

| I want to... | Go to |
|---|---|
| See which machines are missing patches | [Run a report](#run-a-report) |
| Keep patch history for auditors | [Run a report](#run-a-report) |
| Sort servers into pilot or production groups | [Tag your patch groups](#tag-your-patch-groups) |
| Patch VMs that are usually turned off | [Wake up sleeping VMs](#wake-up-sleeping-vms) |
| Undo an update that broke something | [Roll back a bad patch](#roll-back-a-bad-patch) |
| Update apps like 7-Zip or Java on Windows | [Windows apps on a schedule](#patch-third-party-apps-on-a-schedule) |
| Update apps like Docker or Chrome on Linux | [Linux apps](#patch-third-party-apps-on-linux) |
| Update apps without a file share, or from a `.deb` or `.rpm` file | [VM Applications](#or-use-vm-applications) |

New to the kit? Set up below, then run a report. Reports only read data, which makes them a safe first step. Tag your patch groups next, since most of the other scripts use those tags to find machines.

## What's in the box

| File | What you get |
|---|---|
| `queries/missing-updates.kql` | Critical or security updates waiting on each machine |
| `queries/noncompliant-machines.kql` | Machines behind on patches, worst first |
| `queries/machine-readiness.kql` | Ready, not running, disconnected, or never assessed |
| `queries/installed-updates.kql` | Every update installed or failed in the last 30 days |
| `queries/patch-runs.kql` | Each patch run with counts, reboot status, errors |
| `queries/deployed-apps.kql` | Third-party apps with their versions on each machine |
| `queries/linux-other-updates.kql` | Linux updates your security schedule skips |
| `scripts/Export-PatchCompliance.ps1` | Runs the queries, then saves dated CSVs |
| `scripts/Set-PatchGroupTag.ps1` | Tags machines with a patch group from a CSV |
| `scripts/Invoke-MaintenanceEvent.ps1` | Starts stopped VMs before a window, stops the same ones after |
| `scripts/Undo-Patch.ps1` | Rolls back one KB or one Linux package |
| `scripts/Update-ThirdPartyApp.ps1` | Runbook that updates third-party apps on a schedule through a hybrid worker |
| `scripts/New-LinuxAppSchedule.ps1` | Schedules updates for only the Linux packages you name |
| `scripts/Publish-App.ps1` | Publishes third-party installers to Azure Compute Gallery |
| `scripts/Deploy-App.ps1` | Installs or updates a published app across a patch group |

`remove-kb.ps1` and `downgrade-package.sh` are the pieces `Undo-Patch.ps1` sends to each machine. You won't run either one directly.

Need the maintenance schedules themselves? Those live in [azure-update-manager-config](https://github.com/sbkuehn/azure-update-manager-config).

## Before you start

You need PowerShell 7.2 or later, plus Reader on the subscriptions you want to report on. Sections that need more access say so.

```powershell
git clone https://github.com/sbkuehn/UpdateManagement.git
cd UpdateManagement
Install-Module Az.Accounts, Az.ResourceGraph, Az.Resources, Az.Compute, Az.ConnectedMachine, Az.Storage, Az.Automation
Connect-AzAccount
```

Three habits will save you some grief:

- **Preview first.** Scripts that change something support `-WhatIf`, which shows the plan without doing the work. The two runbooks are the exceptions. `Update-ThirdPartyApp.ps1` has a report-only mode instead, while `Invoke-MaintenanceEvent.ps1` has no preview.
- **Start with a pilot.** Try one test machine, then your pilot group, before you touch production.
- **Ask for help.** `Get-Help ./scripts/Deploy-App.ps1 -Full` lists every option for a script, with examples.

Servers in AWS, Google Cloud, or your own datacenter show up in the same reports once they're [connected through Azure Arc](https://learn.microsoft.com/azure/azure-arc/servers/overview).

## Run a report

```powershell
./scripts/Export-PatchCompliance.ps1 -OutputFolder ./reports
```

You get one dated CSV per query. Open `noncompliant-machines` first: the servers furthest behind are at the top. Then check `machine-readiness`, because a machine that was never assessed won't show up as missing anything.

For a single report, add `-Query missing-updates`. To limit the scope, add `-SubscriptionId`.

You can also paste any `.kql` file straight into Azure Resource Graph Explorer in the portal.

**Put the export on a schedule.** Azure Resource Graph keeps [assessments for 7 days, installs for 30](https://learn.microsoft.com/azure/update-manager/query-logs). If your auditors ask about last quarter, the CSVs are the only copy. Every two weeks gives you some overlap in case a run fails.

## Tag your patch groups

Copy `patch-groups.example.csv` to `patch-groups.csv`, then list your own machines. Use the name Azure shows for each one.

```powershell
./scripts/Set-PatchGroupTag.ps1 -Path ./patch-groups.csv -WhatIf
```

Happy with the preview? Run the command again without `-WhatIf`.

The default tag is `PatchRing`. Point a [dynamic scope](https://learn.microsoft.com/azure/update-manager/dynamic-scope-overview) at the tag, then group membership takes care of itself. Tagging needs the Tag Contributor role.

## Wake up sleeping VMs

1. Import `Invoke-MaintenanceEvent.ps1` as a PowerShell 7.4 runbook in an Automation account. Check that `Az.ResourceGraph` is available in its runtime environment.
2. Give the account's managed identity Reader, Virtual Machine Contributor, plus Tag Contributor on the VMs in scope.
3. Create a webhook for the runbook. Treat the URL like a password.
4. Subscribe the webhook to the pre maintenance event, then again for the post event. Microsoft has [a walkthrough](https://learn.microsoft.com/azure/update-manager/tutorial-webhooks-using-runbooks).

Each VM the runbook starts gets a `StartedForPatching` tag. Only tagged machines are deallocated afterward, which means anything already running stays up.

## Roll back a bad patch

```powershell
# Preview every machine that installed this KB in the last 30 days
./scripts/Undo-Patch.ps1 -KB 5034439 -WhatIf

# Roll back one Linux package on one VM
$vmId = (Get-AzVM -ResourceGroupName rg-test -Name vm-test).Id
./scripts/Undo-Patch.ps1 -PackageName openssl -PackageVersion 3.0.2-0ubuntu1.15 -MachineId $vmId
```

Always start with `-WhatIf`, then try a single test machine using `-MachineId`. The script asks before each machine, never reboots one, and reports `NotFound` if Windows doesn't list the KB. Some updates can't be removed at all. Exclude the bad update from your maintenance configuration too, or the next window will put the same patch right back.

You need Virtual Machine Contributor for Azure VMs. Arc-enabled servers need Azure Connected Machine Resource Administrator, and Run Command for Arc is [still in preview](https://learn.microsoft.com/azure/azure-arc/servers/run-command).

## Patch third-party apps on a schedule

*Windows servers*

7-Zip, Java, Wireshark: the operating system gets patched while these quietly fall behind. An Azure Automation runbook on a [Hybrid Runbook Worker](https://learn.microsoft.com/azure/automation/automation-hybrid-runbook-worker) fixes the problem on whatever cadence you like. You keep one CSV on a file share. The runbook finds servers with an older version, then updates only those.

**Set up once**

1. Add a Windows server to a [hybrid worker group](https://learn.microsoft.com/azure/automation/extension-based-hybrid-runbook-worker-install). Use the extension-based worker, since the older agent-based one has retired. Don't use a domain controller.
2. Create a domain account with read access to the share plus local admin on the servers you patch. Store the account as a credential in the Automation account, then set [Hybrid Worker credentials](https://learn.microsoft.com/azure/automation/automation-hrw-run-runbooks) on the worker group to use that credential. The same page lists the folder permissions the account needs on the worker.
3. Make sure PowerShell remoting works from the worker to each server.
4. Copy `apps.example.csv` to the share as `apps.csv`, next to your installers. Limit who can write to that folder, because anything in there runs as an admin.
5. To find servers by tag, install `Az.Accounts` plus `Az.ResourceGraph` for all users on the worker. Give the managed identity Reader. If your Automation account has its own identity turned on, that's the one the job uses. Skip this step if you pass `ComputerName` instead.

**Import the runbook, then do a dry run**

```powershell
$account = @{ ResourceGroupName = 'rg-automation'; AutomationAccountName = 'aa-patching' }

Import-AzAutomationRunbook @account -Path ./scripts/Update-ThirdPartyApp.ps1 -Type PowerShell -Published

# Report only: lists what would change, installs nothing
Start-AzAutomationRunbook @account -Name 'Update-ThirdPartyApp' -RunOn 'hybrid-workers' `
    -Parameters @{ CatalogPath = '\\server\share\apps\apps.csv'; TagValue = 'Pilot' }
```

Open the job in the Automation account to see the results:

| Status | What it means |
|---|---|
| `NeedsUpdate` | An older version is installed. Only appears in report-only mode |
| `Updated` | The new version is on. The detail says if a restart is needed |
| `Current` | Nothing to do |
| `Unknown` | Windows shows a version number the script can't read |
| `Failed` | The detail says why |
| `Unreachable` | The server is off, or remoting is blocked |

A server without any of your apps isn't listed.

**Schedule the runbook**

This example runs on the third Saturday of every third month. Change `MonthInterval` to 2 for every other month, or swap in `WeekInterval 6` with `DaysOfWeek` for every six weeks.

```powershell
New-AzAutomationSchedule @account -Name 'Third-party apps, quarterly' -StartTime '2027-01-16T22:00:00' `
    -MonthInterval 3 -DayOfWeek Saturday -DayOfWeekOccurrence Third -TimeZone 'America/Chicago'

Register-AzAutomationScheduledRunbook @account -RunbookName 'Update-ThirdPartyApp' `
    -ScheduleName 'Third-party apps, quarterly' -RunOn 'hybrid-workers' `
    -Parameters @{ CatalogPath = '\\server\share\apps\apps.csv'; TagValue = 'Pilot'; ReportOnly = $false }
```

**What the admin does each cycle**

1. Download the new installers from each vendor, then drop them on the share.
2. Update the version, file name, and SHA-256 hash in `apps.csv`.
3. Repeat the dry run to see what would change.
4. Let the schedule handle the rest. If nobody touched the CSV, servers that are already current stay as they are.

The job fails if any server is unreachable or an install goes wrong, making alerts simple to set up. Pass `ReportFolder` to save a dated CSV of each run.

**Filling in the CSV**

- `displayName` is the name Windows shows under installed apps, with a `*` where the version goes.
- `version` is the number Windows shows, trimmed to three parts. 7-Zip's `24.09.00.0` becomes `24.9.0`.
- Stick with the installer type already in use. Running an `.msi` over an `.exe` install can leave you with two copies.
- `sha256` comes from the vendor's download page. Run `Get-FileHash ./installer.msi` to confirm your copy matches.
- `.msi` files need no commands. For an `.exe`, put the silent install in `installCommand`.
- Check each vendor's license before you host an installer. Oracle's Java terms changed in 2019, for example, so the sample row assumes an OpenJDK build.

**Already running WSUS?** Azure Update Manager can install third-party updates [published into WSUS](https://learn.microsoft.com/azure/update-manager/support-matrix), right alongside your Windows patches. Microsoft has [deprecated WSUS](https://techcommunity.microsoft.com/blog/windows-itpro-blog/windows-server-update-services-wsus-deprecation/4250436), though, which is why I wouldn't stand up a new server just for this job.

## Patch third-party apps on Linux

No runbook needed here. How the app was installed decides who does the work:

| Installed from | Updated by |
|---|---|
| A vendor's apt, yum, dnf, or zypper repo | Azure Update Manager, using `New-LinuxAppSchedule.ps1` |
| A one-off `.deb` or `.rpm` file | `Deploy-App.ps1`, covered in the next section |

Update Manager installs whatever the server's own repos offer. The catch: vendor packages usually aren't marked as security updates, which means a schedule limited to Critical or Security passes right over them. Run `linux-other-updates.kql` to see what you're missing.

Then give those packages a schedule of their own. Use the exact names from that query. This one updates Docker every third month and leaves your security patching alone:

```powershell
./scripts/New-LinuxAppSchedule.ps1 -ResourceGroupName rg-patching -Location eastus2 -TagValue Pilot `
    -PackageName 'docker-ce*', 'containerd.io' -StartDateTime '2027-01-16 21:00' -WhatIf
```

Change the cadence through `-RecurEvery`, such as `'2Months First Sunday'` or `'6Weeks Saturday'`.

- **Don't add the Other classification.** Named packages install [on top of the classifications you pick](https://learn.microsoft.com/azure/update-manager/manage-vms-programmatically), not as a filter. Choosing Other would update every non-security package on the server.
- Keep the window clear of your other patch schedules. The default is three hours, with a limit of 3 hours 55 minutes.
- Reboots are off by default. Package updates can still restart their own service, Docker included, so pick a quiet hour.
- Azure VMs need patch orchestration set to [Customer Managed Schedules](https://learn.microsoft.com/azure/update-manager/scheduled-patching). Arc-enabled servers don't.
- The schedule covers one subscription. Run the script again with `-SubscriptionId` for each of the others.
- You need Contributor on the resource group, plus rights to create maintenance assignments on the subscription.

## Or use VM Applications

No shared network or file share? [VM Applications](https://learn.microsoft.com/azure/virtual-machines/vm-applications) let you publish a versioned installer to Azure once, then deploy to as many machines as you need. This route covers Linux too, plus servers a hybrid worker can't reach. The CSV is the same one.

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
| Third-party app installers | `Update-ThirdPartyApp.ps1` on a hybrid worker, or VM Applications |
| WSUS 3.0 SP2 guide | [Microsoft's WSUS docs](https://learn.microsoft.com/windows-server/administration/windows-server-update-services/deploy/deploy-windows-server-update-services) |

## License

MIT. See [LICENSE](LICENSE.md).
