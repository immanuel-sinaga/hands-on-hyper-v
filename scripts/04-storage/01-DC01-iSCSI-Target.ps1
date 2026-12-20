#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Menjadikan DC-01 iSCSI Target: LUN-Quorum (1 GB) dan LUN-CSV-01 (40 GB), keduanya dynamic.

.DESCRIPTION
    Kenapa: cluster butuh disk bersama yang terlihat kedua node sekaligus. Di data center sungguhan disk ini
    datang dari SAN; di lab, DC-01 merangkap iSCSI Target. Kompromi demi RAM laptop (menghemat satu VM SAN,
    ~4 GB): di produksi, DC dan storage sebaiknya terpisah.
      - LUN-Quorum (1 GB): Disk Witness, suara ketiga quorum (Scene 5.2).
      - LUN-CSV-01 (40 GB): Cluster Shared Volume, rumah VM-APP-01.
    Target "CLU-SITEA" hanya mengizinkan HV-NODE-01 (10.10.10.21) dan HV-NODE-02 (10.10.10.22).

    Pemeriksaan dulu, tanpa mengubah apa pun:
      - Dijalankan di DC-01.
      - Disk data: volume berlabel "iSCSI" (dipakai apa adanya, huruf drive apa pun), atau disk kosong (RAW)
        berukuran 60 GB yang akan disiapkan sebagai E: (ganti dengan -DriveLetter jika E: terpakai).
      - LUN dan target yang sudah ada (mis. dibuat manual di Server Manager) harus sesuai: ukuran LUN,
        dan daftar initiator tepat .21 dan .22.
    Sudah ada dan sesuai -> dilewati. Semua masalah ditampilkan sekaligus.

.NOTES
    Video       : Scene 4.2 (iSCSI & CSV), dengan skrip; bukti di Server Manager > File and Storage Services > iSCSI
    Jalankan di : DC-01, PowerShell sebagai Administrator
    Sebelumnya  : 02-DC01-Sites-And-Accounts.ps1; host Hyper-V sudah punya IP (.21/.22) lewat 03-hyperv-hosts\01-Setup-HyperVHost.ps1
    Sesudahnya  : 02-Node-iSCSI-Initiator.ps1 di HV-NODE-01 dan HV-NODE-02
    Pemulihan   : Server Manager > iSCSI: hapus target/virtual disk; file .vhdx di <drive>:\iSCSI
#>
param(
    [ValidatePattern('^[D-Zd-z]$')] [string]$DriveLetter = 'E'
)

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 12. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi;' -ForegroundColor Yellow
    Write-Host '        yang sudah ada dan sesuai akan dilewati.' -ForegroundColor Yellow
    break
}
$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }

$Target     = 'CLU-SITEA'
$Initiators = 'IPAddress:10.10.10.21', 'IPAddress:10.10.10.22'
$DataSize   = 60GB
$Luns = @(
    @{ File = 'LUN-Quorum.vhdx'; Size = 1GB;  Desc = 'WSFC Disk Witness' }
    @{ File = 'LUN-CSV-01.vhdx'; Size = 40GB; Desc = 'Cluster Shared Volume (VM-APP-01)' }
)

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
if ($env:COMPUTERNAME -ne 'DC-01') {
    Add-Problem 'Mesin' $env:COMPUTERNAME 'DC-01' 'jalankan skrip ini di DC-01'
}

