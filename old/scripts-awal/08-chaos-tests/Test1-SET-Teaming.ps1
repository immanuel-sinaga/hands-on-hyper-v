#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Uji 1 - SET Teaming HA: putuskan Uplink-1 dari HV-NODE-01, tahan 20 detik, lalu sambungkan lagi.

.DESCRIPTION
    Sebelum menjalankan: di DC-01 jalankan  ping -t 10.10.10.21
    Hasil yang diharapkan: trafik pindah ke Uplink-2, koneksi tetap hidup. 0-2 paket ICMP bisa hilang saat
    link-state terdeteksi (gladi: 0 dari 50). Itu bukan kegagalan: itu waktu yang dibutuhkan switch untuk
    menyadari link mati sebelum memindahkan trafik.

    Di video (Scene 8.2) dilakukan lewat GUI: Hyper-V Manager laptop > HV-NODE-01 > Settings > Uplink-1 >
    Virtual switch = Not connected; 20 detik kemudian kembalikan ke vSW-SiteA. Perintahnya (slide 23) sama
    dengan isi skrip ini.

    Pemeriksaan dulu: VM berjalan dan Uplink-1 saat ini terhubung (jika sudah terputus dari uji sebelumnya,
    skrip berhenti dan memberi perintah untuk menyambungkannya kembali).

.NOTES
    Video       : Scene 8.2 (Uji 1), GUI di Hyper-V Manager laptop
    Jalankan di : laptop (L0), PowerShell sebagai Administrator
    Sebelumnya  : semua tahap lab selesai; 07-replica\02-Test-FailoverIP.ps1 LULUS
    Sesudahnya  : Test2-Live-Migration.ps1 (di HV-NODE-01/02)
    Pemulihan   : Connect-VMNetworkAdapter -VMName HV-NODE-01 -Name Uplink-1 -SwitchName vSW-SiteA
#>
param(
    [string]$VMName  = 'HV-NODE-01',
    [string]$Adapter = 'Uplink-1',
    [string]$Switch  = 'vSW-SiteA',
    [int]$HoldSeconds = 20
)
$ErrorActionPreference = 'Stop'

$problems = @()
$vm = Get-VM -Name $VMName -ErrorAction SilentlyContinue
if (-not $vm -or "$($vm.State)" -ne 'Running') {
    $problems += "[GAGAL] ${VMName}: ditemukan '$(if ($vm) { $vm.State } else { 'tidak ada' })', seharusnya 'Running'.`n        Perbaiki: Start-VM -Name $VMName, tunggu sampai siap, lalu ulangi"
} else {
    $nic = Get-VMNetworkAdapter -VMName $VMName -Name $Adapter -ErrorAction SilentlyContinue
    if (-not $nic) {
        $problems += "[GAGAL] Adapter $Adapter di ${VMName}: ditemukan 'tidak ada', seharusnya 'ada'.`n        Perbaiki: lihat Get-VMNetworkAdapter -VMName $VMName"
    } elseif ($nic.SwitchName -ne $Switch) {
        $problems += "[GAGAL] Adapter $Adapter di ${VMName}: ditemukan '$(if ($nic.SwitchName) { $nic.SwitchName } else { 'tidak terhubung' })', seharusnya '$Switch'.`n        Perbaiki: Connect-VMNetworkAdapter -VMName $VMName -Name $Adapter -SwitchName $Switch, tunggu ping normal, lalu ulangi"
    }
}
if ($problems) {
    $problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki masalah di atas, lalu jalankan skrip ini lagi." -ForegroundColor Yellow
    exit 1
}

Write-Host "Memutus $Adapter di $VMName..." -ForegroundColor Red
Disconnect-VMNetworkAdapter -VMName $VMName -Name $Adapter

Write-Host "Tahan $HoldSeconds detik. Perhatikan ping." -ForegroundColor Yellow
Start-Sleep -Seconds $HoldSeconds

Write-Host "Menyambungkan kembali $Adapter ke $Switch..." -ForegroundColor Green
Connect-VMNetworkAdapter -VMName $VMName -Name $Adapter -SwitchName $Switch
