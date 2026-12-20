#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membangun WSFC CLU-SITEA (10.10.10.30): validasi, cluster, Disk Witness 1 GB, CSV 40 GB.

.DESCRIPTION
    Kenapa: high availability. Jika satu node mati, node lain menjalankan VM-APP-01 dari disk bersama.
      - Test-Cluster: validasi dulu. Di jaringan datar (satu subnet, tanpa VLAN) biasanya ada peringatan
        kuning soal jaringan; di lab ini aman dan disengaja, layak dijelaskan di video.
      - Disk Witness (LUN 1 GB): suara ketiga quorum. Dua node = dua suara, seri; node yang masih
        menjangkau disk witness memegang 2 dari 3 suara dan berhak menjalankan VM (mencegah split-brain).
      - CSV (LUN 40 GB): kedua node memakai disk yang sama di C:\ClusterStorage\Volume1, jadi saat VM
        pindah node, disknya tidak ikut pindah.

    Di video (Scene 5.1-5.2) cluster dibangun manual di Failover Cluster Manager: Validate Configuration,
    Create Cluster (CLU-SITEA, 10.10.10.30), lalu disk witness dan Add to Cluster Shared Volumes.
    Menjalankan skrip ini setelah langkah manual aman: yang sudah ada dan sesuai dilewati.

    Pemeriksaan dulu, tanpa mengubah apa pun:
      - Dijalankan di HV-NODE-01 atau HV-NODE-02 sebagai akun domain (VDC\Administrator).
      - Node lain terjangkau lewat WinRM; disk iSCSI 1 GB dan 40 GB terlihat di node ini.
      - Cluster yang sudah ada harus bernama CLU-SITEA, alamat 10.10.10.30, dengan kedua node.
      - Quorum yang sudah diatur harus Disk Witness.
    Semua masalah ditampilkan sekaligus.

.NOTES
    Video       : Scene 5.1-5.2 (Cluster & quorum), manual di Failover Cluster Manager
    Jalankan di : HV-NODE-01 (atau HV-NODE-02) sebagai VDC\Administrator, PowerShell sebagai Administrator
    Sebelumnya  : 02-storage\02-Node-iSCSI-Initiator.ps1 di kedua node
    Sesudahnya  : 07-alpine\rtr-01-temp-internet.sh on (di RTR-01), lalu 02-New-AppVM.ps1
    Pemulihan   : Failover Cluster Manager > More Actions > Destroy Cluster (lalu disk iSCSI bisa dipakai ulang)
#>

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 17. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi;' -ForegroundColor Yellow
    Write-Host '        yang sudah ada dan sesuai akan dilewati.' -ForegroundColor Yellow
    break
}
$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }
# Disk cluster yang sudah ada (mis. ditambahkan wizard), dikenali dari ukurannya:
# parameter DiskIdGuid resource cluster = Guid disk GPT di Get-Disk.
function Get-AvailableClusterDisk([scriptblock]$SizeTest) {
    Get-ClusterResource | Where-Object { $_.ResourceType -eq 'Physical Disk' -and $_.OwnerGroup -eq 'Available Storage' } | Where-Object {
        $g = ($_ | Get-ClusterParameter -Name DiskIdGuid -ErrorAction SilentlyContinue).Value
        $d = if ($g) { Get-Disk | Where-Object { $_.Guid -eq $g } | Select-Object -First 1 }
        $d -and (& $SizeTest $d.Size)
    } | Select-Object -First 1
}

