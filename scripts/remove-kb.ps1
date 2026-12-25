# Sent to the machine by Undo-Patch.ps1, which fills in the KB number. Not meant to run alone.
# Uses DISM packages because wusa.exe can't remove combined cumulative updates.
#
# Author: Shannon Eldridge-Kuehn
# Date:   December 2026

$ErrorActionPreference = 'Stop'
$kb = '__KB__'
try {
    $packages = @(Get-WindowsPackage -Online |
        Where-Object { $_.PackageState -eq 'Installed' -and $_.PackageName -notmatch 'ServicingStack' } |
        ForEach-Object { Get-WindowsPackage -Online -PackageName $_.PackageName } |
        Where-Object { "$($_.PackageName) $($_.Description) $($_.SupportInformation)" -match "(?<!\d)$kb(?!\d)" })
    if (-not $packages) { Write-Output 'RESULT: NotFound'; return }
    $restart = $false
    foreach ($package in $packages) {
        $removal = Remove-WindowsPackage -Online -PackageName $package.PackageName -NoRestart
        if ($removal.RestartNeeded) { $restart = $true }
        Write-Output "Removed $($package.PackageName)"
    }
    if ($restart) { Write-Output 'RESULT: RemovedRestartNeeded' } else { Write-Output 'RESULT: Removed' }
}
catch { Write-Output "RESULT: Failed $($_.Exception.Message)" }
