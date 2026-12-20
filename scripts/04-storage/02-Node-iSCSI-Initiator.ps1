#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Menghubungkan node cluster ke iSCSI Target di DC-01 (dengan MPIO).

.DESCRIPTION
    Jalur: tiap node punya SATU vNIC host (vEthernet (SET-vSwitch)) dan DC-01 punya satu portal
    (10.10.10.10), jadi hanya ada satu sesi iSCSI = satu jalur di MPIO. Redundansi link datang dari SET
    (Uplink-1 + Uplink-2), bukan dari MPIO. MPIO tetap dipasang agar siap jika nanti ditambah jalur kedua.

    Langkah kecil yang mudah terlewat (ditemukan saat gladi, uji 16-12-2026):
    Saat host/cluster ditambahkan ke SCVMM, VMM menulis daftar perangkat MPIO di host
    (MPIOSupportedDeviceList / DsmSupportedDeviceList) untuk storage array yang didukungnya. Jika itu terjadi
    saat disk iSCSI sedang dipakai, Windows memeriksa ulang semua disk MPIO: jalur iSCSI diputus-sambung,
    CSV masuk paused (STATUS_DEVICE_BUSY) dan VM-APP-01 PausedCritical. Pencegahannya (dokumentasi
    Microsoft "MPIO tracking in VMM", learn.microsoft.com/system-center/vmm/hyper-v-mpio): isi daftar yang
    sama SEBELUM disk iSCSI dihubungkan. Skrip ini melakukannya, lalu baru menghubungkan target.
    Cek hasilnya: Get-MSDSMSupportedHW | Format-Table VendorId, ProductId
    (harus memuat NETAPP, EMC, HP, DGC, 3PARdata, EQLOGIC_, IBM).

    Pemeriksaan dulu, tanpa mengubah apa pun:
      - Dijalankan di HV-NODE-01 atau HV-NODE-02, anggota vdc.lab, dengan IP .21/.22
        (target di DC-01 hanya mengizinkan dua IP itu).
      - Port iSCSI DC-01 (10.10.10.10:3260) terjangkau.
      - Jika target sudah terhubung (mis. manual lewat iSCSI Initiator): sesi harus persistent, dan daftar
        MPIO harus sudah lengkap. Jika daftar belum lengkap saat disk sudah terhubung, skrip berhenti dan
        menjelaskan cara memutus sesi dulu; mengisi daftar saat disk terhubung justru memicu masalah di atas.
    Semua masalah ditampilkan sekaligus.

    Jika Multipath-IO baru dipasang, server minta restart: restart, lalu jalankan skrip ini lagi.
    Disk TIDAK diinisialisasi di sini; itu dilakukan sekali oleh 05-cluster\01-New-Cluster.ps1.

.NOTES
    Video       : Scene 4.2 (iSCSI & CSV), dengan skrip; bukti di Disk Management (disk 1 GB dan 40 GB, offline)
    Jalankan di : HV-NODE-01 dan HV-NODE-02 sebagai VDC\Administrator; jalankan 2x jika diminta restart
    Sebelumnya  : 01-DC01-iSCSI-Target.ps1 di DC-01; node sudah selesai 03-hyperv-hosts\01-Setup-HyperVHost.ps1
    Sesudahnya  : 05-cluster\01-New-Cluster.ps1 di HV-NODE-01 (atau manual di Failover Cluster Manager)
    Pemulihan   : iSCSI Initiator > Targets > Disconnect; Favorite Targets > Remove
#>
param(
    [string]$TargetPortal = '10.10.10.10'
)

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 13. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi;' -ForegroundColor Yellow
    Write-Host '        yang sudah sesuai akan dilewati.' -ForegroundColor Yellow
    break
}
$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }
function Test-Port([string]$Ip, [int]$Port) {
    $c = [System.Net.Sockets.TcpClient]::new()
    try { $c.ConnectAsync($Ip, $Port).Wait(3000) -and $c.Connected } catch { $false } finally { $c.Dispose() }
}

