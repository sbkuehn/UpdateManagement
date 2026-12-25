<#
.SYNOPSIS
  Runbook that updates third-party apps on Windows servers through a Hybrid Runbook Worker.
.DESCRIPTION
  Reads apps.csv from a file share, checks which servers have an older version, then installs
  the update on those servers only. A server that never had the app is left alone.
  Installers sit in the same folder as the CSV. Each one is checked against its SHA-256 hash
  before it runs. Never reboots a server.

  ReportOnly is on by default: the first run lists what would change without touching anything.
.PARAMETER CatalogPath
  Full path to the CSV, such as \\server\share\apps\apps.csv
.PARAMETER ComputerName
  Servers to check. Leave out to find Windows servers by tag in Azure.
.EXAMPLE
  ./Update-ThirdPartyApp.ps1 -CatalogPath \\server\share\apps\apps.csv -ComputerName web01.contoso.com
.NOTES
  Runtime:  Windows PowerShell 5.1 on an extension-based Hybrid Runbook Worker
  Access:   The worker group's credential needs read on the share, plus local admin on each server
  Author:   Shannon Eldridge-Kuehn
  Date:     December 2026
#>
param(
    [Parameter(Mandatory = $true)] [string] $CatalogPath,
    [string[]] $ComputerName,
    [string] $TagName = 'PatchRing',
    [string] $TagValue,
    [string[]] $SubscriptionId,
    # Update only these apps from the CSV.
    [string[]] $AppName,
    [bool] $ReportOnly = $true,
    # Optional folder for a dated CSV of the results.
    [string] $ReportFolder,
    [int] $TimeoutMinutes = 30
)
$ErrorActionPreference = 'Stop'

function ConvertTo-Version([string] $Text) {
    $parsed = $null
    if (-not [version]::TryParse($Text, [ref]$parsed)) { return $null }
    # Treat 24.9 the same as 24.9.0.0
    New-Object version $parsed.Major, $parsed.Minor, ([Math]::Max($parsed.Build, 0)), ([Math]::Max($parsed.Revision, 0))
}

function New-Result($Server, $App, $Installed, $Target, $Status, $Detail) {
    [pscustomobject]@{ Server = $Server; App = $App; Installed = $Installed; Target = $Target; Status = $Status; Detail = $Detail }
}

