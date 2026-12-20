#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membuat peran Hyper-V Replica Broker CLU-SITEA-RB (10.10.10.31) di cluster CLU-SITEA dan menjadikan
    cluster Replica Server untuk arah balik (failback dari HV-DRC-01).

.DESCRIPTION
    Kenapa Broker: VM di cluster bisa berpindah node kapan saja. Broker memberi satu nama tetap bagi cluster
    dalam hubungan replikasi, sehingga replikasi tidak putus saat VM-APP-01 dimigrasi.

    Kenapa cluster juga Replica Server: agar replikasi bisa dua arah. Arah normal CLU-SITEA -> HV-DRC-01;
    setelah failover ke HV-DRC-01, Reverse Replication bisa mengarah ke CLU-SITEA-RB.vdc.lab untuk failback.
    Microsoft: untuk failback, primary dan replica sama-sama harus dikonfigurasi untuk replikasi.
    Pengaturan: Kerberos/HTTP port 80, terima dari server terautentikasi mana pun (kompromi lab),
    penyimpanan di CSV (C:\ClusterStorage\Volume1\Replica) agar terlihat semua node, aturan firewall
    "Hyper-V Replica HTTP Listener (TCP-In)" di kedua node.

    Di video (Scene 7.2) semuanya manual:
      - Failover Cluster Manager > Roles > Configure Role > Hyper-V Replica Broker, nama CLU-SITEA-RB,
        IP 10.10.10.31.
      - Klik kanan CLU-SITEA-RB > Replication Settings: Enable this cluster as a Replica server; Kerberos
        (HTTP), port 80; Allow replication from any authenticated server; C:\ClusterStorage\Volume1\Replica.
      - Firewall di kedua node, satu perintah dari HV-NODE-01:
          Invoke-Command -ComputerName HV-NODE-01, HV-NODE-02 {
              Enable-NetFirewallRule -DisplayName 'Hyper-V Replica HTTP Listener (TCP-In)' }
        (nama tampilan berbahasa Inggris; skrip ini mencari aturan lewat nama internalnya.)
    Menjalankan skrip ini setelah langkah manual aman: yang sudah ada dan sesuai dilewati.

    Pemeriksaan dulu, tanpa mengubah apa pun: node cluster CLU-SITEA, akun domain, CSV ada, kedua node
    terjangkau; Broker yang sudah ada harus bernama CLU-SITEA-RB dengan IP 10.10.10.31; pengaturan Replica
    Server yang sudah aktif di node harus sesuai. Semua masalah ditampilkan sekaligus.

.NOTES
    Video       : Scene 7.2 (Hyper-V Replica): manual (Broker, Replication Settings, perintah firewall)
    Jalankan di : HV-NODE-01 (atau HV-NODE-02) sebagai VDC\Administrator
    Sebelumnya  : 05-cluster\02-New-AppVM.ps1 dan vm-app-01-setup.sh (VM-APP-01 berjalan)
    Sesudahnya  : 02-DRC-ReplicaServer.ps1 di HV-DRC-01
    Pemulihan   : Failover Cluster Manager > Roles > CLU-SITEA-RB > Remove;
                  Set-VMReplicationServer -ReplicationEnabled $false di tiap node
#>

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 21. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi;' -ForegroundColor Yellow
    Write-Host '        yang sudah ada dan sesuai akan dilewati.' -ForegroundColor Yellow
    break
}
$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }
# Aturan firewall dicari lewat nama internalnya (tidak bergantung bahasa) atau nama tampilan bahasa Inggris.
$FirewallFilter = { $_.Name -like 'VIRT-HVRHTTPL-In-TCP*' -or $_.DisplayName -eq 'Hyper-V Replica HTTP Listener (TCP-In)' }

$Nodes    = 'HV-NODE-01', 'HV-NODE-02'
$Broker   = 'CLU-SITEA-RB'
$BrokerIp = '10.10.10.31'
$Store    = 'C:\ClusterStorage\Volume1\Replica'
$Settings = @{
    ReplicationEnabled              = $true
    AllowedAuthenticationType       = 'Kerberos'
    KerberosAuthenticationPort      = 80
    ReplicationAllowedFromAnyServer = $true
    DefaultStorageLocation          = $Store
}

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
if ($env:COMPUTERNAME -notin $Nodes) { Add-Problem 'Mesin' $env:COMPUTERNAME 'HV-NODE-01 atau HV-NODE-02' 'jalankan skrip ini di node cluster' }
if ($env:USERDOMAIN -ne 'VDC') { Add-Problem 'Akun' "$env:USERDOMAIN\$env:USERNAME" 'akun domain, mis. VDC\Administrator' 'login sebagai VDC\Administrator, lalu ulangi' }
$c = Get-Cluster -ErrorAction SilentlyContinue
if (-not $c -or $c.Name -ne 'CLU-SITEA') { Add-Problem 'Cluster' $(if ($c) { $c.Name } else { '(tidak ada)' }) 'CLU-SITEA' 'jalankan 05-cluster\01-New-Cluster.ps1 dulu' }
if (-not (Test-Path 'C:\ClusterStorage\Volume1')) { Add-Problem 'CSV' '(tidak ada)' 'C:\ClusterStorage\Volume1' 'Failover Cluster Manager > Storage > Disks > disk 40 GB > Add to Cluster Shared Volumes' }

