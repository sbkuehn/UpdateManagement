<#
.SYNOPSIS
  Adds servers to AD patch groups based on a JSON file that lives on each server.
.DESCRIPTION
  Useful when your build process stamps each server with its patch schedule. Reads the value,
  then puts the computer in the matching AD group. If the value changed, the computer moves
  out of the other mapped groups. Run Sync-PatchGroupFromAD.ps1 next to update the tags.

  Run once for every server. After that, schedule with CreatedWithinDays to catch new ones.
  ReportOnly is on by default: the first run changes nothing.
.EXAMPLE
  ./Set-ADPatchGroup.ps1 -MapPath ./ad-groups.csv -JsonPath C:\ProgramData\patching\base.json
.EXAMPLE
  ./Set-ADPatchGroup.ps1 -MapPath ./ad-groups.csv -JsonPath C:\ProgramData\patching\base.json -CreatedWithinDays 180 -ReportOnly $false
.NOTES
  The file on each server looks like this: { "patch_schedule": "01" }
  Runtime:  Windows PowerShell 5.1 or later on a domain-joined machine
  Modules:  ActiveDirectory (RSAT)
  Access:   Read on each server's admin share, plus rights to edit the groups' members
  Author:   Shannon Eldridge-Kuehn
  Date:     December 2026
#>
#Requires -Version 5.1
#Requires -Modules ActiveDirectory
param(
    # CSV with the columns adGroup, patchSchedule
    [Parameter(Mandatory = $true)] [string] $MapPath,
    # Local path on each server.
    [Parameter(Mandatory = $true)] [ValidatePattern('^[A-Za-z]:\\')] [string] $JsonPath,
    [string] $PropertyName = 'patch_schedule',
    # 0 checks every server.
    [ValidateRange(0, 3650)] [int] $CreatedWithinDays = 0,
    [bool] $ReportOnly = $true
)
$ErrorActionPreference = 'Stop'

function New-Result($Server, $Schedule, $Group, $Status, $Detail) {
    [pscustomobject]@{ Server = $Server; Schedule = $Schedule; ADGroup = $Group; Status = $Status; Detail = $Detail }
}

$groups = @{}
foreach ($row in Import-Csv -Path $MapPath) {
    if (-not $row.patchSchedule) { continue }
    if ($groups.ContainsKey($row.patchSchedule)) { throw "patchSchedule $($row.patchSchedule) is listed twice." }
    $groups[$row.patchSchedule] = Get-ADGroup -Identity $row.adGroup
}
if (-not $groups.Count) { throw 'No rows in the CSV have a patchSchedule.' }

$since = (Get-Date).AddDays(-$CreatedWithinDays)
$servers = Get-ADComputer -Filter "Enabled -eq 'True' -and OperatingSystem -like '*Server*'" -Properties DNSHostName, MemberOf, whenCreated |
    Where-Object { $CreatedWithinDays -eq 0 -or $_.whenCreated -ge $since }

$results = New-Object System.Collections.Generic.List[object]
foreach ($server in $servers) {
    $hostName = if ($server.DNSHostName) { $server.DNSHostName } else { $server.Name }
    $file = "\\$hostName\$($JsonPath.Substring(0, 1))`$$($JsonPath.Substring(2))"
    $schedule = ''
    $group = $null
    try {
        if (-not (Test-Path -LiteralPath $file)) { $results.Add((New-Result $server.Name '' '' 'NoFile' 'No file there, or the server is unreachable')); continue }
        $schedule = [string](Get-Content -LiteralPath $file -Raw | ConvertFrom-Json).$PropertyName
        $group = $groups[$schedule]
        if (-not $schedule -or -not $group) { $results.Add((New-Result $server.Name $schedule '' 'UnknownSchedule' "'$schedule' isn't in the CSV")); continue }

        $others = @($groups.Values | Where-Object { $_.DistinguishedName -ne $group.DistinguishedName -and $_.DistinguishedName -in $server.MemberOf })
        $isMember = $group.DistinguishedName -in $server.MemberOf
        if ($isMember -and -not $others) { $results.Add((New-Result $server.Name $schedule $group.Name 'Current' '')); continue }
        $detail = if ($others) { "Leaves $($others.Name -join ', ')" } else { '' }
        if ($ReportOnly) { $results.Add((New-Result $server.Name $schedule $group.Name 'NeedsChange' $detail)); continue }

        # Add before removing, so a server is never left without a group.
        if (-not $isMember) { Add-ADGroupMember -Identity $group -Members $server }
        foreach ($other in $others) { Remove-ADGroupMember -Identity $other -Members $server -Confirm:$false }
        $results.Add((New-Result $server.Name $schedule $group.Name 'Changed' $detail))
    }
    catch { $results.Add((New-Result $server.Name $schedule "$($group.Name)" 'Failed' $_.Exception.Message)) }
}

$results
$failed = @($results | Where-Object { $_.Status -eq 'Failed' })
if ($failed) { throw "$($failed.Count) server(s) failed: $($failed.Server -join ', ')" }
