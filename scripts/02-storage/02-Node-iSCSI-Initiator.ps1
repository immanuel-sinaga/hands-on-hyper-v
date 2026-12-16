#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Menghubungkan host cluster ke iSCSI Target di DC-01 (dengan MPIO).

.NOTES
    Jalankan di: HV-NODE-01 dan HV-NODE-02 (setelah join domain).
    Jika Multipath-IO baru diinstal, server meminta restart; jalankan ulang skrip ini setelahnya.
    Jangan inisialisasi disk di sini; itu dilakukan sekali oleh 04-cluster\01-New-Cluster.ps1.

    Catatan jalur: tiap node punya SATU vNIC host (vEthernet (SET-vSwitch)) dan DC-01 punya satu
    portal (10.10.10.10), jadi hanya ada satu sesi iSCSI = satu jalur di MPIO. Redundansi link
    datang dari SET (Uplink-1 + Uplink-2), bukan dari MPIO. MPIO tetap dipasang agar siap jika
    nanti ditambah vNIC/portal kedua.
#>
param(
    [string]$TargetPortal = '10.10.10.10'
)

$ErrorActionPreference = 'Stop'

$mpio = Get-WindowsFeature Multipath-IO
if (-not $mpio.Installed) {
    Install-WindowsFeature Multipath-IO
    Write-Warning 'Multipath-IO terinstal. Restart, lalu jalankan skrip ini lagi.'
    return
}
Enable-MSDSMAutomaticClaim -BusType iSCSI

# Daftar perangkat MPIO yang ditambahkan SCVMM saat host/cluster ditambahkan ke VMM. Jika VMM yang menambahkannya
# saat disk iSCSI sudah dipakai, Windows memeriksa ulang semua disk MPIO (PnP): jalur iSCSI diputus-sambung,
# CSV pause (STATUS_DEVICE_BUSY) dan VM PausedCritical. Diisi di sini, SEBELUM disk iSCSI terhubung.
# Sumber: learn.microsoft.com/system-center/vmm/hyper-v-mpio ("MPIO tracking in VMM").
$VmmMpioIds = @(
    @('NETAPP', 'LUN'), @('NETAPP', 'LUN C-Mode'), @('EMC', 'SYMMETRIX'), @('HP', 'HSV300'),
    @('DGC', 'DISK'), @('DGC', 'LUNZ'), @('DGC', 'RAID 0'), @('DGC', 'RAID 1'), @('DGC', 'RAID 10'),
    @('DGC', 'RAID 3'), @('DGC', 'RAID 5'), @('DGC', 'VRAID'), @('3PARdata', 'VV'), @('EQLOGIC_', '100E-00'), @('IBM', '2145')
)
$have = @(Get-MSDSMSupportedHW | ForEach-Object { "$($_.VendorId)|$($_.ProductId)" })
foreach ($id in $VmmMpioIds) {
    if ($have -notcontains "$($id[0])|$($id[1])") { New-MSDSMSupportedHW -VendorId $id[0] -ProductId $id[1] | Out-Null }
}

Set-Service -Name MSiSCSI -StartupType Automatic
Start-Service -Name MSiSCSI

if (-not (Get-IscsiTargetPortal | Where-Object TargetPortalAddress -eq $TargetPortal)) {
    New-IscsiTargetPortal -TargetPortalAddress $TargetPortal | Out-Null
}

Get-IscsiTarget | Where-Object { -not $_.IsConnected } |
    Connect-IscsiTarget -IsPersistent $true -IsMultipathEnabled $true | Out-Null

Get-IscsiSession | Format-Table TargetNodeAddress, IsConnected, IsPersistent
Get-Disk | Where-Object BusType -eq 'iSCSI' | Format-Table Number, FriendlyName, Size, PartitionStyle
