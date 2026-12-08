#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Menjadikan HV-DRC-01 Replica Server (Kerberos/HTTP port 80) dengan penyimpanan di disk 40 GB.

.NOTES
    Jalankan di: HV-DRC-01 sebagai VDC\Administrator.
    Lab: replikasi diizinkan dari server terautentikasi mana pun di domain.
#>
param(
    [string]$DriveLetter = 'R'
)

$ErrorActionPreference = 'Stop'

# Disk replika 40 GB dari 02-New-LabVMs.ps1
$raw = Get-Disk | Where-Object PartitionStyle -eq 'RAW' | Select-Object -First 1
if ($raw) {
    $raw | Initialize-Disk -PartitionStyle GPT -PassThru |
        New-Partition -DriveLetter $DriveLetter -UseMaximumSize |
        Format-Volume -FileSystem NTFS -NewFileSystemLabel 'Replica' -Confirm:$false | Out-Null
}
$store = "${DriveLetter}:\Replica"
New-Item -ItemType Directory -Path $store -Force | Out-Null

Set-VMReplicationServer `
    -ReplicationEnabled $true `
    -AllowedAuthenticationType Kerberos `
    -KerberosAuthenticationPort 80 `
    -ReplicationAllowedFromAnyServer $true `
    -DefaultStorageLocation $store

Enable-NetFirewallRule -DisplayName 'Hyper-V Replica HTTP Listener (TCP-In)'

Get-VMReplicationServer | Format-List *