$NodeIp = @{ 'HV-NODE-01' = '10.10.10.21'; 'HV-NODE-02' = '10.10.10.22' }
# Daftar perangkat MPIO yang ditulis VMM saat host/cluster ditambahkan (diamati 16-12-2026 pada VMM 2025).
$VmmMpioIds = @(
    @('NETAPP', 'LUN'), @('NETAPP', 'LUN C-Mode'), @('EMC', 'SYMMETRIX'), @('HP', 'HSV300'),
    @('DGC', 'DISK'), @('DGC', 'LUNZ'), @('DGC', 'RAID 0'), @('DGC', 'RAID 1'), @('DGC', 'RAID 10'),
    @('DGC', 'RAID 3'), @('DGC', 'RAID 5'), @('DGC', 'VRAID'), @('3PARdata', 'VV'), @('EQLOGIC_', '100E-00'), @('IBM', '2145')
)

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
$name = $env:COMPUTERNAME
$cs = Get-CimInstance Win32_ComputerSystem
if (-not $NodeIp.ContainsKey($name)) {
    Add-Problem 'Mesin' $name 'HV-NODE-01 atau HV-NODE-02' 'jalankan skrip ini di kedua node cluster (bukan HV-DRC-01: host DR tidak memakai disk bersama)'
} else {
    if (-not $cs.PartOfDomain -or $cs.Domain -ne 'vdc.lab') {
        Add-Problem 'Keanggotaan domain' $(if ($cs.PartOfDomain) { $cs.Domain } else { 'WORKGROUP' }) 'vdc.lab' 'jalankan 03-hyperv-hosts\01-Setup-HyperVHost.ps1 sampai selesai'
    }
    if (-not (Get-NetIPAddress -AddressFamily IPv4 -IPAddress $NodeIp[$name] -ErrorAction SilentlyContinue)) {
        Add-Problem "IP $name" '(tidak ada)' $NodeIp[$name] 'target iSCSI hanya mengizinkan IP .21/.22: jalankan 03-hyperv-hosts\01-Setup-HyperVHost.ps1'
    }
}
if (-not (Test-Port $TargetPortal 3260)) {
    Add-Problem "Portal iSCSI $TargetPortal`:3260" 'tidak terjangkau' 'terjangkau' 'cek DC-01 menyala dan 01-DC01-iSCSI-Target.ps1 sudah dijalankan di DC-01'
}

$mpio = Get-WindowsFeature Multipath-IO
$mpioReady = $mpio.InstallState -eq 'Installed'
if ("$($mpio.InstallState)" -eq 'InstallPending') {
    Add-Problem 'Multipath-IO' 'menunggu restart' 'terpasang' 'restart dulu (Restart-Computer), lalu jalankan skrip ini lagi'
}

