#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membuat VM-APP-01 (Alpine, nested/L2) di CSV dan menjadikannya peran HA di cluster.

.DESCRIPTION
    VM-APP-01 adalah beban uji yang dipantau sepanjang uji chaos: hanya menjawab ping dan menyajikan satu
    halaman web. Dua hal yang baru dibanding VM sebelumnya (dan layak ditunjukkan di video):
      - disknya di CSV (C:\ClusterStorage\Volume1), jadi kedua node bisa menjalankannya;
      - ia peran HA di Failover Cluster Manager, dasar Uji 2 (Live Migration) dan Uji 3 (Hard Crash).
    Langkah pembuatannya sama seperti VM di Scene 2.1 dan 2.2, jadi di video cukup skrip ini.

    ISO Alpine harus ada di CSV agar kedua node bisa memakainya. Salin dari laptop (PowerShell Admin):
        Enable-VMIntegrationService -VMName HV-NODE-01 -Name 'Guest Service Interface'
        Copy-VMFile -Name HV-NODE-01 -SourcePath <folder media>\alpine-virt-<versi>-x86_64.iso `
            -DestinationPath C:\ClusterStorage\Volume1\ISO\ -FileSource Host -CreateFullPath
    Tanpa -IsoPath, skrip mencari alpine-virt-*-x86_64.iso di C:\ClusterStorage\Volume1\ISO (versi tertinggi).

    Pemeriksaan dulu, tanpa mengubah apa pun:
      - Dijalankan di node cluster CLU-SITEA; CSV ada; ISO Alpine ada di CSV.
      - SET-vSwitch ada di kedua node (VM terhubung ke sana dan harus bisa pindah node).
      - VM-APP-01 yang sudah ada harus di CSV, Generation 2, Secure Boot mati, RAM static 256 MB,
        dan peran cluster. VM yang sudah ada tetapi belum jadi peran cluster akan dijadikan peran.
    Semua masalah ditampilkan sekaligus.

.NOTES
    Video       : Scene 5.3 (VM-APP-01), dengan skrip
    Jalankan di : HV-NODE-01 sebagai VDC\Administrator, PowerShell sebagai Administrator
    Sebelumnya  : 01-New-Cluster.ps1 (atau manual); ISO Alpine disalin ke CSV;
                  internet sementara aktif di RTR-01 (rtr-01-temp-internet.sh on) untuk langkah sesudahnya
    Sesudahnya  : VMConnect ke VM-APP-01: setup-alpine (eth0 10.10.10.100/24, gateway 10.10.10.1, disk sda mode sys),
                  lalu 05-cluster\vm-app-01-setup.sh; setelah itu lepas ISO: Set-VMDvdDrive -VMName VM-APP-01 -Path $null
    Pemulihan   : Remove-ClusterGroup VM-APP-01 -RemoveResources; Remove-VM VM-APP-01; hapus folder di CSV
#>
param(
    [string]$IsoPath,                               # kosong = cari di C:\ClusterStorage\Volume1\ISO
    [string]$CsvPath = 'C:\ClusterStorage\Volume1'
)

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 16. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi;' -ForegroundColor Yellow
    Write-Host '        yang sudah ada dan sesuai akan dilewati.' -ForegroundColor Yellow
    break
}
$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }

$Name  = 'VM-APP-01'
$Nodes = 'HV-NODE-01', 'HV-NODE-02'
$copyHint = "di laptop: Enable-VMIntegrationService -VMName HV-NODE-01 -Name 'Guest Service Interface'; " +
            "Copy-VMFile -Name HV-NODE-01 -SourcePath <folder media>\alpine-virt-<versi>-x86_64.iso -DestinationPath $CsvPath\ISO\ -FileSource Host -CreateFullPath"

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
if ($env:COMPUTERNAME -notin $Nodes) {
    Add-Problem 'Mesin' $env:COMPUTERNAME 'HV-NODE-01 atau HV-NODE-02' 'jalankan skrip ini di node cluster'
}
$cluster = Get-Cluster -ErrorAction SilentlyContinue
if (-not $cluster -or $cluster.Name -ne 'CLU-SITEA') {
    Add-Problem 'Cluster' $(if ($cluster) { $cluster.Name } else { '(tidak ada)' }) 'CLU-SITEA' 'jalankan 01-New-Cluster.ps1 dulu (atau buat cluster manual di Failover Cluster Manager)'
}
if (-not (Test-Path $CsvPath)) {
    Add-Problem 'CSV' "$CsvPath tidak ada" 'ada' 'Failover Cluster Manager > Storage > Disks > disk 40 GB > Add to Cluster Shared Volumes'
} else {
    if ($IsoPath) {
        if (-not (Test-Path $IsoPath -PathType Leaf)) { Add-Problem 'ISO Alpine (-IsoPath)' $IsoPath 'file yang ada di CSV' $copyHint }
    } else {
        $isos = @(Get-ChildItem "$CsvPath\ISO" -Filter 'alpine-virt-*-x86_64.iso' -File -ErrorAction SilentlyContinue)
        if ($isos) {
            $IsoPath = $isos | Sort-Object -Descending -Property {
                try { [version]($_.Name -replace '^alpine-virt-([0-9.]+)-x86_64\.iso$', '$1') } catch { [version]'0.0' }
            } | Select-Object -First 1 -ExpandProperty FullName
        } else { Add-Problem "ISO Alpine di $CsvPath\ISO" '(tidak ada)' 'alpine-virt-<versi>-x86_64.iso' $copyHint }
    }
    if ($IsoPath -and -not $IsoPath.StartsWith($CsvPath, [StringComparison]::OrdinalIgnoreCase)) {
        Add-Problem 'Lokasi ISO' $IsoPath "di $CsvPath (terlihat kedua node)" $copyHint
    } elseif ($IsoPath -and (Test-Path $IsoPath)) { Write-Step "ISO: $IsoPath" }
}
foreach ($n in $Nodes) {
    if (-not (Get-VMSwitch -ComputerName $n -Name 'SET-vSwitch' -ErrorAction SilentlyContinue)) {
        Add-Problem "SET-vSwitch di $n" '(tidak ada)' 'ada' "jalankan 03-hyperv-hosts\01-Setup-HyperVHost.ps1 di $n"
    }
}

$vm = $null; $makeRole = $false
foreach ($n in $Nodes) { if (-not $vm) { $vm = Get-VM -ComputerName $n -Name $Name -ErrorAction SilentlyContinue } }
if ($vm) {
    $where = "Hyper-V Manager ($($vm.ComputerName)) > $Name > Settings"
    if (-not "$($vm.Path)".StartsWith($CsvPath, [StringComparison]::OrdinalIgnoreCase)) {
        Add-Problem "$Name lokasi" $vm.Path $CsvPath "VM harus di CSV: hapus VM itu (Remove-VM) lalu jalankan skrip ini lagi, atau pindahkan dengan Move-VMStorage -VMName $Name -DestinationStoragePath $CsvPath\$Name"
    }
    if ($vm.Generation -ne 2) { Add-Problem "$Name generasi" $vm.Generation 2 "hapus VM itu (Remove-VM) lalu jalankan skrip ini lagi" }
    if ($vm.DynamicMemoryEnabled -or $vm.MemoryStartup -ne 256MB) {
        Add-Problem "$Name RAM" "$($vm.MemoryStartup / 1MB) MB$(if ($vm.DynamicMemoryEnabled) { ' dynamic' })" '256 MB static' "$where > Memory (VM harus mati)"
    }
    if ("$((Get-VMFirmware -ComputerName $vm.ComputerName -VMName $Name).SecureBoot)" -ne 'Off') {
        Add-Problem "$Name Secure Boot" 'aktif' 'mati (Alpine)' "$where > Security > hapus centang Enable Secure Boot"
    }
    if (Get-ClusterGroup -Name $Name -ErrorAction SilentlyContinue) { Write-Step "$Name sudah ada dan sudah peran cluster" }
    else { $makeRole = $true; Write-Step "$Name sudah ada; akan dijadikan peran cluster" }
}

if ($Problems.Count) {
    Write-Host ''
    $Problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki $($Problems.Count) masalah di atas, lalu jalankan skrip ini lagi." -ForegroundColor Yellow
    exit 1
}
Write-Host '  Semua pemeriksaan lulus.' -ForegroundColor Green

# ================================================================= KERJAKAN
if (-not $vm) {
    $script:Step = "membuat $Name"
    $vhd = Join-Path $CsvPath "$Name\$Name.vhdx"
    New-Item -ItemType Directory -Path (Split-Path $vhd) -Force | Out-Null
    if (-not (Test-Path $vhd)) { New-VHD -Path $vhd -SizeBytes 4GB -Dynamic | Out-Null }
    New-VM -Name $Name -Generation 2 -MemoryStartupBytes 256MB -VHDPath $vhd -Path $CsvPath -SwitchName 'SET-vSwitch' | Out-Null
    Set-VMMemory    -VMName $Name -DynamicMemoryEnabled $false
    Set-VMProcessor -VMName $Name -Count 1
    Set-VMFirmware  -VMName $Name -EnableSecureBoot Off      # Alpine: Secure Boot harus mati
    Add-VMDvdDrive  -VMName $Name -Path $IsoPath
    Set-VMFirmware  -VMName $Name -FirstBootDevice (Get-VMDvdDrive -VMName $Name)
    Set-VM          -VMName $Name -AutomaticCheckpointsEnabled $false
    Write-Host "  $Name dibuat di $CsvPath." -ForegroundColor Green
    $makeRole = $true
}
if ($makeRole) {
    $script:Step = 'peran cluster'
    Add-ClusterVirtualMachineRole -VMName $Name | Out-Null   # cluster lokal
    Write-Host "  $Name dijadikan peran HA di cluster." -ForegroundColor Green
}
$script:Step = "menyalakan $Name"
if ((Get-ClusterGroup -Name $Name).State -ne 'Online') { Start-ClusterGroup -Name $Name | Out-Null; Write-Host "  $Name dinyalakan." -ForegroundColor Green }
else { Write-Step "$Name sudah berjalan" }

Write-Host "Selanjutnya: VMConnect ke $Name > setup-alpine (eth0 10.10.10.100/24, gateway 10.10.10.1, disk sda mode sys)," -ForegroundColor Yellow
Write-Host '             lalu 05-cluster/vm-app-01-setup.sh di dalamnya; setelah itu lepas ISO: Set-VMDvdDrive -VMName VM-APP-01 -Path $null' -ForegroundColor Yellow
