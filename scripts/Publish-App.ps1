<#
.SYNOPSIS
  Publishes third-party installers to Azure Compute Gallery as VM Applications.
.DESCRIPTION
  Reads apps from a CSV, checks each installer against its SHA-256 hash, uploads the file,
  then creates the app version. A version that already exists is skipped.
  Commands for .msi, .deb, or .rpm files are filled in for you. Anything else needs
  installCommand plus removeCommand in the CSV.
.EXAMPLE
  ./Publish-App.ps1 -Path ../apps.csv -InstallerFolder ~/installers -ResourceGroupName rg-apps `
      -GalleryName appGallery -Location eastus2 -StorageAccountName stapps -ContainerName installers
.NOTES
  Author: Shannon Eldridge-Kuehn
  Date:   December 2026
#>
#Requires -Version 7.2
#Requires -Modules Az.Accounts, Az.Compute, Az.Storage
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $Path,
    [Parameter(Mandatory)] [string] $InstallerFolder,
    [Parameter(Mandatory)] [string] $ResourceGroupName,
    [Parameter(Mandatory)] [string] $GalleryName,
    # Region of the gallery.
    [Parameter(Mandatory)] [string] $Location,
    [Parameter(Mandatory)] [string] $StorageAccountName,
    [Parameter(Mandatory)] [string] $ContainerName,
    # Every region that has machines to patch. The gallery's region is always included.
    [string[]] $TargetRegion,
    # Publish only these apps from the CSV.
    [string[]] $Name
)
$ErrorActionPreference = 'Stop'

function Get-DefaultCommand([string] $File) {
    switch ([IO.Path]::GetExtension($File)) {
        '.msi' {
            # Exit code 3010 means the install worked but wants a reboot.
            $run = 'powershell.exe -NoProfile -Command "$p = Start-Process msiexec.exe -ArgumentList ''{0} {1} /qn /norestart'' -Wait -PassThru; if ($p.ExitCode -eq 3010) {{ exit 0 }}; exit $p.ExitCode"'
            return @{ Install = $run -f '/i', $File; Remove = $run -f '/x', $File }
        }
        '.deb' {
            return @{
                Install = "DEBIAN_FRONTEND=noninteractive apt-get install -y ./$File"
                Remove  = "dpkg -r `"`$(dpkg-deb -f ./$File Package)`""
            }
        }
        '.rpm' {
            return @{
                Install = "if command -v dnf >/dev/null; then dnf install -y ./$File; else yum install -y ./$File; fi"
                Remove  = "rpm -e `"`$(rpm -qp --qf '%{NAME}' ./$File)`""
            }
        }
    }
}

$apps = @(Import-Csv -Path $Path | Where-Object { -not $Name -or $_.name -in $Name })
if (-not $apps) { throw 'No matching apps in the CSV.' }

# Check every row before touching Azure.
$plan = foreach ($app in $apps) {
    if ($app.name -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,78}$') { throw "Invalid app name: '$($app.name)'" }
    if ($app.version -notmatch '^\d+\.\d+\.\d+$' -or $app.version -eq '0.0.0') { throw "$($app.name): set version as Major.Minor.Patch, such as 24.9.0" }
    if ($app.packageFile -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*$') { throw "$($app.name): packageFile must be a file name without spaces" }
    if ($app.sha256 -notmatch '^[0-9a-fA-F]{64}$') { throw "$($app.name): set sha256 to the hash from the vendor" }
    $file = Join-Path $InstallerFolder $app.packageFile
    if (-not (Test-Path $file -PathType Leaf)) { throw "$($app.name): $file not found" }
    if ((Get-FileHash $file -Algorithm SHA256).Hash -ne $app.sha256) { throw "$($app.name): the installer doesn't match its sha256 hash" }

    $commands = if ($app.installCommand -and $app.removeCommand) {
        @{ Install = $app.installCommand; Remove = $app.removeCommand }
    }
    else { Get-DefaultCommand $app.packageFile }
    if (-not $commands) { throw "$($app.name): add installCommand plus removeCommand for this file type" }

    [pscustomobject]@{
        Name = $app.name; Version = $app.version; File = $file; PackageFile = $app.packageFile
        OS = if ($app.packageFile -match '\.(deb|rpm|sh|gz)$') { 'Linux' } else { 'Windows' }
        Install = $commands.Install; Remove = $commands.Remove
    }
}

$normal = { "$_".Replace(' ', '').ToLowerInvariant() }
$regions = @(@($Location) + $TargetRegion | Where-Object { $_ } | ForEach-Object $normal | Select-Object -Unique)
$gallery = @{ ResourceGroupName = $ResourceGroupName; GalleryName = $GalleryName }
$storage = New-AzStorageContext -StorageAccountName $StorageAccountName -UseConnectedAccount

foreach ($app in $plan) {
    $existing = Get-AzGalleryApplicationVersion @gallery -GalleryApplicationName $app.Name -Name $app.Version -ErrorAction SilentlyContinue
    if ($existing) {
        [pscustomobject]@{ App = $app.Name; Version = $app.Version; Status = 'AlreadyPublished' }
        continue
    }
    if (-not $PSCmdlet.ShouldProcess("$GalleryName/$($app.Name)", "Publish version $($app.Version)")) { continue }

    $blob = "$($app.Name)/$($app.Version)/$($app.PackageFile)"
    $null = Set-AzStorageBlobContent -File $app.File -Container $ContainerName -Blob $blob -Context $storage -Force
    # Read-only link for the gallery to copy the file. It expires in 4 hours.
    $link = New-AzStorageBlobSASToken -Container $ContainerName -Blob $blob -Permission r -Protocol HttpsOnly `
        -ExpiryTime (Get-Date).ToUniversalTime().AddHours(4) -FullUri -Context $storage

    if (-not (Get-AzGalleryApplication @gallery -Name $app.Name -ErrorAction SilentlyContinue)) {
        $null = New-AzGalleryApplication @gallery -Name $app.Name -Location $Location -SupportedOSType $app.OS
    }
    $version = @{
        GalleryApplicationName = $app.Name
        Name                   = $app.Version
        Location               = $Location
        PackageFileLink        = $link
        PackageFileName        = $app.PackageFile
        Install                = $app.Install
        # Upgrade in place. Without this, Azure removes the old version first.
        Update                 = $app.Install
        Remove                 = $app.Remove
        TargetRegion           = @($regions | ForEach-Object { @{ Name = $_ } })
    }
    $null = New-AzGalleryApplicationVersion @gallery @version
    [pscustomobject]@{ App = $app.Name; Version = $app.Version; Status = 'Published' }
}