# --- disk data
$letter = $null; $initDisk = $null
$vol = Get-Volume -FileSystemLabel 'iSCSI' -ErrorAction SilentlyContinue | Where-Object DriveLetter | Select-Object -First 1
if ($vol) {
    $letter = "$($vol.DriveLetter)"
    Write-Step "volume iSCSI sudah ada di ${letter}:"
} else {
    $raw = @(Get-Disk | Where-Object { $_.PartitionStyle -eq 'RAW' -and $_.Size -eq $DataSize })
    if ($raw) {
        $initDisk = $raw[0]
        $letter = $DriveLetter.ToUpper()
        $used = Get-Volume -DriveLetter $letter -ErrorAction SilentlyContinue
        if ($used) {
            Add-Problem "Huruf drive $letter" "dipakai ($($used.FileSystemLabel) $($used.DriveType))" 'bebas' "jalankan lagi dengan huruf lain, mis. -DriveLetter F"
        } else { Write-Step "disk $($initDisk.Number) (60 GB, kosong) akan disiapkan sebagai ${letter}: berlabel iSCSI" }
    } else {
        $disks = (Get-Disk | ForEach-Object { "disk $($_.Number) $([math]::Round($_.Size / 1GB)) GB $($_.PartitionStyle)" }) -join '; '
        Add-Problem 'Disk data 60 GB' $disks 'disk kosong 60 GB, atau volume berlabel iSCSI' `
            ('disk sudah diformat manual? Disk Management > volume itu > Properties > beri label iSCSI. ' +
             'Disk tidak ada? Di laptop: New-VHD -Path C:\HyperV-Lab\DC-01\DC-01-iSCSI.vhdx -SizeBytes 60GB -Dynamic; Add-VMHardDiskDrive -VMName DC-01 -Path <file itu>')
    }
}

# --- role, LUN, target (hanya bisa ada jika role sudah terpasang)
$featureInstalled = (Get-WindowsFeature FS-iSCSITarget-Server).Installed
if ($featureInstalled -and $letter) {
    Write-Step 'role iSCSI Target Server sudah terpasang'
    foreach ($l in $Luns) {
        $path = "${letter}:\iSCSI\$($l.File)"
        $vd = Get-IscsiVirtualDisk -Path $path -ErrorAction SilentlyContinue
        if ($vd -and $vd.Size -ne $l.Size) {
            Add-Problem "Ukuran $($l.File)" "$([math]::Round($vd.Size / 1GB)) GB" "$([math]::Round($l.Size / 1GB)) GB" "Server Manager > iSCSI > hapus virtual disk itu (dan filenya), lalu jalankan skrip ini lagi"
        } elseif ($vd) { Write-Step "$($l.File) sudah ada" }
        elseif (Test-Path $path) {
            Add-Problem $path 'file ada, belum terdaftar sebagai virtual disk iSCSI' 'terdaftar' "Import-IscsiVirtualDisk -Path '$path', lalu jalankan skrip ini lagi"
        }
    }
    $t = Get-IscsiServerTarget -TargetName $Target -ErrorAction SilentlyContinue
    if ($t) {
        $have = @($t.InitiatorIds | ForEach-Object { "$_" }) | Sort-Object
        if (($have -join ',') -ne (($Initiators | Sort-Object) -join ',')) {
            Add-Problem "Initiator target $Target" ($have -join ', ') ($Initiators -join ', ') `
                "Server Manager > iSCSI > target $Target > Properties > Initiators (hanya IP 10.10.10.21 dan 10.10.10.22), atau Set-IscsiServerTarget -TargetName $Target -InitiatorIds $($Initiators -join ',')"
        } else { Write-Step "target $Target sudah ada (initiator .21 dan .22)" }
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
$script:Step = 'role iSCSI Target Server'
if (-not $featureInstalled) {
    Install-WindowsFeature FS-iSCSITarget-Server -IncludeManagementTools | Out-Null
    Write-Host '  Role iSCSI Target Server terpasang.' -ForegroundColor Green
}

$script:Step = 'disk data'
if ($initDisk) {
    Initialize-Disk -Number $initDisk.Number -PartitionStyle GPT
    New-Partition -DiskNumber $initDisk.Number -DriveLetter $letter -UseMaximumSize |
        Format-Volume -FileSystem NTFS -NewFileSystemLabel 'iSCSI' -Confirm:$false | Out-Null
    Write-Host "  Disk data disiapkan sebagai ${letter}: (iSCSI)." -ForegroundColor Green
}
$dir = "${letter}:\iSCSI"
New-Item -ItemType Directory -Path $dir -Force | Out-Null

$script:Step = 'LUN'
foreach ($l in $Luns) {
    $path = Join-Path $dir $l.File
    if (Get-IscsiVirtualDisk -Path $path -ErrorAction SilentlyContinue) { continue }
    New-IscsiVirtualDisk -Path $path -SizeBytes $l.Size -Description $l.Desc | Out-Null
    Write-Host "  $($l.File) dibuat ($([math]::Round($l.Size / 1GB)) GB, dynamic)." -ForegroundColor Green
}

$script:Step = "target $Target"
if (-not (Get-IscsiServerTarget -TargetName $Target -ErrorAction SilentlyContinue)) {
    New-IscsiServerTarget -TargetName $Target -InitiatorIds $Initiators | Out-Null
    Write-Host "  Target $Target dibuat (hanya .21 dan .22)." -ForegroundColor Green
}
$mapped = @(Get-IscsiVirtualDisk -TargetName $Target -ErrorAction SilentlyContinue | ForEach-Object Path)
foreach ($l in $Luns) {
    $path = Join-Path $dir $l.File
    if ($path -in $mapped) { continue }
    Add-IscsiVirtualDiskTargetMapping -TargetName $Target -Path $path
    Write-Host "  $($l.File) dipetakan ke $Target." -ForegroundColor Green
}

Get-IscsiServerTarget -TargetName $Target | Format-List TargetName, TargetIqn, InitiatorIds, LunMappings
Write-Host 'Selanjutnya: 02-Node-iSCSI-Initiator.ps1 di HV-NODE-01 dan HV-NODE-02.' -ForegroundColor Yellow
