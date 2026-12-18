#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Uji 3 - Node Hard Crash: matikan paksa node yang sedang menjalankan VM-APP-01
    (simulasi mati listrik).

.DESCRIPTION
    Hasil yang diharapkan: WSFC mendeteksi heartbeat hilang (UDP 3343) dalam hitungan detik.
    Node yang mati ditandai Isolated dan VM-APP-01 menjadi Unmonitored: cluster menunggu
    ResiliencyDefaultPeriod (default 240 detik) kalau-kalau node itu hanya putus sesaat.
    Setelah itu VM-APP-01 di-restart otomatis di node yang tersisa. Ini restart, bukan migrasi:
    ping putus selama deteksi + tunggu 240 detik + boot (gladi: +-4,5 menit sampai web kembali).
    Cek nilainya:  (Get-Cluster).ResiliencyDefaultPeriod  dan  (Get-ClusterGroup VM-APP-01).ResiliencyPeriod
    (-1 = ikut nilai cluster).

.NOTES
    Jalankan di: laptop (L0).
    Cek dulu pemilik VM (di node):  Get-ClusterGroup VM-APP-01 | Select OwnerNode
#>
param(
    [Parameter(Mandatory)]
    [ValidateSet('HV-NODE-01', 'HV-NODE-02')]
    [string]$OwnerNode
)

Write-Host "Mematikan paksa $OwnerNode (Turn Off, bukan Shut Down)..." -ForegroundColor Red
Stop-VM -Name $OwnerNode -TurnOff -Force

Write-Host 'Pantau Failover Cluster Manager / SCVMM. Nyalakan lagi setelah selesai:' -ForegroundColor Yellow
Write-Host "  Start-VM -Name $OwnerNode"
