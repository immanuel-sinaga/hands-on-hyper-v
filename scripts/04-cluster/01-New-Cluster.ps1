#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membangun WSFC CLU-SITEA (10.10.10.30): validasi, cluster, Disk Witness 1 GB, CSV 40 GB.

.NOTES
    Jalankan di: HV-NODE-01 sebagai VDC\Administrator, setelah kedua node terhubung ke iSCSI.
    Test-Cluster di jaringan datar (tanpa VLAN, satu subnet) biasanya memberi peringatan kuning
    soal jaringan; di lab ini aman, dan layak dijelaskan di video.
#>

$ErrorActionPreference = 'Stop'
$nodes   = 'HV-NODE-01', 'HV-NODE-02'
$cluster = 'CLU-SITEA'

Invoke-Command -ComputerName $nodes -ScriptBlock {
    Install-WindowsFeature Failover-Clustering -IncludeManagementTools | Out-Null
}

# --- Siapkan disk iSCSI (sekali saja, dari node ini) ---
Get-Disk | Where-Object { $_.BusType -eq 'iSCSI' -and $_.PartitionStyle -eq 'RAW' } | ForEach-Object {
    $label = if ($_.Size -le 2GB) { 'Quorum' } else { 'CSV01' }
    Set-Disk -Number $_.Number -IsOffline $false
    Initialize-Disk -Number $_.Number -PartitionStyle GPT
    New-Partition -DiskNumber $_.Number -UseMaximumSize |
        Format-Volume -FileSystem NTFS -NewFileSystemLabel $label -Confirm:$false | Out-Null
}

# Semua perintah cluster di bawah memakai cluster LOKAL (node ini anggotanya), bukan nama CLU-SITEA:
# sesaat setelah New-Cluster, nama itu bisa belum ada di DNS ("No such host is known").
if (-not (Get-Cluster -ErrorAction SilentlyContinue)) {
    # --- Validasi (laporan HTML disimpan di %TEMP%) ---
    Test-Cluster -Node $nodes

    # --- Buat cluster tanpa storage, lalu tambah disk secara eksplisit ---
    New-Cluster -Name $cluster -Node $nodes -StaticAddress '10.10.10.30' -NoStorage | Out-Null
}
for ($i = 0; $i -lt 30 -and -not (Get-Cluster -ErrorAction SilentlyContinue); $i++) { Start-Sleep 10 }

$available  = Get-ClusterAvailableDisk
$quorumDisk = $available | Where-Object Size -le 2GB
$csvDisk    = $available | Where-Object Size -gt 2GB

if ($quorumDisk) {
    $res = $quorumDisk | Add-ClusterDisk
    $res.Name = 'Disk-Quorum'
    Set-ClusterQuorum -DiskWitness 'Disk-Quorum'
}
if ($csvDisk) {
    $res = $csvDisk | Add-ClusterDisk
    $res.Name = 'Disk-CSV01'
    Add-ClusterSharedVolume -Name 'Disk-CSV01' | Out-Null
}

Get-ClusterQuorum | Format-List Cluster, QuorumResource
Get-ClusterSharedVolume | Format-Table Name, State, OwnerNode
# CSV sekarang tersedia di C:\ClusterStorage\Volume1 pada kedua node.
