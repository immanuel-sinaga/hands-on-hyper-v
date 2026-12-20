#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Menjadikan HV-DRC-01 Replica Server (Kerberos/HTTP port 80) dengan penyimpanan di disk 40 GB.

.NOTES
    Jalankan di: HV-DRC-01 sebagai VDC\Administrator.
    Lab: replikasi diizinkan dari server terautentikasi mana pun di domain.
    Di akhir: uji koneksi arah balik ke CLU-SITEA-RB (dibuat oleh 01-Cluster-ReplicaBroker.ps1), diulang hingga
    10 menit karena nama broker baru bisa belum ada di DNS Site B (DC-02) sesaat setelah dibuat.
#>
param(
    [string]$DriveLetter = 'R'
)

$ErrorActionPreference = 'Stop'

# Disk replika 40 GB dari 00-host/00-Setup-Lab.ps1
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

# --- Uji arah balik: HV-DRC-01 -> CLU-SITEA-RB (dipakai saat Reverse Replication / failback) ---
$deadline = (Get-Date).AddMinutes(10); $ok = $false
do {
    Clear-DnsClientCache
    try {
        Test-VMReplicationConnection -ReplicaServerName 'CLU-SITEA-RB.vdc.lab' -ReplicaServerPort 80 -AuthenticationType Kerberos -ErrorAction Stop
        $ok = $true
    } catch { $last = $_.Exception.Message; Start-Sleep -Seconds 30 }
} until ($ok -or (Get-Date) -gt $deadline)
if (-not $ok) { Write-Warning "Arah balik ke CLU-SITEA-RB belum bisa: $last" }
