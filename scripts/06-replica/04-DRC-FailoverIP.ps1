#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Mengatur IP failover VM-APP-01 di Site B (10.20.20.100) pada VM replika di HV-DRC-01.

.DESCRIPTION
    Kenapa: di Site A VM-APP-01 memakai 10.10.10.100. Jika ia bangun di Site B dengan alamat yang sama,
    tidak ada yang bisa menjangkaunya (subnet berbeda). Saat failover, Hyper-V mengirim pengaturan ini ke
    dalam VM lewat KVP (saluran pertukaran data host-VM). Windows punya penerimanya sendiri; Alpine tidak,
    jadi VM-APP-01 memakai skrip kecil hv_set_ifconfig (07-alpine) untuk menerapkannya.

    Di video (Scene 7.3) ini diatur manual: Hyper-V Manager (HV-DRC-01) > VM-APP-01 > Settings >
    Network Adapter > Failover TCP/IP: IPv4 10.20.20.100 / 255.255.255.0, gateway 10.20.20.1,
    DNS 10.20.20.10. Menjalankan skrip ini setelah langkah manual aman: nilai yang sama dilewati.

    Pemeriksaan dulu, tanpa mengubah apa pun: dijalankan di HV-DRC-01; VM replika VM-APP-01 ada (salinan
    awal selesai); NIC-nya belum terhubung atau terhubung ke SET-vSwitch; Failover TCP/IP yang sudah diisi
    harus sesuai. Semua masalah ditampilkan sekaligus.

    WAJIB diuji sebelum merekam: 08-chaos-tests\Test0-TestFailover.ps1 (dari laptop).

.NOTES
    Video       : Scene 7.3 (IP failover), manual di Hyper-V Manager
    Jalankan di : HV-DRC-01, setelah replikasi awal selesai
    Sebelumnya  : 03-Enable-AppReplication.ps1 (State = Replicating)
    Sesudahnya  : 08-chaos-tests\Test0-TestFailover.ps1 (dari laptop)
    Pemulihan   : Hyper-V Manager > VM-APP-01 > Network Adapter > Failover TCP/IP: kosongkan
#>

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 24. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi;' -ForegroundColor Yellow
    Write-Host '        yang sudah ada dan sesuai akan dilewati.' -ForegroundColor Yellow
    break
}
$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }

$Vm = 'VM-APP-01'
$Want = [ordered]@{ IPv4Address = '10.20.20.100'; IPv4SubnetMask = '255.255.255.0'; IPv4DefaultGateway = '10.20.20.1'; IPv4PreferredDNSServer = '10.20.20.10' }
$where = "Hyper-V Manager > $Vm > Settings > Network Adapter"

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
if ($env:COMPUTERNAME -ne 'HV-DRC-01') { Add-Problem 'Mesin' $env:COMPUTERNAME 'HV-DRC-01' 'jalankan skrip ini di HV-DRC-01' }
$v = Get-VM -Name $Vm -ErrorAction SilentlyContinue
$connect = @(); $setIp = $false
if (-not $v) {
    Add-Problem "VM replika $Vm" '(tidak ada)' 'ada' 'jalankan 03-Enable-AppReplication.ps1 di HV-NODE-01 dan tunggu salinan awal selesai'
} else {
    if ("$($v.ReplicationMode)" -ne 'Replica') {
        Add-Problem "$Vm di HV-DRC-01" "mode replikasi $($v.ReplicationMode)" 'Replica' 'VM ini bukan replika (sudah failover?); lihat pemulihan di 08-chaos-tests'
    }
    if (-not (Get-VMSwitch -Name 'SET-vSwitch' -ErrorAction SilentlyContinue)) {
        Add-Problem 'SET-vSwitch di HV-DRC-01' '(tidak ada)' 'ada' 'jalankan 03-network\02-New-SETSwitch.ps1 -NewName HV-DRC-01'
    }
    foreach ($a in @(Get-VMNetworkAdapter -VMName $Vm)) {
        if (-not $a.SwitchName) { $connect += $a.Name }
        elseif ($a.SwitchName -ne 'SET-vSwitch') {
            Add-Problem "NIC $($a.Name) $Vm" "terhubung ke $($a.SwitchName)" 'SET-vSwitch' "$where > Virtual switch = SET-vSwitch"
        }
    }
    if ($connect) { Write-Step "NIC replika akan dihubungkan ke SET-vSwitch" }

    $fc = Get-VMNetworkAdapterFailoverConfiguration -VMName $Vm | Select-Object -First 1
    if (-not $fc.IPv4Address) { $setIp = $true; Write-Step "Failover TCP/IP akan diisi ($($Want.IPv4Address))" }
    else {
        $diff = @($Want.Keys | Where-Object { "$($fc.$_)" -ne $Want[$_] } | ForEach-Object { "$_=$($fc.$_)" })
        if ($diff) {
            Add-Problem 'Failover TCP/IP' ($diff -join ', ') (($Want.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', ') "$where > Failover TCP/IP"
        } else { Write-Step "Failover TCP/IP sudah $($Want.IPv4Address)" }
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
$script:Step = 'NIC replika'
foreach ($n in $connect) {
    Connect-VMNetworkAdapter -VMName $Vm -Name $n -SwitchName 'SET-vSwitch'
    Write-Host "  NIC $n dihubungkan ke SET-vSwitch." -ForegroundColor Green
}
$script:Step = 'Failover TCP/IP'
if ($setIp) {
    Set-VMNetworkAdapterFailoverConfiguration -VMName $Vm @Want
    Write-Host "  Failover TCP/IP diisi: $($Want.IPv4Address)/24, gateway $($Want.IPv4DefaultGateway), DNS $($Want.IPv4PreferredDNSServer)." -ForegroundColor Green
}

Get-VMNetworkAdapterFailoverConfiguration -VMName $Vm | Format-List IPv4Address, IPv4SubnetMask, IPv4DefaultGateway, IPv4PreferredDNSServer
Write-Host 'Selanjutnya (WAJIB sebelum merekam): dari laptop, 08-chaos-tests\Test0-TestFailover.ps1.' -ForegroundColor Yellow
