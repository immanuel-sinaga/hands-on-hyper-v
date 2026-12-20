#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Menjadikan HV-DRC-01 Replica Server (Kerberos/HTTP port 80) dengan penyimpanan di disk 40 GB.

.DESCRIPTION
    HV-DRC-01 di Site B menerima salinan VM-APP-01 dari CLU-SITEA (lewat Broker CLU-SITEA-RB).
    Lab: replikasi diizinkan dari server terautentikasi mana pun di domain (di produksi: batasi ke server
    tertentu). Penyimpanan di disk replika 40 GB (R:\Replica), terpisah dari disk sistem.

    Di video (Scene 7.2) pengaturan ini dibuat manual: Hyper-V Manager (HV-DRC-01) > Hyper-V Settings >
    Replication Configuration: Enable as a Replica server; Use Kerberos (HTTP), port 80; Allow replication
    from any authenticated server, storage R:\Replica; lalu firewall dengan satu perintah:
        Enable-NetFirewallRule -DisplayName 'Hyper-V Replica HTTP Listener (TCP-In)'
    Menjalankan skrip ini setelah langkah manual aman.
    Jalur manual butuh disk R: lebih dulu: Disk Management > disk 40 GB > Online, Initialize (GPT),
    New Simple Volume, huruf R, label "Replica", lalu buat folder R:\Replica.

    Di akhir: uji koneksi arah balik ke CLU-SITEA-RB (dipakai saat Reverse Replication / failback), diulang
    hingga 10 menit karena nama broker baru bisa belum ada di DNS Site B (DC-02) sesaat setelah dibuat.

    Pemeriksaan dulu, tanpa mengubah apa pun: dijalankan di HV-DRC-01, anggota vdc.lab; disk replika berupa
    volume berlabel "Replica" (dipakai apa adanya) atau disk kosong 40 GB yang akan disiapkan sebagai R:
    (ganti dengan -DriveLetter jika R: terpakai); pengaturan Replica Server yang sudah aktif harus sesuai.
    Semua masalah ditampilkan sekaligus.

.NOTES
    Video       : Scene 7.2 (Hyper-V Replica), manual di Hyper-V Settings + perintah firewall
    Jalankan di : HV-DRC-01 sebagai VDC\Administrator
    Sebelumnya  : 01-Cluster-ReplicaBroker.ps1 di HV-NODE-01
    Sesudahnya  : 03-Enable-AppReplication.ps1 di HV-NODE-01
    Pemulihan   : Set-VMReplicationServer -ReplicationEnabled $false
#>
param(
    [ValidatePattern('^[D-Zd-z]$')] [string]$DriveLetter = 'R'
)

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 22. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi;' -ForegroundColor Yellow
    Write-Host '        yang sudah ada dan sesuai akan dilewati.' -ForegroundColor Yellow
    break
}
$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }
$FirewallFilter = { $_.Name -like 'VIRT-HVRHTTPL-In-TCP*' -or $_.DisplayName -eq 'Hyper-V Replica HTTP Listener (TCP-In)' }

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
if ($env:COMPUTERNAME -ne 'HV-DRC-01') { Add-Problem 'Mesin' $env:COMPUTERNAME 'HV-DRC-01' 'jalankan skrip ini di HV-DRC-01' }
$cs = Get-CimInstance Win32_ComputerSystem
if (-not $cs.PartOfDomain -or $cs.Domain -ne 'vdc.lab') {
    Add-Problem 'Keanggotaan domain' $(if ($cs.PartOfDomain) { $cs.Domain } else { 'WORKGROUP' }) 'vdc.lab' 'jalankan 04-Join-Domain.ps1 dulu'
}

