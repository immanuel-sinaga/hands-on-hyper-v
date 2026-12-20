#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Mengaktifkan replikasi asinkron VM-APP-01 dari CLU-SITEA ke HV-DRC-01 (interval 30 detik).

.DESCRIPTION
    Replikasi asinkron: salinan awal dikirim sekali, setelah itu hanya perubahan, setiap 30 detik
    (pilihan Hyper-V Replica: 30, 300, atau 900 detik). Artinya RPO sampai 30 detik: saat bencana, perubahan
    dalam 30 detik terakhir bisa hilang. Itu harga untuk bisa bertahan lintas situs tanpa storage bersama.

    Di video (Scene 7.2) replikasi diaktifkan manual: Failover Cluster Manager > Roles > VM-APP-01 >
    Replication > Enable Replication: replica server HV-DRC-01.vdc.lab, Kerberos (HTTP) port 80,
    frekuensi 30 detik, kirim salinan awal lewat jaringan sekarang. Menjalankan skrip ini setelah langkah
    manual aman: replikasi yang sudah ada ke HV-DRC-01 dilewati.

    Pemeriksaan dulu, tanpa mengubah apa pun: node cluster; VM-APP-01 adalah peran cluster tanpa ISO
    terpasang (ISO di CSV tidak ikut direplikasi; lepas setelah instalasi Alpine); Broker CLU-SITEA-RB
    online; HV-DRC-01 sudah Replica Server dan port 80-nya terjangkau; replikasi yang sudah ada harus ke
    HV-DRC-01. Semua masalah ditampilkan sekaligus.

.NOTES
    Video       : Scene 7.2 (Hyper-V Replica), manual lewat wizard Enable Replication
    Jalankan di : HV-NODE-01 (atau HV-NODE-02) sebagai VDC\Administrator
    Sebelumnya  : 01-Cluster-ReplicaBroker.ps1; 02-DRC-ReplicaServer.ps1 di HV-DRC-01
    Sesudahnya  : tunggu salinan awal selesai, lalu 04-DRC-FailoverIP.ps1 di HV-DRC-01
    Pemulihan   : Remove-VMReplication -ComputerName <node pemilik> -VMName VM-APP-01 (replika di HV-DRC-01 dihapus manual)
#>
param(
    [ValidateSet(30, 300, 900)] [int]$FrequencySec = 30
)

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 23. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi;' -ForegroundColor Yellow
    Write-Host '        yang sudah ada dan sesuai akan dilewati.' -ForegroundColor Yellow
    break
}
$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }
function Test-Port([string]$Target, [int]$Port) {
    $c = [System.Net.Sockets.TcpClient]::new()
    try { $c.ConnectAsync($Target, $Port).Wait(3000) -and $c.Connected } catch { $false } finally { $c.Dispose() }
}

$Vm      = 'VM-APP-01'
$Replica = 'HV-DRC-01.vdc.lab'

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
if ($env:COMPUTERNAME -notin 'HV-NODE-01', 'HV-NODE-02') { Add-Problem 'Mesin' $env:COMPUTERNAME 'HV-NODE-01 atau HV-NODE-02' 'jalankan skrip ini di node cluster' }
$group = Get-ClusterGroup -Name $Vm -ErrorAction SilentlyContinue
$owner = $null; $replication = $null
if (-not $group) {
    Add-Problem "Peran cluster $Vm" '(tidak ada)' 'ada' 'jalankan 04-cluster\02-New-AppVM.ps1 dulu'
} else {
    $owner = $group.OwnerNode.Name
    $dvd = Get-VMDvdDrive -ComputerName $owner -VMName $Vm -ErrorAction SilentlyContinue | Where-Object Path | Select-Object -First 1
    if ($dvd) {
        Add-Problem "ISO di $Vm" $dvd.Path '(tidak ada ISO)' "Set-VMDvdDrive -ComputerName $owner -VMName $Vm -Path `$null (ISO tidak ikut direplikasi dan menghalangi migrasi)"
    }
    $replication = Get-VMReplication -ComputerName $owner -VMName $Vm -ErrorAction SilentlyContinue
}
$broker = Get-ClusterGroup -Name 'CLU-SITEA-RB' -ErrorAction SilentlyContinue
if (-not $broker -or "$($broker.State)" -ne 'Online') {
    Add-Problem 'Broker CLU-SITEA-RB' $(if ($broker) { "$($broker.State)" } else { '(tidak ada)' }) 'Online' 'jalankan 01-Cluster-ReplicaBroker.ps1 (atau Failover Cluster Manager > Roles > CLU-SITEA-RB > Start Role)'
}
if ($replication) {
    if ("$($replication.ReplicaServer)" -notlike 'HV-DRC-01*') {
        Add-Problem "Replikasi $Vm" "ke $($replication.ReplicaServer)" "ke $Replica" "Remove-VMReplication -ComputerName $owner -VMName $Vm, lalu jalankan skrip ini lagi"
    } else { Write-Step "replikasi $Vm ke HV-DRC-01 sudah ada (State $($replication.State), Health $($replication.Health))" }
} else {
    try { $rs = Get-VMReplicationServer -ComputerName 'HV-DRC-01' } catch { $rs = $null }
    if (-not $rs -or -not $rs.ReplicationEnabled) {
        Add-Problem 'Replica Server HV-DRC-01' 'belum aktif / tidak terjangkau' 'aktif' 'jalankan 02-DRC-ReplicaServer.ps1 di HV-DRC-01'
    } elseif (-not (Test-Port 'HV-DRC-01.vdc.lab' 80)) {
        Add-Problem 'Port 80 HV-DRC-01' 'tidak terjangkau' 'terjangkau' 'aturan firewall Hyper-V Replica HTTP Listener di HV-DRC-01 (02-DRC-ReplicaServer.ps1) dan RTR-01 menyala'
    } else { Write-Step "replikasi $Vm ke HV-DRC-01 akan diaktifkan (interval $FrequencySec detik)" }
}

if ($Problems.Count) {
    Write-Host ''
    $Problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki $($Problems.Count) masalah di atas, lalu jalankan skrip ini lagi." -ForegroundColor Yellow
    exit 1
}
Write-Host '  Semua pemeriksaan lulus.' -ForegroundColor Green

# ================================================================= KERJAKAN
if (-not $replication) {
    $script:Step = 'aktifkan replikasi'
    Enable-VMReplication -ComputerName $owner -VMName $Vm `
        -ReplicaServerName $Replica `
        -ReplicaServerPort 80 `
        -AuthenticationType Kerberos `
        -ReplicationFrequencySec $FrequencySec
    Start-VMInitialReplication -ComputerName $owner -VMName $Vm
    Write-Host "  Replikasi $Vm -> $Replica diaktifkan; salinan awal dikirim." -ForegroundColor Green
}

Get-VMReplication -ComputerName $owner -VMName $Vm | Format-Table Name, State, Health, Mode, FrequencySec, PrimaryServer, ReplicaServer
Write-Host 'Selanjutnya: tunggu State = Replicating, lalu 04-DRC-FailoverIP.ps1 di HV-DRC-01.' -ForegroundColor Yellow
