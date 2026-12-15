#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Uji 1 - SET Teaming HA: putuskan Uplink-1 dari HV-NODE-01, lalu sambungkan lagi.

.DESCRIPTION
    Sebelum menjalankan: di DC-01 jalankan  ping -t 10.10.10.21
    (atau dari laptop jika laptop masih punya IP 10.10.10.254 dari Build-Lab.ps1).
    Hasil yang diharapkan: trafik pindah ke Uplink-2. Wajar 1-2 paket ICMP hilang saat
    link-state terdeteksi.

.NOTES
    Jalankan di: laptop (L0).
#>
param(
    [string]$VMName  = 'HV-NODE-01',
    [string]$Adapter = 'Uplink-1',
    [string]$Switch  = 'vSW-SiteA',
    [int]$HoldSeconds = 20
)

Write-Host "Memutus $Adapter di $VMName..." -ForegroundColor Red
Disconnect-VMNetworkAdapter -VMName $VMName -Name $Adapter

Write-Host "Tahan $HoldSeconds detik. Perhatikan ping." -ForegroundColor Yellow
Start-Sleep -Seconds $HoldSeconds

Write-Host "Menyambungkan kembali $Adapter ke $Switch..." -ForegroundColor Green
Connect-VMNetworkAdapter -VMName $VMName -Name $Adapter -SwitchName $Switch
