#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Menjadikan DC-01 iSCSI Target: LUN-Quorum (1 GB) dan LUN-CSV-01 (40 GB), keduanya dynamic.

.DESCRIPTION
    - Disk data 60 GB (dibuat oleh 00-host/00-Setup-Lab.ps1) diinisialisasi sebagai E:.
    - Target "CLU-SITEA" hanya mengizinkan HV-NODE-01 (10.10.10.21) dan HV-NODE-02 (10.10.10.22).

.NOTES
    Jalankan di: DC-01.
    Kompromi lab: di produksi, DC sebaiknya tidak merangkap storage. Di laptop ini menghemat
    satu VM SAN (~4 GB RAM).
#>
param(
    [string]$DriveLetter = 'E'
)

$ErrorActionPreference = 'Stop'

Install-WindowsFeature FS-iSCSITarget-Server -IncludeManagementTools

# Inisialisasi disk data jika masih RAW.
$raw = Get-Disk | Where-Object PartitionStyle -eq 'RAW' | Select-Object -First 1
if ($raw) {
    $raw | Initialize-Disk -PartitionStyle GPT -PassThru |
        New-Partition -DriveLetter $DriveLetter -UseMaximumSize |
        Format-Volume -FileSystem NTFS -NewFileSystemLabel 'iSCSI' -Confirm:$false | Out-Null
}

$dir = "${DriveLetter}:\iSCSI"
New-Item -ItemType Directory -Path $dir -Force | Out-Null

$luns = @(
    @{ Path = "$dir\LUN-Quorum.vhdx"; Size = 1GB;  Desc = 'WSFC Disk Witness' }
    @{ Path = "$dir\LUN-CSV-01.vhdx"; Size = 40GB; Desc = 'Cluster Shared Volume (VM-APP-01)' }
)
foreach ($lun in $luns) {
    if (-not (Get-IscsiVirtualDisk -Path $lun.Path -ErrorAction SilentlyContinue)) {
        New-IscsiVirtualDisk -Path $lun.Path -SizeBytes $lun.Size -Description $lun.Desc | Out-Null
    }
}

if (-not (Get-IscsiServerTarget -TargetName 'CLU-SITEA' -ErrorAction SilentlyContinue)) {
    New-IscsiServerTarget -TargetName 'CLU-SITEA' `
        -InitiatorIds 'IPAddress:10.10.10.21', 'IPAddress:10.10.10.22' | Out-Null
}
foreach ($lun in $luns) {
    Add-IscsiVirtualDiskTargetMapping -TargetName 'CLU-SITEA' -Path $lun.Path -ErrorAction SilentlyContinue
}

Get-IscsiServerTarget -TargetName 'CLU-SITEA' | Format-List TargetName, TargetIqn, InitiatorIds, LunMappings