# --- disk replika
$letter = $null; $initDisk = $null
$vol = Get-Volume -FileSystemLabel 'Replica' -ErrorAction SilentlyContinue | Where-Object DriveLetter | Select-Object -First 1
if ($vol) { $letter = "$($vol.DriveLetter)"; Write-Step "volume Replica sudah ada di ${letter}:" }
else {
    $raw = @(Get-Disk | Where-Object { $_.PartitionStyle -eq 'RAW' -and $_.Size -eq 40GB })
    if ($raw) {
        $initDisk = $raw[0]; $letter = $DriveLetter.ToUpper()
        $used = Get-Volume -DriveLetter $letter -ErrorAction SilentlyContinue
        if ($used) { Add-Problem "Huruf drive $letter" "dipakai ($($used.FileSystemLabel) $($used.DriveType))" 'bebas' 'jalankan lagi dengan huruf lain, mis. -DriveLetter S' }
        else { Write-Step "disk $($initDisk.Number) (40 GB, kosong) akan disiapkan sebagai ${letter}: berlabel Replica" }
    } else {
        $disks = (Get-Disk | ForEach-Object { "disk $($_.Number) $([math]::Round($_.Size / 1GB)) GB $($_.PartitionStyle)" }) -join '; '
        Add-Problem 'Disk replika 40 GB' $disks 'disk kosong 40 GB, atau volume berlabel Replica' `
            ('disk sudah diformat manual? Disk Management > volume itu > Properties > beri label Replica. ' +
             'Disk tidak ada? Di laptop: New-VHD -Path C:\HyperV-Lab\HV-DRC-01\HV-DRC-01-Replica.vhdx -SizeBytes 40GB -Dynamic; Add-VMHardDiskDrive -VMName HV-DRC-01 -Path <file itu>')
    }
}
$Store = if ($letter) { "${letter}:\Replica" }

# --- pengaturan Replica Server yang sudah ada
$serverPlan = 'set'
if (-not $Problems.Count) {
    $s = Get-VMReplicationServer
    if ($s.ReplicationEnabled) {
        $diff = @()
        if ("$($s.AllowedAuthenticationType)" -notin 'Kerberos', 'CertificateAndKerberos') { $diff += "autentikasi $($s.AllowedAuthenticationType)" }
        if ($s.KerberosAuthenticationPort -ne 80)                    { $diff += "port $($s.KerberosAuthenticationPort)" }
        if (-not $s.ReplicationAllowedFromAnyServer)                 { $diff += 'hanya server tertentu' }
        if ("$($s.DefaultStorageLocation)".TrimEnd('\') -ne $Store)  { $diff += "penyimpanan $($s.DefaultStorageLocation)" }
        if ($diff) {
            Add-Problem 'Replica Server HV-DRC-01' ($diff -join ', ') "Kerberos (HTTP) port 80, semua server terautentikasi, $Store" `
                'Hyper-V Manager > Hyper-V Settings > Replication Configuration'
        } else { $serverPlan = 'ok'; Write-Step 'Replica Server sudah aktif dan sesuai' }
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
$script:Step = 'disk replika'
if ($initDisk) {
    Initialize-Disk -Number $initDisk.Number -PartitionStyle GPT
    New-Partition -DiskNumber $initDisk.Number -DriveLetter $letter -UseMaximumSize |
        Format-Volume -FileSystem NTFS -NewFileSystemLabel 'Replica' -Confirm:$false | Out-Null
    Write-Host "  Disk replika disiapkan sebagai ${letter}: (Replica)." -ForegroundColor Green
}
New-Item -ItemType Directory -Path $Store -Force | Out-Null

$script:Step = 'Replica Server'
if ($serverPlan -eq 'set') {
    Set-VMReplicationServer `
        -ReplicationEnabled $true `
        -AllowedAuthenticationType Kerberos `
        -KerberosAuthenticationPort 80 `
        -ReplicationAllowedFromAnyServer $true `
        -DefaultStorageLocation $Store
    Write-Host "  Replica Server diaktifkan (Kerberos port 80, $Store)." -ForegroundColor Green
}

$script:Step = 'firewall'
$rule = Get-NetFirewallRule | Where-Object $FirewallFilter | Select-Object -First 1
if (-not $rule) { Write-Warning 'Aturan firewall Hyper-V Replica HTTP Listener tidak ditemukan; aktifkan manual di Windows Defender Firewall > Inbound Rules.' }
elseif ("$($rule.Enabled)" -eq 'True') { Write-Step 'firewall Hyper-V Replica HTTP Listener sudah aktif' }
else { $rule | Enable-NetFirewallRule; Write-Host '  Firewall Hyper-V Replica HTTP Listener diaktifkan.' -ForegroundColor Green }

# --- Uji arah balik: HV-DRC-01 -> CLU-SITEA-RB (dipakai saat Reverse Replication / failback)
$script:Step = 'uji arah balik'
Write-Host '  Menguji koneksi arah balik ke CLU-SITEA-RB (maks. 10 menit)...' -ForegroundColor Gray
$deadline = (Get-Date).AddMinutes(10); $ok = $false; $last = ''
do {
    Clear-DnsClientCache
    try {
        Test-VMReplicationConnection -ReplicaServerName 'CLU-SITEA-RB.vdc.lab' -ReplicaServerPort 80 -AuthenticationType Kerberos -ErrorAction Stop | Out-Null
        $ok = $true
    } catch { $last = $_.Exception.Message; Start-Sleep -Seconds 30 }
} until ($ok -or (Get-Date) -gt $deadline)
if ($ok) { Write-Host '  Arah balik ke CLU-SITEA-RB berhasil.' -ForegroundColor Green }
else { Write-Warning "Arah balik ke CLU-SITEA-RB belum bisa: $last. Cek Broker online (01-Cluster-ReplicaBroker.ps1) dan DNS di DC-02; replikasi normal tetap bisa jalan." }

Get-VMReplicationServer | Format-List ReplicationEnabled, AllowedAuthenticationType, KerberosAuthenticationPort, ReplicationAllowedFromAnyServer, DefaultStorageLocation
Write-Host 'Selanjutnya: 03-Enable-AppReplication.ps1 di HV-NODE-01.' -ForegroundColor Yellow
