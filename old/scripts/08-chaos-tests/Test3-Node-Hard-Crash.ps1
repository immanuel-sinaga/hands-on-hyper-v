#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Uji 3 - Node Hard Crash: matikan paksa node yang sedang menjalankan VM-APP-01 (simulasi mati listrik).

.DESCRIPTION
    Hasil yang diharapkan: WSFC mendeteksi heartbeat hilang (UDP 3343) dalam hitungan detik. Node yang mati
    ditandai Isolated dan VM-APP-01 menjadi Unmonitored: cluster menunggu ResiliencyDefaultPeriod (default
    240 detik) kalau-kalau node itu hanya putus sesaat. Setelah itu VM-APP-01 di-restart otomatis di node
    yang tersisa. Ini restart, bukan migrasi: ping putus selama deteksi + tunggu 240 detik + boot
    (gladi: +-4,5 menit sampai web kembali). Tidak ada data hilang (disk di CSV, RPO 0); yang dibayar
    adalah waktu (RTO). Node yang tersisa masih menjangkau Disk Witness: 2 dari 3 suara, jadi berhak
    mengambil alih.
    Cek nilainya:  (Get-Cluster).ResiliencyDefaultPeriod  dan  (Get-ClusterGroup VM-APP-01).ResiliencyPeriod
    (-1 = ikut nilai cluster).

    URUTAN PENTING: matikan node yang SEDANG menjalankan VM (setelah Uji 2 biasanya HV-NODE-02). Jika node
    yang salah dimatikan, cluster tidak perlu failover dan uji terlihat "tidak terjadi apa-apa".
    Cek dulu di node:  Get-ClusterGroup VM-APP-01 | Select-Object OwnerNode

    Di video (Scene 8.4) dilakukan lewat GUI: Hyper-V Manager laptop > node pemilik > Turn Off.
    Perintahnya (slide 24) sama dengan isi skrip ini.

    Pemeriksaan dulu: kedua node berjalan (jika node lain mati, mematikan pemilik = seluruh cluster padam).

.NOTES
    Video       : Scene 8.4 (Uji 3), GUI di Hyper-V Manager laptop
    Jalankan di : laptop (L0), PowerShell sebagai Administrator
    Sebelumnya  : Test2-Live-Migration.ps1 (catat pemilik baru)
    Sesudahnya  : Start-VM -Name <node>; tunggu Up; replikasi biasanya perlu dipulihkan sebelum Uji 4:
                  Restore-AfterTests.ps1 (dari laptop)
    Pemulihan   : Restore-AfterTests.ps1
#>
param(
    [Parameter(Mandatory)]
    [ValidateSet('HV-NODE-01', 'HV-NODE-02')]
    [string]$OwnerNode
)
$ErrorActionPreference = 'Stop'

$problems = @()
foreach ($n in 'HV-NODE-01', 'HV-NODE-02') {
    $vm = Get-VM -Name $n -ErrorAction SilentlyContinue
    if (-not $vm -or "$($vm.State)" -ne 'Running') {
        $problems += "[GAGAL] ${n}: ditemukan '$(if ($vm) { $vm.State } else { 'tidak ada' })', seharusnya 'Running'.`n        Perbaiki: Start-VM -Name $n, tunggu Up di Failover Cluster Manager, lalu ulangi"
    }
}
if ($problems) {
    $problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki masalah di atas, lalu jalankan skrip ini lagi." -ForegroundColor Yellow
    exit 1
}

Write-Host "Mematikan paksa $OwnerNode (Turn Off, bukan Shut Down)..." -ForegroundColor Red
Stop-VM -Name $OwnerNode -TurnOff -Force

Write-Host 'Pantau Failover Cluster Manager / SCVMM. Nyalakan lagi setelah selesai:' -ForegroundColor Yellow
Write-Host "  Start-VM -Name $OwnerNode   lalu  Restore-AfterTests.ps1 (memulihkan replikasi sebelum Uji 4)"