$Nodes     = 'HV-NODE-01', 'HV-NODE-02'
$Cluster   = 'CLU-SITEA'
$ClusterIp = '10.10.10.30'

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
$me = $env:COMPUTERNAME
if ($me -notin $Nodes) {
    Add-Problem 'Mesin' $me 'HV-NODE-01 atau HV-NODE-02' 'jalankan skrip ini di salah satu node cluster'
}
$who = "$env:USERDOMAIN\$env:USERNAME"
if ($env:USERDOMAIN -ne 'VDC') {
    Add-Problem 'Akun' $who 'akun domain, mis. VDC\Administrator' 'logout, login sebagai VDC\Administrator, lalu jalankan lagi'
}
$other = $Nodes | Where-Object { $_ -ne $me } | Select-Object -First 1
if ($me -in $Nodes) {
    try { Test-WSMan -ComputerName $other -ErrorAction Stop | Out-Null }
    catch { Add-Problem "Koneksi ke $other (WinRM)" 'gagal' 'terjangkau' "cek $other menyala, sudah join vdc.lab, dan bisa di-ping dari node ini" }

    $iscsi = @(Get-Disk | Where-Object BusType -eq 'iSCSI')
    $sizes = @($iscsi | ForEach-Object { [math]::Round($_.Size / 1GB) }) | Sort-Object
    if (($sizes -join ',') -ne '1,40') {
        Add-Problem 'Disk iSCSI di node ini' $(if ($sizes) { ($sizes -join ' GB, ') + ' GB' } else { '(tidak ada)' }) '1 GB dan 40 GB' `
            'jalankan 02-storage\02-Node-iSCSI-Initiator.ps1 di kedua node (dan 01-DC01-iSCSI-Target.ps1 di DC-01)'
    }
}

$clusterExists = $false
if ((Get-WindowsFeature Failover-Clustering).Installed) {
    $c = Get-Cluster -ErrorAction SilentlyContinue
    if ($c) {
        $clusterExists = $true
        $ipRes = Get-ClusterResource -ErrorAction SilentlyContinue | Where-Object { $_.ResourceType -eq 'IP Address' -and $_.OwnerGroup -eq 'Cluster Group' } | Select-Object -First 1
        $ip = if ($ipRes) { ($ipRes | Get-ClusterParameter -Name Address).Value }
        $members = @(Get-ClusterNode | ForEach-Object Name) | Sort-Object
        if ($c.Name -ne $Cluster) {
            Add-Problem 'Nama cluster' $c.Name $Cluster 'cluster dibuat dengan nama lain: Failover Cluster Manager > Destroy Cluster, lalu buat ulang sebagai CLU-SITEA (atau jalankan skrip ini setelah dihancurkan)'
        }
        if ($ip -ne $ClusterIp) {
            Add-Problem 'Alamat cluster' "$ip" $ClusterIp "Failover Cluster Manager > CLU-SITEA > Cluster Core Resources > IP Address > Properties > Static IP = $ClusterIp"
        }
        if (($members -join ',') -ne (($Nodes | Sort-Object) -join ',')) {
            Add-Problem 'Node cluster' ($members -join ', ') ($Nodes -join ', ') 'Failover Cluster Manager > Nodes > Add Node (node yang kurang)'
        }
        $q = Get-ClusterQuorum
        if ($q.QuorumResource -and "$($q.QuorumResource.ResourceType)" -ne 'Physical Disk') {
            Add-Problem 'Quorum' "$($q.QuorumType) ($($q.QuorumResource.Name))" 'Disk Witness (LUN 1 GB)' `
                'Failover Cluster Manager > More Actions > Configure Cluster Quorum Settings > Select the quorum witness > Configure a disk witness > disk 1 GB'
        }
        if (-not $Problems.Count) { Write-Step "cluster $Cluster ($ClusterIp) sudah ada dengan kedua node" }
    }
}

if ($Problems.Count) {
    Write-Host ''
    $Problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki $($Problems.Count) masalah di atas, lalu jalankan skrip ini lagi." -ForegroundColor Yellow
    exit 1
}
Write-Host '  Semua pemeriksaan lulus.' -ForegroundColor Green

# ================================================================= KERJAKAN
$script:Step = 'fitur Failover Clustering'
Invoke-Command -ComputerName $Nodes -ScriptBlock {
    if (-not (Get-WindowsFeature Failover-Clustering).Installed) {
        Install-WindowsFeature Failover-Clustering -IncludeManagementTools | Out-Null
        "  Failover Clustering terpasang di $env:COMPUTERNAME."
    }
}

