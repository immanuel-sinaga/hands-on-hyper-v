#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Uji 2 - Live Migration: pindahkan VM-APP-01 ke node lain saat berjalan.

.DESCRIPTION
    Sebelum menjalankan: dari DC-01 jalankan  ping -t 10.10.10.100  dan buka http://10.10.10.100 di browser DC-01.
    Hasil yang diharapkan: ping dan web tetap jalan. Isi memori disalin ke node tujuan selagi VM melayani;
    di akhir migrasi VM dijeda sesaat (blackout) untuk menyalin sisa memori, jadi 0-1 ping bisa hilang;
    koneksi TCP bertahan. Disk tidak disalin: sudah ada di CSV.

    Di video (Scene 8.3) dilakukan lewat GUI: Failover Cluster Manager > Roles > VM-APP-01 > Move >
    Live Migration > Select Node > node lain. Perintahnya (slide 24) sama dengan isi skrip ini.

    Urutan penting: setelah uji ini VM-APP-01 berjalan di node lain (biasanya HV-NODE-02). Node INILAH yang
    dimatikan di Uji 3.

    Pemeriksaan dulu: VM-APP-01 peran cluster yang Online, kedua node Up, node tujuan bukan pemilik saat ini.

.NOTES
    Video       : Scene 8.3 (Uji 2), GUI di Failover Cluster Manager
    Jalankan di : HV-NODE-01 atau HV-NODE-02 sebagai VDC\Administrator
    Sebelumnya  : Test1-SET-Teaming.ps1
    Sesudahnya  : catat pemilik baru (Get-ClusterGroup VM-APP-01), lalu Test3-Node-Hard-Crash.ps1 dari laptop
    Pemulihan   : migrasi kembali dengan skrip ini (tanpa -TargetNode)
#>
param(
    [string]$TargetNode
)
$ErrorActionPreference = 'Stop'

# Cluster lokal (node ini anggotanya): tidak bergantung pada DNS untuk nama CLU-SITEA.
$problems = @()
$group = Get-ClusterGroup -Name 'VM-APP-01' -ErrorAction SilentlyContinue
$nodes = @(Get-ClusterNode -ErrorAction SilentlyContinue)
if (-not $group -or "$($group.State)" -ne 'Online') {
    $problems += "[GAGAL] Peran VM-APP-01: ditemukan '$(if ($group) { $group.State } else { 'tidak ada' })', seharusnya 'Online'.`n        Perbaiki: Failover Cluster Manager > Roles > VM-APP-01 > Start Role (atau Start-ClusterGroup VM-APP-01)"
}
$down = @($nodes | Where-Object { "$($_.State)" -ne 'Up' })
if ($down) {
    $problems += "[GAGAL] Node cluster: ditemukan '$(($down | ForEach-Object { "$($_.Name) $($_.State)" }) -join ', ')', seharusnya 'kedua node Up'.`n        Perbaiki: nyalakan node itu (di laptop: Start-VM -Name <node>), tunggu Up di Failover Cluster Manager, lalu ulangi"
}
if ($group -and -not $problems) {
    if (-not $TargetNode) {
        $TargetNode = ($nodes | Where-Object Name -ne $group.OwnerNode.Name | Select-Object -First 1).Name
    } elseif ($TargetNode -eq $group.OwnerNode.Name -or $TargetNode -notin $nodes.Name) {
        $problems += "[GAGAL] -TargetNode: ditemukan '$TargetNode', seharusnya 'node lain selain pemilik ($($group.OwnerNode.Name))'.`n        Perbaiki: jalankan tanpa -TargetNode, atau sebut node lainnya"
    }
}
if ($problems) {
    $problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki masalah di atas, lalu jalankan skrip ini lagi." -ForegroundColor Yellow
    exit 1
}

Write-Host "VM-APP-01: $($group.OwnerNode.Name) -> $TargetNode (Live)" -ForegroundColor Cyan
Move-ClusterVirtualMachineRole -Name 'VM-APP-01' -Node $TargetNode -MigrationType Live

Get-ClusterGroup -Name 'VM-APP-01' | Format-Table Name, OwnerNode, State
Write-Host "Uji 3 mematikan node pemilik ini: Test3-Node-Hard-Crash.ps1 -OwnerNode $TargetNode (dari laptop)." -ForegroundColor Yellow
