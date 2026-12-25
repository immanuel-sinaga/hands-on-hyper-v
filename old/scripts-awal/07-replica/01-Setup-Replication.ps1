#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Menyiapkan Hyper-V Replica lengkap dari satu tempat (node cluster): Replica Server di HV-DRC-01,
    Replica Broker CLU-SITEA-RB, arah balik ke cluster, firewall, replikasi VM-APP-01, dan IP failover.

.DESCRIPTION
    Urutan yang dikerjakan (semuanya dari HV-NODE-01 atau HV-NODE-02; HV-DRC-01 diatur dari jarak jauh):
      1. HV-DRC-01 sebagai Replica Server: disk replika 40 GB sebagai R: (label "Replica"), Kerberos (HTTP)
         port 80, terima dari server terautentikasi mana pun di domain (kompromi lab; di produksi batasi ke
         server tertentu), penyimpanan R:\Replica.
      2. Broker CLU-SITEA-RB (10.10.10.31). VM di cluster bisa berpindah node kapan saja; Broker memberi satu
         nama tetap bagi cluster sehingga replikasi tidak putus saat VM-APP-01 dimigrasi.
      3. Cluster juga Replica Server (arah balik): setelah failover ke HV-DRC-01, Reverse Replication bisa
         mengarah ke CLU-SITEA-RB untuk failback. Penyimpanan di CSV (C:\ClusterStorage\Volume1\Replica).
      4. Firewall "Hyper-V Replica HTTP Listener (TCP-In)" di HV-DRC-01 dan kedua node.
      5. Uji koneksi arah balik HV-DRC-01 -> CLU-SITEA-RB (hingga 10 menit; nama Broker baru perlu waktu
         sampai ke DNS Site B).
      6. Replikasi asinkron VM-APP-01 ke HV-DRC-01, interval 30 detik (pilihan: 30, 300, 900). RPO sampai
         30 detik: perubahan dalam 30 detik terakhir sebelum bencana bisa hilang.
      7. Setelah salinan awal selesai: NIC replika ke SET-vSwitch dan Failover TCP/IP 10.20.20.100/24,
         gateway 10.20.20.1, DNS 10.20.20.10. Saat failover, Hyper-V mengirim pengaturan ini ke dalam VM
         lewat KVP; Alpine menerapkannya dengan hv_set_ifconfig (05-cluster).
    Jika salinan awal belum selesai dalam 15 menit, skrip berhenti dengan pesan; jalankan lagi nanti.

    Di video (Scene 7.2 dan 7.3) semuanya manual:
      - HV-DRC-01: Hyper-V Settings > Replication Configuration (nilai di atas, R:\Replica), lalu
            Enable-NetFirewallRule -DisplayName 'Hyper-V Replica HTTP Listener (TCP-In)'
      - Failover Cluster Manager > Roles > Configure Role > Hyper-V Replica Broker (CLU-SITEA-RB, 10.10.10.31);
        klik kanan Broker > Replication Settings (nilai sama, C:\ClusterStorage\Volume1\Replica), lalu
            Invoke-Command -ComputerName HV-NODE-01, HV-NODE-02 {
                Enable-NetFirewallRule -DisplayName 'Hyper-V Replica HTTP Listener (TCP-In)' }
      - Roles > VM-APP-01 > Replication > Enable Replication (HV-DRC-01.vdc.lab, Kerberos port 80, 30 detik).
      - Hyper-V Manager HV-DRC-01 > VM-APP-01 > Settings > Network Adapter > Failover TCP/IP.
    Nama tampilan aturan firewall berbahasa Inggris; skrip ini mencari aturan lewat nama internalnya.
    Jalur manual butuh disk R: lebih dulu: Disk Management di HV-DRC-01 > disk 40 GB > Online, Initialize
    (GPT), New Simple Volume, huruf R, label "Replica", lalu buat folder R:\Replica.
    Menjalankan skrip ini setelah langkah manual aman: yang sudah ada dan sesuai dilewati.

    Pemeriksaan dulu, tanpa mengubah apa pun: node cluster CLU-SITEA dengan akun domain; CSV ada; HV-DRC-01
    dan kedua node terjangkau; disk replika HV-DRC-01; Broker yang sudah ada harus CLU-SITEA-RB di
    10.10.10.31; pengaturan Replica Server yang sudah aktif harus sesuai; VM-APP-01 peran cluster tanpa ISO;
    replikasi yang sudah ada harus ke HV-DRC-01; Failover TCP/IP yang sudah diisi harus sesuai.
    Semua masalah ditampilkan sekaligus.

    WAJIB sebelum merekam Scene 8: 07-replica\02-Test-FailoverIP.ps1 (dari laptop).