$createBroker = $false
$nodePlan = @{}
if (-not $Problems.Count) {
    # --- Broker: dicari dari tipe resource-nya, apa pun nama grupnya
    $brokerRes = Get-ClusterResource | Where-Object ResourceType -eq 'Virtual Machine Replication Broker' | Select-Object -First 1
    if ($brokerRes) {
        $group = "$($brokerRes.OwnerGroup)"
        $ipRes = Get-ClusterResource | Where-Object { $_.ResourceType -eq 'IP Address' -and "$($_.OwnerGroup)" -eq $group } | Select-Object -First 1
        $ip = if ($ipRes) { ($ipRes | Get-ClusterParameter -Name Address).Value }
        if ($group -ne $Broker) {
            Add-Problem 'Nama Broker' $group $Broker "Failover Cluster Manager > Roles > hapus peran '$group', lalu buat ulang sebagai $Broker (atau jalankan skrip ini setelah dihapus)"
        }
        if ($ip -ne $BrokerIp) {
            Add-Problem 'IP Broker' "$ip" $BrokerIp "Failover Cluster Manager > Roles > $group > Resources > IP Address > Properties > Static IP = $BrokerIp"
        }
        if (-not $Problems.Count) { Write-Step "Broker $Broker ($BrokerIp) sudah ada" }
    } else {
        $createBroker = $true
        Write-Step "Broker $Broker ($BrokerIp) akan dibuat"
    }

    # --- Replica Server di tiap node (arah balik)
    foreach ($n in $Nodes) {
        try { $s = Get-VMReplicationServer -ComputerName $n }
        catch { Add-Problem "Koneksi ke $n" 'gagal' 'terjangkau' "cek $n menyala dan anggota cluster"; continue }
        if (-not $s.ReplicationEnabled) { $nodePlan[$n] = 'set'; Write-Step "${n}: Replica Server akan diaktifkan (arah balik)"; continue }
        $diff = @()
        if ("$($s.AllowedAuthenticationType)" -ne 'Kerberos')        { $diff += "autentikasi $($s.AllowedAuthenticationType)" }
        if ($s.KerberosAuthenticationPort -ne 80)                   { $diff += "port $($s.KerberosAuthenticationPort)" }
        if (-not $s.ReplicationAllowedFromAnyServer)                { $diff += 'hanya server tertentu' }
        if ("$($s.DefaultStorageLocation)".TrimEnd('\') -ne $Store) { $diff += "penyimpanan $($s.DefaultStorageLocation)" }
        if ($diff) {
            Add-Problem "Replica Server di $n" ($diff -join ', ') "Kerberos port 80, semua server terautentikasi, $Store" `
                "Failover Cluster Manager > Roles > $Broker > Replication Settings (atau Set-VMReplicationServer di $n)"
        } else { $nodePlan[$n] = 'ok'; Write-Step "${n}: Replica Server sudah sesuai" }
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
$script:Step = 'Replica Broker'
if ($createBroker) {
    Add-ClusterServerRole -Name $Broker -StaticAddress $BrokerIp | Out-Null
    Add-ClusterResource -Name 'Virtual Machine Replication Broker' -Type 'Virtual Machine Replication Broker' -Group $Broker | Out-Null
    Add-ClusterResourceDependency -Resource 'Virtual Machine Replication Broker' -Provider $Broker | Out-Null
    Write-Host "  Broker $Broker ($BrokerIp) dibuat." -ForegroundColor Green
}
if ((Get-ClusterGroup -Name $Broker).State -ne 'Online') { Start-ClusterGroup -Name $Broker | Out-Null; Write-Host "  $Broker dinyalakan." -ForegroundColor Green }

# --- Arah balik: perintah yang sama dengan yang ditunjukkan di video
$script:Step = 'Replica Server arah balik'
New-Item -ItemType Directory -Path $Store -Force | Out-Null
foreach ($n in $Nodes) {
    if ($nodePlan[$n] -eq 'set') {
        Set-VMReplicationServer -ComputerName $n @Settings
        Write-Host "  ${n}: Replica Server diaktifkan (Kerberos port 80, $Store)." -ForegroundColor Green
    }
    $fw = Invoke-Command -ComputerName $n -ArgumentList $FirewallFilter.ToString() -ScriptBlock {
        param($filterText)
        $filter = [scriptblock]::Create($filterText)
        $rule = Get-NetFirewallRule | Where-Object $filter | Select-Object -First 1
        if (-not $rule) { 'tidak ada' }
        elseif ("$($rule.Enabled)" -eq 'True') { 'sudah aktif' }
        else { $rule | Enable-NetFirewallRule; 'diaktifkan' }
    }
    if ($fw -eq 'tidak ada') { Write-Warning "${n}: aturan firewall Hyper-V Replica HTTP Listener tidak ditemukan; aktifkan manual di Windows Defender Firewall > Inbound Rules." }
    else { Write-Step "${n}: firewall Hyper-V Replica HTTP Listener $fw" }
}

Get-ClusterGroup -Name $Broker | Format-Table Name, State, OwnerNode
Write-Host 'Selanjutnya: 02-DRC-ReplicaServer.ps1 di HV-DRC-01.' -ForegroundColor Yellow