# 1. Read the app list. Stop on any bad row before touching a server.
$folder = Split-Path $CatalogPath -Parent
$apps = @(foreach ($row in Import-Csv -Path $CatalogPath) {
        if ($AppName -and $row.name -notin $AppName) { continue }
        if ($row.packageFile -match '\.(deb|rpm)$') { continue }
        if ("$($row.displayName)".Replace('*', '').Trim().Length -lt 3) { throw "$($row.name): set displayName to the name Windows shows, such as 7-Zip*" }
        $target = ConvertTo-Version $row.version
        if (-not $target -or $row.version -eq '0.0.0') { throw "$($row.name): set version as Major.Minor.Patch, such as 24.9.0" }
        if ($row.packageFile -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*$') { throw "$($row.name): packageFile must be a file name without spaces" }
        if ($row.packageFile -notmatch '\.msi$' -and -not $row.installCommand) { throw "$($row.name): add an installCommand for this file type" }
        $file = Join-Path $folder $row.packageFile
        if (-not (Test-Path $file)) { throw "$($row.name): $file not found" }
        if ((Get-FileHash $file -Algorithm SHA256).Hash -ne $row.sha256) { throw "$($row.name): the installer doesn't match its sha256 hash" }
        [pscustomobject]@{
            Name = $row.name; Pattern = $row.displayName; Target = $target; File = $file
            PackageFile = $row.packageFile; Hash = $row.sha256; Command = $row.installCommand
        }
    })
if (-not $apps) { throw 'No matching Windows apps in the CSV.' }

# 2. Build the server list.
if (-not $ComputerName) {
    if ($TagName -notmatch '^[A-Za-z0-9 ._-]+$' -or $TagValue -notmatch '^[A-Za-z0-9 ._-]+$') { throw 'Pass ComputerName, or a TagValue such as Pilot.' }
    $null = Disable-AzContextAutosave -Scope Process
    $null = Connect-AzAccount -Identity
    $kql = @"
resources
| where type in~ ('microsoft.compute/virtualmachines', 'microsoft.hybridcompute/machines')
| where tostring(tags['$TagName']) =~ '$TagValue'
| extend isArc = type =~ 'microsoft.hybridcompute/machines'
| where iff(isArc, tostring(properties.osType), tostring(properties.storageProfile.osDisk.osType)) =~ 'Windows'
| extend hostName = iff(isArc, tostring(properties.dnsFqdn), tostring(properties.osProfile.computerName))
| project id, hostName = iff(isempty(hostName), name, hostName)
| order by id asc
"@
    if ($SubscriptionId) { $scope = @{ Subscription = $SubscriptionId } } else { $scope = @{ UseTenantScope = $true } }
    $ComputerName = @()
    $skipToken = $null
    do {
        $page = @{ Query = $kql; First = 1000 } + $scope
        if ($skipToken) { $page.SkipToken = $skipToken }
        $result = Search-AzGraph @page
        $ComputerName += @($result.Data | ForEach-Object { $_.hostName })
        $skipToken = $result.SkipToken
    } while ($skipToken)
}
$ComputerName = @($ComputerName | Where-Object { $_ } | Sort-Object -Unique)
if (-not $ComputerName) { throw 'No servers matched.' }

# 3. Ask every server what's installed, 32 at a time.
$inventory = {
    param([string[]] $Patterns)
    $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    $found = foreach ($entry in Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue) {
        foreach ($pattern in $Patterns) {
            if ($entry.DisplayName -like $pattern) { "$pattern|$($entry.DisplayVersion)" }
        }
    }
    [pscustomobject]@{ Found = @($found | Select-Object -Unique) }
}
$install = {
    param($Folder, $PackageFile, $Hash, $Command, $TimeoutMinutes)
    $path = Join-Path $Folder $PackageFile
    if ((Get-FileHash $path -Algorithm SHA256).Hash -ne $Hash) { throw 'The copied installer does not match its sha256 hash' }
    if ($Command) { $start = @{ FilePath = 'cmd.exe'; ArgumentList = "/c $Command" } }
    else { $start = @{ FilePath = 'msiexec.exe'; ArgumentList = "/i `"$path`" /qn /norestart" } }
    $process = Start-Process @start -WorkingDirectory $Folder -WindowStyle Hidden -PassThru
    $null = $process.Handle # Without this line, ExitCode can come back empty.
    if (-not $process.WaitForExit($TimeoutMinutes * 60000)) {
        $null = taskkill.exe /PID $process.Id /T /F
        throw "The installer ran past $TimeoutMinutes minutes and was stopped"
    }
    $process.ExitCode
}

function Get-Installed($Reply, $App) {
    # Returns the versions of one app on one server, newest first.
    @($Reply.Found | Where-Object { $_ -and $_.StartsWith("$($App.Pattern)|") } | ForEach-Object {
            $text = $_.Substring($App.Pattern.Length + 1)
            [pscustomobject]@{ Text = $text; Version = ConvertTo-Version $text }
        } | Sort-Object Version -Descending)
}

$patterns = @($apps | ForEach-Object { $_.Pattern })
$replies = @(Invoke-Command -ComputerName $ComputerName -ScriptBlock $inventory -ArgumentList (, $patterns) -ThrottleLimit 32 -ErrorAction SilentlyContinue)
$results = New-Object System.Collections.Generic.List[object]
foreach ($server in $ComputerName) {
    if ($server -notin $replies.PSComputerName) { $results.Add((New-Result $server '' '' '' 'Unreachable' 'Check that the server is on and accepts PowerShell remoting')) }
}

# 4. Update the servers that are behind, one at a time.
foreach ($reply in $replies) {
    $server = $reply.PSComputerName
    $session = $null
    try {
        foreach ($app in $apps) {
            $installed = @(Get-Installed $reply $app)
            if (-not $installed) { continue }
            $newest = $installed[0]
            $row = @($server, $app.Name, $newest.Text, $app.Target)
            if (-not $newest.Version) { $results.Add((New-Result @row 'Unknown' "Can't read the installed version")); continue }
            if ($newest.Version -ge $app.Target) {
                $detail = if ($installed.Count -gt 1) { "Older copy also installed: $($installed[-1].Text)" } else { '' }
                $results.Add((New-Result @row 'Current' $detail))
                continue
            }
            if ($ReportOnly) { $results.Add((New-Result @row 'NeedsUpdate' '')); continue }

            $remote = $null
            try {
                if (-not $session) { $session = New-PSSession -ComputerName $server }
                $remote = Invoke-Command -Session $session -ScriptBlock {
                    $new = Join-Path $env:TEMP "app-update-$([guid]::NewGuid())"
                    (New-Item -ItemType Directory -Path $new).FullName
                }
                # The worker sends the file, so servers never need access to the share.
                Copy-Item -Path $app.File -Destination $remote -ToSession $session
                $code = Invoke-Command -Session $session -ScriptBlock $install -ArgumentList $remote, $app.PackageFile, $app.Hash, $app.Command, $TimeoutMinutes
                if ($code -notin 0, 3010) { throw "The installer returned exit code $code" }

                $after = Invoke-Command -Session $session -ScriptBlock $inventory -ArgumentList (, @($app.Pattern))
                $now = @(Get-Installed $after $app)
                if (-not $now -or $now[0].Version -lt $app.Target) { throw "The installer finished, but Windows still shows $($now[0].Text)" }
                $detail = @()
                if ($code -eq 3010) { $detail += 'Restart needed' }
                if ($now.Count -gt 1) { $detail += "Older copy also installed: $($now[-1].Text)" }
                $results.Add((New-Result @row 'Updated' ($detail -join '. ')))
            }
            catch { $results.Add((New-Result @row 'Failed' $_.Exception.Message)) }
            finally {
                if ($remote) { Invoke-Command -Session $session -ScriptBlock { param($Path) Remove-Item $Path -Recurse -Force } -ArgumentList $remote -ErrorAction SilentlyContinue }
            }
        }
    }
    finally { if ($session) { Remove-PSSession $session } }
}

# 5. Report. A failed job in Azure Automation is easy to alert on.
$results
if ($ReportFolder) {
    $results | Export-Csv -Path (Join-Path $ReportFolder "third-party-apps_$(Get-Date -Format 'yyyy-MM-dd_HHmm').csv") -NoTypeInformation
}
$problems = @($results | Where-Object { $_.Status -in 'Failed', 'Unreachable' })
if ($problems) { throw "$($problems.Count) problem(s): $(($problems | ForEach-Object { "$($_.Server) $($_.App) $($_.Status)" }) -join '; ')" }