.EXAMPLE
    .\01-Setup-Replication.ps1                 # di HV-NODE-01 sebagai VDC\Administrator
.EXAMPLE
    .\01-Setup-Replication.ps1 -DriveLetter S  # jika R: di HV-DRC-01 sudah terpakai

.NOTES
    Video       : Scene 7.2 dan 7.3, manual (lihat di atas); skrip ini jalur alternatif untuk penonton
    Jalankan di : HV-NODE-01 (atau HV-NODE-02) sebagai VDC\Administrator
    Sebelumnya  : 05-cluster\02-New-AppVM.ps1 dan vm-app-01-setup.sh (VM-APP-01 berjalan; ISO dilepas);
                  HV-DRC-01 sudah join domain (03-hyperv-hosts\01-Setup-HyperVHost.ps1)
    Sesudahnya  : 07-replica\02-Test-FailoverIP.ps1 dari laptop (wajib sebelum merekam)
    Pemulihan   : Remove-VMReplication -ComputerName <node pemilik> -VMName VM-APP-01 (replika di HV-DRC-01
                  dihapus manual); Failover Cluster Manager > Roles > CLU-SITEA-RB > Remove;
                  Set-VMReplicationServer -ComputerName <host> -ReplicationEnabled $false
#>
param(
    [ValidatePattern('^[D-Zd-z]$')] [string]$DriveLetter = 'R',
    [ValidateSet(30, 300, 900)] [int]$FrequencySec = 30
)

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 18. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi;' -ForegroundColor Yellow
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
# Selisih pengaturan Replica Server dengan rencana (kosong = sesuai).
function Get-ReplicaServerDiff($s, [string]$Store) {
    $diff = @()
    if ("$($s.AllowedAuthenticationType)" -notin 'Kerberos', 'CertificateAndKerberos') { $diff += "autentikasi $($s.AllowedAuthenticationType)" }
    if ($s.KerberosAuthenticationPort -ne 80)                   { $diff += "port $($s.KerberosAuthenticationPort)" }
    if (-not $s.ReplicationAllowedFromAnyServer)                { $diff += 'hanya server tertentu' }
    if ("$($s.DefaultStorageLocation)".TrimEnd('\') -ne $Store) { $diff += "penyimpanan $($s.DefaultStorageLocation)" }
    $diff
}
# Aturan firewall dicari lewat nama internalnya (tidak bergantung bahasa) atau nama tampilan bahasa Inggris.
$FirewallFilter = "`$_.Name -like 'VIRT-HVRHTTPL-In-TCP*' -or `$_.DisplayName -eq 'Hyper-V Replica HTTP Listener (TCP-In)'"

$Nodes    = 'HV-NODE-01', 'HV-NODE-02'
$Drc      = 'HV-DRC-01'
$Broker   = 'CLU-SITEA-RB'
$BrokerIp = '10.10.10.31'
$CsvStore = 'C:\ClusterStorage\Volume1\Replica'
$Vm       = 'VM-APP-01'
$Want     = [ordered]@{ IPv4Address = '10.20.20.100'; IPv4SubnetMask = '255.255.255.0'; IPv4DefaultGateway = '10.20.20.1'; IPv4PreferredDNSServer = '10.20.20.10' }

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
if ($env:COMPUTERNAME -notin $Nodes) { Add-Problem 'Mesin' $env:COMPUTERNAME 'HV-NODE-01 atau HV-NODE-02' 'jalankan skrip ini di node cluster' }
if ($env:USERDOMAIN -ne 'VDC') { Add-Problem 'Akun' "$env:USERDOMAIN\$env:USERNAME" 'akun domain, mis. VDC\Administrator' 'login sebagai VDC\Administrator, lalu ulangi' }
if (-not $Problems.Count) {
    $c = Get-Cluster -ErrorAction SilentlyContinue
    if (-not $c -or $c.Name -ne 'CLU-SITEA') { Add-Problem 'Cluster' $(if ($c) { $c.Name } else { '(tidak ada)' }) 'CLU-SITEA' 'jalankan 05-cluster\01-New-Cluster.ps1 dulu' }
    if (-not (Test-Path 'C:\ClusterStorage\Volume1')) { Add-Problem 'CSV' '(tidak ada)' 'C:\ClusterStorage\Volume1' 'Failover Cluster Manager > Storage > Disks > disk 40 GB > Add to Cluster Shared Volumes' }
}
$basicOk = -not $Problems.Count   # bagian lain tetap diperiksa walau satu bagian bermasalah

# --- HV-DRC-01: terjangkau, disk replika, Replica Server
$drcCim = $null; $drcStore = $null; $initDisk = $null; $drcPlan = 'set'
if ($basicOk) {
    try { $drcCim = New-CimSession -ComputerName $Drc -ErrorAction Stop }
    catch { Add-Problem "Koneksi ke $Drc" 'gagal' 'terjangkau (WinRM, anggota vdc.lab)' "cek $Drc menyala, sudah join domain (03-hyperv-hosts\01-Setup-HyperVHost.ps1), dan RTR-01 menyala" }
}
if ($drcCim) {
    $letter = $null
    $vol = Get-Volume -CimSession $drcCim -FileSystemLabel 'Replica' -ErrorAction SilentlyContinue | Where-Object DriveLetter | Select-Object -First 1
    if ($vol) { $letter = "$($vol.DriveLetter)"; Write-Step "${Drc}: volume Replica sudah ada di ${letter}:" }
    else {
        $raw = @(Get-Disk -CimSession $drcCim | Where-Object { $_.PartitionStyle -eq 'RAW' -and $_.Size -eq 40GB })
        if ($raw) {
            $initDisk = $raw[0]; $letter = $DriveLetter.ToUpper()
            $used = Get-Volume -CimSession $drcCim -DriveLetter $letter -ErrorAction SilentlyContinue
            if ($used) { Add-Problem "Huruf drive $letter di $Drc" "dipakai ($($used.FileSystemLabel) $($used.DriveType))" 'bebas' 'jalankan lagi dengan huruf lain, mis. -DriveLetter S' }
            else { Write-Step "${Drc}: disk $($initDisk.Number) (40 GB, kosong) akan disiapkan sebagai ${letter}: berlabel Replica" }
        } else {
            $disks = (Get-Disk -CimSession $drcCim | ForEach-Object { "disk $($_.Number) $([math]::Round($_.Size / 1GB)) GB $($_.PartitionStyle)" }) -join '; '
            Add-Problem "Disk replika 40 GB di $Drc" $disks 'disk kosong 40 GB, atau volume berlabel Replica' `
                ("disk sudah diformat manual? Disk Management di $Drc > volume itu > Properties > beri label Replica. " +
                 'Disk tidak ada? Di laptop: New-VHD -Path C:\HyperV-Lab\HV-DRC-01\HV-DRC-01-Replica.vhdx -SizeBytes 40GB -Dynamic; Add-VMHardDiskDrive -VMName HV-DRC-01 -Path <file itu>')
        }
    }
    if ($letter) { $drcStore = "${letter}:\Replica" }
    $s = Get-VMReplicationServer -ComputerName $Drc
    if ($s.ReplicationEnabled -and $drcStore) {
        $diff = Get-ReplicaServerDiff $s $drcStore
        if ($diff) {
            Add-Problem "Replica Server $Drc" ($diff -join ', ') "Kerberos (HTTP) port 80, semua server terautentikasi, $drcStore" "Hyper-V Manager ($Drc) > Hyper-V Settings > Replication Configuration"
        } else { $drcPlan = 'ok'; Write-Step "${Drc}: Replica Server sudah aktif dan sesuai" }
    } elseif (-not $s.ReplicationEnabled) { Write-Step "${Drc}: Replica Server akan diaktifkan" }
}

# --- Broker dan Replica Server di kedua node
$createBroker = $false; $nodePlan = @{}
if ($basicOk) {
    $brokerRes = Get-ClusterResource | Where-Object ResourceType -eq 'Virtual Machine Replication Broker' | Select-Object -First 1
    if ($brokerRes) {
        $group = "$($brokerRes.OwnerGroup)"
        $ipRes = Get-ClusterResource | Where-Object { $_.ResourceType -eq 'IP Address' -and "$($_.OwnerGroup)" -eq $group } | Select-Object -First 1
        $ip = if ($ipRes) { ($ipRes | Get-ClusterParameter -Name Address).Value }
        if ($group -ne $Broker) { Add-Problem 'Nama Broker' $group $Broker "Failover Cluster Manager > Roles > hapus peran '$group', lalu buat ulang sebagai $Broker (atau jalankan skrip ini setelah dihapus)" }
        if ($ip -ne $BrokerIp) { Add-Problem 'IP Broker' "$ip" $BrokerIp "Failover Cluster Manager > Roles > $group > Resources > IP Address > Properties > Static IP = $BrokerIp" }
        if ($group -eq $Broker -and $ip -eq $BrokerIp) { Write-Step "Broker $Broker ($BrokerIp) sudah ada" }
    } else { $createBroker = $true; Write-Step "Broker $Broker ($BrokerIp) akan dibuat" }

    foreach ($n in $Nodes) {
        try { $s = Get-VMReplicationServer -ComputerName $n }
        catch { Add-Problem "Koneksi ke $n" 'gagal' 'terjangkau' "cek $n menyala dan anggota cluster"; continue }
        if (-not $s.ReplicationEnabled) { $nodePlan[$n] = 'set'; Write-Step "${n}: Replica Server akan diaktifkan (arah balik)"; continue }
        $diff = Get-ReplicaServerDiff $s $CsvStore
        if ($diff) {
            Add-Problem "Replica Server di $n" ($diff -join ', ') "Kerberos port 80, semua server terautentikasi, $CsvStore" "Failover Cluster Manager > Roles > $Broker > Replication Settings (atau Set-VMReplicationServer di $n)"
        } else { $nodePlan[$n] = 'ok'; Write-Step "${n}: Replica Server sudah sesuai" }
    }
}

# --- VM-APP-01: peran cluster, tanpa ISO, replikasi yang sudah ada
$owner = $null; $replication = $null
if ($basicOk) {
    $group = Get-ClusterGroup -Name $Vm -ErrorAction SilentlyContinue
    if (-not $group) { Add-Problem "Peran cluster $Vm" '(tidak ada)' 'ada' 'jalankan 05-cluster\02-New-AppVM.ps1 dulu' }
    else {
        $owner = $group.OwnerNode.Name
        $dvd = Get-VMDvdDrive -ComputerName $owner -VMName $Vm -ErrorAction SilentlyContinue | Where-Object Path | Select-Object -First 1
        if ($dvd) { Add-Problem "ISO di $Vm" $dvd.Path '(tidak ada ISO)' "Set-VMDvdDrive -ComputerName $owner -VMName $Vm -Path `$null (ISO tidak ikut direplikasi dan menghalangi migrasi)" }
        $replication = Get-VMReplication -ComputerName $owner -VMName $Vm -ErrorAction SilentlyContinue
        if ($replication) {
            if ("$($replication.ReplicaServer)" -notlike 'HV-DRC-01*') {
                Add-Problem "Replikasi $Vm" "ke $($replication.ReplicaServer)" "ke $Drc.vdc.lab" "Remove-VMReplication -ComputerName $owner -VMName $Vm, lalu jalankan skrip ini lagi"
            } else { Write-Step "replikasi $Vm ke $Drc sudah ada (State $($replication.State), Health $($replication.Health))" }
        } else { Write-Step "replikasi $Vm ke $Drc akan diaktifkan (interval $FrequencySec detik)" }
    }
    # Failover TCP/IP yang sudah diisi (hanya bisa dicek jika replika sudah ada)
    $rv = if ($drcCim) { Get-VM -ComputerName $Drc -Name $Vm -ErrorAction SilentlyContinue }
    if ($rv) {
        $fc = Get-VMNetworkAdapterFailoverConfiguration -ComputerName $Drc -VMName $Vm | Select-Object -First 1
        if ($fc.IPv4Address) {
            $diff = @($Want.Keys | Where-Object { "$($fc.$_)" -ne $Want[$_] } | ForEach-Object { "$_=$($fc.$_)" })
            if ($diff) {
                Add-Problem "Failover TCP/IP $Vm di $Drc" ($diff -join ', ') (($Want.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', ') "Hyper-V Manager ($Drc) > $Vm > Settings > Network Adapter > Failover TCP/IP"
            }
        }
        foreach ($a in @(Get-VMNetworkAdapter -ComputerName $Drc -VMName $Vm)) {
            if ($a.SwitchName -and $a.SwitchName -ne 'SET-vSwitch') {
                Add-Problem "NIC $($a.Name) $Vm di $Drc" "terhubung ke $($a.SwitchName)" 'SET-vSwitch' "Hyper-V Manager ($Drc) > $Vm > Settings > Network Adapter > Virtual switch = SET-vSwitch"
            }
        }
    }
}

if ($Problems.Count) {
    Write-Host ''
    $Problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki $($Problems.Count) masalah di atas, lalu jalankan skrip ini lagi." -ForegroundColor Yellow
    exit 1
}
Write-Host '  Semua pemeriksaan lulus.' -ForegroundColor Green

# ================================================================= 1. HV-DRC-01 SEBAGAI REPLICA SERVER
$script:Step = "disk replika $Drc"
if ($initDisk) {
    Initialize-Disk -CimSession $drcCim -Number $initDisk.Number -PartitionStyle GPT
    New-Partition -CimSession $drcCim -DiskNumber $initDisk.Number -DriveLetter $DriveLetter.ToUpper() -UseMaximumSize |
        Format-Volume -FileSystem NTFS -NewFileSystemLabel 'Replica' -Confirm:$false | Out-Null
    Write-Host "  ${Drc}: disk replika disiapkan sebagai $($DriveLetter.ToUpper()): (Replica)." -ForegroundColor Green
}
Invoke-Command -ComputerName $Drc -ArgumentList $drcStore -ScriptBlock { param($p) New-Item -ItemType Directory -Path $p -Force | Out-Null }
$script:Step = "Replica Server $Drc"
if ($drcPlan -eq 'set') {
    Set-VMReplicationServer -ComputerName $Drc -ReplicationEnabled $true -AllowedAuthenticationType Kerberos `
        -KerberosAuthenticationPort 80 -ReplicationAllowedFromAnyServer $true -DefaultStorageLocation $drcStore
    Write-Host "  ${Drc}: Replica Server diaktifkan (Kerberos port 80, $drcStore)." -ForegroundColor Green
}

# ================================================================= 2-3. BROKER DAN ARAH BALIK
$script:Step = 'Replica Broker'
if ($createBroker) {
    Add-ClusterServerRole -Name $Broker -StaticAddress $BrokerIp | Out-Null
    Add-ClusterResource -Name 'Virtual Machine Replication Broker' -Type 'Virtual Machine Replication Broker' -Group $Broker | Out-Null
    Add-ClusterResourceDependency -Resource 'Virtual Machine Replication Broker' -Provider $Broker | Out-Null
    Write-Host "  Broker $Broker ($BrokerIp) dibuat." -ForegroundColor Green
}
if ((Get-ClusterGroup -Name $Broker).State -ne 'Online') { Start-ClusterGroup -Name $Broker | Out-Null; Write-Host "  $Broker dinyalakan." -ForegroundColor Green }
$script:Step = 'Replica Server arah balik'
New-Item -ItemType Directory -Path $CsvStore -Force | Out-Null
foreach ($n in $Nodes) {
    if ($nodePlan[$n] -eq 'set') {
        Set-VMReplicationServer -ComputerName $n -ReplicationEnabled $true -AllowedAuthenticationType Kerberos `
            -KerberosAuthenticationPort 80 -ReplicationAllowedFromAnyServer $true -DefaultStorageLocation $CsvStore
        Write-Host "  ${n}: Replica Server diaktifkan (Kerberos port 80, $CsvStore)." -ForegroundColor Green
    }
}

# ================================================================= 4. FIREWALL DI KETIGA HOST
$script:Step = 'firewall'
foreach ($h in @($Drc) + $Nodes) {
    $fw = Invoke-Command -ComputerName $h -ArgumentList $FirewallFilter -ScriptBlock {
        param($filterText)
        $filter = [scriptblock]::Create($filterText)
        $rule = Get-NetFirewallRule | Where-Object $filter | Select-Object -First 1
        if (-not $rule) { 'tidak ada' }
        elseif ("$($rule.Enabled)" -eq 'True') { 'sudah aktif' }
        else { $rule | Enable-NetFirewallRule; 'diaktifkan' }
    }
    if ($fw -eq 'tidak ada') { Write-Warning "${h}: aturan firewall Hyper-V Replica HTTP Listener tidak ditemukan; aktifkan manual di Windows Defender Firewall > Inbound Rules." }
    else { Write-Step "${h}: firewall Hyper-V Replica HTTP Listener $fw" }
}

# ================================================================= 5. UJI ARAH BALIK
# Uji dijalankan di HV-DRC-01 (koneksinya HV-DRC-01 -> CLU-SITEA-RB).
$script:Step = 'uji arah balik'
Write-Host '  Menguji koneksi arah balik HV-DRC-01 -> CLU-SITEA-RB (maks. 10 menit)...' -ForegroundColor Gray
$result = Invoke-Command -ComputerName $Drc -ScriptBlock {
    $deadline = (Get-Date).AddMinutes(10); $last = ''
    do {
        Clear-DnsClientCache
        try {
            Test-VMReplicationConnection -ReplicaServerName 'CLU-SITEA-RB.vdc.lab' -ReplicaServerPort 80 -AuthenticationType Kerberos -ErrorAction Stop | Out-Null
            return 'ok'
        } catch { $last = $_.Exception.Message; Start-Sleep -Seconds 30 }
    } until ((Get-Date) -gt $deadline)
    $last
}
if ($result -eq 'ok') { Write-Host '  Arah balik ke CLU-SITEA-RB berhasil.' -ForegroundColor Green }
else {
    Write-Warning ("Arah balik belum bisa diuji dari sini: $result. Uji langsung di HV-DRC-01: " +
        "Test-VMReplicationConnection -ReplicaServerName CLU-SITEA-RB.vdc.lab -ReplicaServerPort 80 -AuthenticationType Kerberos. " +
        'Replikasi normal tetap bisa jalan; arah balik hanya dipakai untuk failback.')
}

# ================================================================= 6. REPLIKASI VM-APP-01
$script:Step = 'aktifkan replikasi'
if (-not $replication) {
    if (-not (Test-Port "$Drc.vdc.lab" 80)) { throw "Port 80 $Drc tidak terjangkau dari $env:COMPUTERNAME; cek firewall di $Drc dan RTR-01 menyala" }
    Enable-VMReplication -ComputerName $owner -VMName $Vm -ReplicaServerName "$Drc.vdc.lab" -ReplicaServerPort 80 `
        -AuthenticationType Kerberos -ReplicationFrequencySec $FrequencySec
    Start-VMInitialReplication -ComputerName $owner -VMName $Vm
    Write-Host "  Replikasi $Vm -> $Drc diaktifkan; salinan awal dikirim." -ForegroundColor Green
}

# ================================================================= 7. IP FAILOVER DI REPLIKA
$script:Step = 'menunggu salinan awal'
$deadline = (Get-Date).AddMinutes(15)
while ("$((Get-VMReplication -ComputerName $owner -VMName $Vm).State)" -ne 'Replicating' -and (Get-Date) -lt $deadline) {
    Write-Host '  Menunggu salinan awal selesai...' -ForegroundColor Gray; Start-Sleep -Seconds 30
}
if ("$((Get-VMReplication -ComputerName $owner -VMName $Vm).State)" -ne 'Replicating') {
    Write-Host "  Salinan awal belum selesai setelah 15 menit. Jalankan skrip ini lagi nanti untuk IP failover; yang sudah selesai dilewati." -ForegroundColor Yellow
    exit 0
}
$script:Step = 'IP failover'
foreach ($a in @(Get-VMNetworkAdapter -ComputerName $Drc -VMName $Vm | Where-Object { -not $_.SwitchName })) {
    Connect-VMNetworkAdapter -ComputerName $Drc -VMName $Vm -Name $a.Name -SwitchName 'SET-vSwitch'
    Write-Host "  ${Drc}: NIC replika $($a.Name) dihubungkan ke SET-vSwitch." -ForegroundColor Green
}
$fc = Get-VMNetworkAdapterFailoverConfiguration -ComputerName $Drc -VMName $Vm | Select-Object -First 1
if (-not $fc.IPv4Address) {
    Set-VMNetworkAdapterFailoverConfiguration -ComputerName $Drc -VMName $Vm @Want
    Write-Host "  Failover TCP/IP diisi: $($Want.IPv4Address)/24, gateway $($Want.IPv4DefaultGateway), DNS $($Want.IPv4PreferredDNSServer)." -ForegroundColor Green
} else { Write-Step "Failover TCP/IP sudah $($Want.IPv4Address)" }

Get-VMReplication -ComputerName $owner -VMName $Vm | Format-Table Name, State, Health, Mode, FrequencySec, PrimaryServer, ReplicaServer
Write-Host 'Selanjutnya (WAJIB sebelum merekam): dari laptop, 07-replica\02-Test-FailoverIP.ps1.' -ForegroundColor Yellow