$connected = @()
$missingIds = @($VmmMpioIds)
if ($mpioReady) {
    $have = @(Get-MSDSMSupportedHW | ForEach-Object { "$($_.VendorId)|$($_.ProductId)" })
    $missingIds = @($VmmMpioIds | Where-Object { $have -notcontains "$($_[0])|$($_[1])" })
    if (-not $missingIds) { Write-Step 'daftar perangkat MPIO untuk VMM sudah lengkap' }
}
if ((Get-Service MSiSCSI).Status -eq 'Running') {
    $connected = @(Get-IscsiTarget -ErrorAction SilentlyContinue | Where-Object IsConnected)
}
if ($connected) {
    if ($missingIds) {
        Add-Problem 'Urutan MPIO' "disk iSCSI sudah terhubung, daftar MPIO belum lengkap ($($missingIds.Count) entri kurang)" 'daftar diisi SEBELUM disk terhubung' `
            ("putuskan sesi dulu (VM-APP-01 harus mati jika sudah ada): " +
             "Get-IscsiTarget | Where-Object IsConnected | Disconnect-IscsiTarget -Confirm:`$false; lalu jalankan skrip ini lagi")
    }
    foreach ($s in @(Get-IscsiSession -ErrorAction SilentlyContinue)) {
        if (-not $s.IsPersistent) {
            Add-Problem "Sesi iSCSI $($s.TargetNodeAddress)" 'tidak persistent (hilang setelah restart)' 'persistent' `
                'iSCSI Initiator > Targets > Disconnect, lalu jalankan skrip ini (menghubungkan ulang secara persistent)'
        }
    }
    if (-not $Problems.Count) { Write-Step "target sudah terhubung: $(($connected.NodeAddress) -join ', ')" }
}

if ($Problems.Count) {
    Write-Host ''
    $Problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki $($Problems.Count) masalah di atas, lalu jalankan skrip ini lagi." -ForegroundColor Yellow
    exit 1
}
Write-Host '  Semua pemeriksaan lulus.' -ForegroundColor Green

# ================================================================= KERJAKAN
$script:Step = 'Multipath-IO'
if (-not $mpioReady) {
    Install-WindowsFeature Multipath-IO | Out-Null
    Write-Host '  Multipath-IO terpasang. RESTART diperlukan: Restart-Computer, lalu jalankan skrip ini lagi.' -ForegroundColor Yellow
    exit 0
}

$script:Step = 'MPIO: klaim otomatis iSCSI'
if ((Get-MSDSMAutomaticClaimSettings)['iSCSI']) { Write-Step 'klaim otomatis iSCSI sudah aktif' }
else { Enable-MSDSMAutomaticClaim -BusType iSCSI; Write-Host '  Klaim otomatis MPIO untuk iSCSI diaktifkan.' -ForegroundColor Green }

$script:Step = 'MPIO: daftar perangkat VMM'
foreach ($id in $missingIds) { New-MSDSMSupportedHW -VendorId $id[0] -ProductId $id[1] | Out-Null }
if ($missingIds) { Write-Host "  $($missingIds.Count) entri daftar perangkat MPIO ditambahkan (sebelum disk terhubung)." -ForegroundColor Green }

$script:Step = 'layanan iSCSI Initiator'
if ((Get-Service MSiSCSI).StartType -ne 'Automatic') { Set-Service -Name MSiSCSI -StartupType Automatic }
if ((Get-Service MSiSCSI).Status -ne 'Running') { Start-Service -Name MSiSCSI }

$script:Step = 'menghubungkan target'
if (-not (Get-IscsiTargetPortal | Where-Object TargetPortalAddress -eq $TargetPortal)) {
    New-IscsiTargetPortal -TargetPortalAddress $TargetPortal | Out-Null
    Write-Host "  Portal $TargetPortal ditambahkan." -ForegroundColor Green
}
foreach ($t in @(Get-IscsiTarget | Where-Object { -not $_.IsConnected })) {
    Connect-IscsiTarget -NodeAddress $t.NodeAddress -IsPersistent $true -IsMultipathEnabled $true | Out-Null
    Write-Host "  Terhubung (persistent): $($t.NodeAddress)" -ForegroundColor Green
}

$disks = @(Get-Disk | Where-Object BusType -eq 'iSCSI')
Get-IscsiSession | Format-Table TargetNodeAddress, IsConnected, IsPersistent
$disks | Format-Table Number, FriendlyName, @{ n = 'GB'; e = { [math]::Round($_.Size / 1GB) } }, PartitionStyle, OperationalStatus
$sizes = @($disks | ForEach-Object { [math]::Round($_.Size / 1GB) }) | Sort-Object
if (($sizes -join ',') -ne '1,40') {
    Write-Warning "Disk iSCSI yang terlihat: $(if ($sizes) { ($sizes -join ' GB, ') + ' GB' } else { 'tidak ada' }); seharusnya 1 GB dan 40 GB. Cek pemetaan LUN di DC-01 (01-DC01-iSCSI-Target.ps1)."
}
Write-Host 'Selanjutnya: jalankan skrip ini juga di node lainnya, lalu 05-cluster\01-New-Cluster.ps1 di HV-NODE-01.' -ForegroundColor Yellow
