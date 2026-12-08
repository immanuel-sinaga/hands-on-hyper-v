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

# --- Validasi (laporan HTML disimpan di %TEMP%) ---
Test-Cluster -Node $nodes -Include 'Inventory', 'Network', 'System Configuration', 'Storage', 'Hyper-V Configuration'

# --- Buat cluster tanpa storage, lalu tambah disk secara eksplisit ---
if (-not (Get-Cluster -Name $cluster -ErrorAction SilentlyContinue)) {
    New-Cluster -Name $cluster -Node $nodes -StaticAddress '10.10.10.30' -NoStorage | Out-Null
}

$available  = Get-ClusterAvailableDisk -Cluster $cluster
$quorumDisk = $available | Where-Object Size -le 2GB
$csvDisk    = $available | Where-Object Size -gt 2GB

if ($quorumDisk) {
    $res = $quorumDisk | Add-ClusterDisk -Cluster $cluster
    $res.Name = 'Disk-Quorum'
    Set-ClusterQuorum -Cluster $cluster -DiskWitness 'Disk-Quorum'
}
if ($csvDisk) {
    $res = $csvDisk | Add-ClusterDisk -Cluster $cluster
    $res.Name = 'Disk-CSV01'
    Add-ClusterSharedVolume -Cluster $cluster -Name 'Disk-CSV01' | Out-Null
}

Get-ClusterQuorum -Cluster $cluster | Format-List Cluster, QuorumResource
Get-ClusterSharedVolume -Cluster $cluster | Format-Table Name, State, OwnerNode
# CSV sekarang tersedia di C:\ClusterStorage\Volume1 pada kedua node.