$script:Step = 'disk iSCSI'
# Disk kosong disiapkan sekali dari node ini; disk yang sudah disiapkan (mis. manual) dibiarkan.
Get-Disk | Where-Object { $_.BusType -eq 'iSCSI' -and $_.PartitionStyle -eq 'RAW' } | ForEach-Object {
    $label = if ($_.Size -le 2GB) { 'Quorum' } else { 'CSV01' }
    Set-Disk -Number $_.Number -IsOffline $false
    Initialize-Disk -Number $_.Number -PartitionStyle GPT
    New-Partition -DiskNumber $_.Number -UseMaximumSize |
        Format-Volume -FileSystem NTFS -NewFileSystemLabel $label -Confirm:$false | Out-Null
    Write-Host "  Disk $([math]::Round($_.Size / 1GB)) GB disiapkan ($label)." -ForegroundColor Green
}

# Semua perintah cluster di bawah memakai cluster LOKAL (node ini anggotanya), bukan nama CLU-SITEA:
# sesaat setelah New-Cluster, nama itu bisa belum ada di DNS ("No such host is known").
$script:Step = 'validasi dan pembuatan cluster'
if (-not $clusterExists) {
    Write-Host '  Validasi (Test-Cluster); laporan HTML disimpan di %TEMP%...' -ForegroundColor Gray
    Test-Cluster -Node $Nodes | Out-Null
    New-Cluster -Name $Cluster -Node $Nodes -StaticAddress $ClusterIp -NoStorage | Out-Null
    for ($i = 0; $i -lt 30 -and -not (Get-Cluster -ErrorAction SilentlyContinue); $i++) { Start-Sleep 10 }
    Write-Host "  Cluster $Cluster ($ClusterIp) dibuat." -ForegroundColor Green
}

$script:Step = 'disk witness'
$available = @(Get-ClusterAvailableDisk -ErrorAction SilentlyContinue)
$q = Get-ClusterQuorum
if ($q.QuorumResource) { Write-Step "quorum sudah Disk Witness ($($q.QuorumResource.Name))" }
else {
    $quorumDisk = $available | Where-Object Size -le 2GB | Select-Object -First 1
    if ($quorumDisk) {
        $res = $quorumDisk | Add-ClusterDisk
        $res.Name = 'Disk-Quorum'
    } else {
        $res = Get-AvailableClusterDisk { param($size) $size -le 2GB }
    }
    if (-not $res) { throw 'Disk 1 GB untuk witness tidak ditemukan di cluster (lihat Failover Cluster Manager > Storage > Disks).' }
    Set-ClusterQuorum -DiskWitness $res.Name | Out-Null
    Write-Host "  Disk Witness diatur ($($res.Name))." -ForegroundColor Green
}

$script:Step = 'Cluster Shared Volume'
if (Get-ClusterSharedVolume -ErrorAction SilentlyContinue) { Write-Step 'CSV sudah ada' }
else {
    $csvDisk = @(Get-ClusterAvailableDisk -ErrorAction SilentlyContinue) | Where-Object Size -gt 2GB | Select-Object -First 1
    if ($csvDisk) {
        $res = $csvDisk | Add-ClusterDisk
        $res.Name = 'Disk-CSV01'
        Add-ClusterSharedVolume -Name $res.Name | Out-Null
    } else {
        # Disk 40 GB sudah menjadi disk cluster (mis. "Add all eligible storage" di wizard), belum CSV.
        $res = Get-AvailableClusterDisk { param($size) $size -gt 2GB }
        if (-not $res) { throw 'Disk 40 GB untuk CSV tidak ditemukan di cluster (lihat Failover Cluster Manager > Storage > Disks).' }
        Add-ClusterSharedVolume -Name $res.Name | Out-Null
    }
    Write-Host "  CSV dibuat dari $($res.Name)." -ForegroundColor Green
}

Get-ClusterQuorum | Format-List Cluster, QuorumResource
Get-ClusterSharedVolume | Format-Table Name, State, OwnerNode
if (-not (Test-Path 'C:\ClusterStorage\Volume1')) { Write-Warning 'C:\ClusterStorage\Volume1 belum terlihat; cek Failover Cluster Manager > Storage > Disks.' }
Write-Host 'Selanjutnya: rtr-01-temp-internet.sh on (di RTR-01), salin ISO Alpine ke CSV, lalu 02-New-AppVM.ps1.' -ForegroundColor Yellow
