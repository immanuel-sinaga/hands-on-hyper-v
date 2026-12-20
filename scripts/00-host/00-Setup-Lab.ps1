#Requires -RunAsAdministrator
#Requires -Modules Hyper-V
<#
.SYNOPSIS
    Menyiapkan laptop (L0) dalam satu langkah: Golden Image, dua virtual switch, dan 7 VM lab.

.DESCRIPTION
    Jalankan dari folder media (folder berisi ISO yang sudah diunduh). Skrip mencari sendiri:
      - ISO Windows Server 2025  : ISO mana pun di folder ini yang berisi sources\install.wim/.esd
      - ISO Alpine               : alpine-virt-<versi>-x86_64.iso (versi tertinggi jika ada beberapa)

    Langkah:
      1. Golden Image (40 GB) langsung dari ISO Windows, edisi Standard (Desktop Experience).
         Image yang baru diterapkan dari install.wim belum pernah boot, jadi tidak perlu sysprep:
         setiap VM menjalankan specialize + OOBE sendiri (SID unik). File ditandai read-only.
      2. Switch Internal vSW-SiteA dan vSW-SiteB (tanpa VLAN, laptop tidak diberi IP).
      3. VM level-1 sesuai docs/ip-plan.md:
         - VM Windows: differencing disk dari Golden Image. SCVMM-01 diperbesar ke 60 GB
           (partisi C: ikut diperluas sebelum VM pertama kali menyala).
         - RTR-01 (Alpine): disk kosong 4 GB + ISO Alpine, Secure Boot mati.
         - HV-NODE-01/02, HV-DRC-01: RAM static, nested virtualization, MAC spoofing,
           2 NIC bernama Uplink-1 dan Uplink-2 (device naming aktif).
         - VM-APP-01 TIDAK dibuat di sini: ia VM nested di dalam cluster (scripts/04-cluster).

    Aman dijalankan ulang: Golden Image, switch, dan VM yang sudah ada dilewati.
    VM tidak dinyalakan otomatis. Tidak ada password yang disimpan: saat VM Windows pertama kali
    menyala, OOBE meminta password Administrator.

.EXAMPLE
    # PowerShell sebagai Administrator
    cd C:\ISO                                       # folder media
    & 'C:\hands-on-hyper-v\scripts\00-host\00-Setup-Lab.ps1'

.EXAMPLE
    # Laptop 64 GB: SCVMM-01 boleh memakai hingga 16 GB; VM disimpan di drive lain
    & '...\00-Setup-Lab.ps1' -SCVMMMaxRam 16GB -LabPath D:\HyperV-Lab

.EXAMPLE
    # Memakai Golden Image buatan sendiri (VM referensi 40 GB + sysprep /generalize /oobe /shutdown)
    & '...\00-Setup-Lab.ps1' -GoldenVhdPath D:\Golden\WS2025-sysprep.vhdx

.NOTES
    Jalankan di: laptop (L0), PowerShell sebagai Administrator, dari folder media.
    Menggantikan 00-Prepare-GoldenImage.ps1, 01-New-LabSwitches.ps1, dan 02-New-LabVMs.ps1.
#>
param(
    [string]$MediaPath = (Get-Location).Path,   # folder media; default: folder saat ini (cd)
    [string]$WindowsIsoPath,                    # kosong = dicari di $MediaPath
    [string]$AlpineIsoPath,                     # kosong = dicari di $MediaPath
    [string]$LabPath = 'C:\HyperV-Lab',         # tempat VM & disk (sama dengan Build-Lab/Remove-Lab)
    [string]$GoldenVhdPath,                     # kosong = <LabPath>\Golden\WS2025-Golden.vhdx (dibuat jika belum ada)
    # RAM maksimum SCVMM-01 (dynamic, mulai 4 GB). 8 GB untuk laptop 32 GB; 12-16 GB untuk laptop 64 GB.
    [ValidateRange(8589934592, 17179869184)] [long]$SCVMMMaxRam = 8GB
)

$ErrorActionPreference = 'Stop'
if (-not $GoldenVhdPath) { $GoldenVhdPath = Join-Path $LabPath 'Golden\WS2025-Golden.vhdx' }

function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }

# ---------------------------------------------------------------- media
function Find-AlpineIso([string]$dir) {
    $isos = @(Get-ChildItem -Path $dir -Filter 'alpine-virt-*-x86_64.iso' -File -ErrorAction SilentlyContinue)
    if (-not $isos) { return $null }
    # Urutkan berdasarkan versi (3.23.10 > 3.23.4); nama yang tidak bisa dibaca versinya ditaruh terakhir.
    $isos | Sort-Object -Descending -Property {
        $v = $_.Name -replace '^alpine-virt-([0-9.]+)-x86_64\.iso$', '$1'
        try { [version]$v } catch { [version]'0.0' }
    } | Select-Object -First 1 -ExpandProperty FullName
}

function Get-IsoDriveLetter([string]$iso) {
    # Pakai drive yang sudah ada jika ISO sedang di-mount; jika tidak, mount sekarang.
    $img = Get-DiskImage -ImagePath $iso
    $mountedHere = -not $img.Attached
    if ($mountedHere) { $img = Mount-DiskImage -ImagePath $iso -PassThru }
    $letter = ($img | Get-Volume).DriveLetter
    [pscustomobject]@{ Letter = $letter; MountedHere = $mountedHere }
}

function Find-WindowsIso([string]$dir) {
    # ISO lain di folder media (Alpine & SQL Server dilewati) diperiksa satu per satu: cari sources\install.wim/.esd.
    $candidates = Get-ChildItem -Path $dir -Filter '*.iso' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike 'alpine*' -and $_.Name -notlike 'SQLServer*' }
    foreach ($c in $candidates) {
        $m = Get-IsoDriveLetter $c.FullName
        try {
            if ($m.Letter -and ((Test-Path "$($m.Letter):\sources\install.wim") -or (Test-Path "$($m.Letter):\sources\install.esd"))) {
                return $c.FullName
            }
        } finally { if ($m.MountedHere) { Dismount-DiskImage -ImagePath $c.FullName | Out-Null } }
    }
    $null
}

Write-Host "Folder media: $MediaPath" -ForegroundColor Cyan
if (-not (Test-Path $MediaPath)) { throw "Folder media tidak ditemukan: $MediaPath" }

if (-not $AlpineIsoPath) { $AlpineIsoPath = Find-AlpineIso $MediaPath }
if (-not $AlpineIsoPath -or -not (Test-Path $AlpineIsoPath)) {
    throw "ISO Alpine tidak ditemukan di $MediaPath (alpine-virt-<versi>-x86_64.iso). Unduh dulu, atau beri -AlpineIsoPath."
}
Write-Step "Alpine : $AlpineIsoPath"

$needGolden = -not (Test-Path $GoldenVhdPath)
if ($needGolden) {
    if (-not $WindowsIsoPath) { $WindowsIsoPath = Find-WindowsIso $MediaPath }
    if (-not $WindowsIsoPath -or -not (Test-Path $WindowsIsoPath)) {
        throw "ISO Windows Server 2025 tidak ditemukan di $MediaPath. Unduh dulu, atau beri -WindowsIsoPath."
    }
    Write-Step "Windows: $WindowsIsoPath"
} else {
    Write-Step "Golden Image sudah ada: $GoldenVhdPath"
}

# Ruang disk: lab terpakai ~45-65 GB (differencing disk); minta 80 GB kosong seperti di README.
New-Item -ItemType Directory -Path $LabPath -Force | Out-Null
$drive  = (Split-Path (Resolve-Path $LabPath).Path -Qualifier).TrimEnd(':')
$freeGB = [math]::Round((Get-PSDrive $drive).Free / 1GB)
if ($freeGB -lt 80) { Write-Warning "Ruang kosong di ${drive}: hanya $freeGB GB (disarankan min. 80 GB)." }

# ---------------------------------------------------------------- 1. Golden Image
Write-Host "`n[1/3] Golden Image" -ForegroundColor Cyan
if ($needGolden) {
    Write-Step 'membuat Golden Image langsung dari ISO (Expand-WindowsImage)...'
    New-Item (Split-Path $GoldenVhdPath) -ItemType Directory -Force | Out-Null
    # Dibangun dengan nama sementara; baru diganti ke nama akhir jika semua langkah berhasil.
    $buildVhd = "$GoldenVhdPath.building.vhdx"
    if (Test-Path $buildVhd) { Dismount-VHD -Path $buildVhd -ErrorAction SilentlyContinue; Remove-Item $buildVhd -Force }
    $iso = Get-IsoDriveLetter $WindowsIsoPath
    try {
        $wim = Get-ChildItem "$($iso.Letter):\sources\install.*" | Where-Object Extension -in '.wim', '.esd' | Select-Object -First 1
        $img = Get-WindowsImage -ImagePath $wim.FullName | Where-Object ImageName -like '*Standard*Desktop*' | Select-Object -First 1
        if (-not $img) { throw 'Edisi "Standard (Desktop Experience)" tidak ditemukan di ISO.' }
        Write-Step "edisi: $($img.ImageName)"
        New-VHD -Path $buildVhd -SizeBytes 40GB -Dynamic | Out-Null
        $disk = Mount-VHD -Path $buildVhd -Passthru | Get-Disk
        Initialize-Disk -Number $disk.Number -PartitionStyle GPT
        # Dibuat sebagai partisi data dulu agar bisa diberi huruf drive; diubah jadi EFI setelah bcdboot.
        $efi = New-Partition -DiskNumber $disk.Number -Size 260MB -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' -AssignDriveLetter
        $efi | Format-Volume -FileSystem FAT32 -NewFileSystemLabel 'System' -Confirm:$false | Out-Null
        # Initialize-Disk bisa sudah membuat partisi MSR; buat hanya jika belum ada.
        $msr = '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'
        if (-not (Get-Partition -DiskNumber $disk.Number | Where-Object GptType -eq $msr)) {
            New-Partition -DiskNumber $disk.Number -Size 16MB -GptType $msr | Out-Null
        }
        $os = New-Partition -DiskNumber $disk.Number -UseMaximumSize -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' -AssignDriveLetter
        $os | Format-Volume -FileSystem NTFS -NewFileSystemLabel 'Windows' -Confirm:$false | Out-Null
        $efiL = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $efi.PartitionNumber).DriveLetter
        $osL  = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $os.PartitionNumber).DriveLetter
        Write-Step 'menyalin image Windows (beberapa menit)...'
        Expand-WindowsImage -ImagePath $wim.FullName -Index $img.ImageIndex -ApplyPath "${osL}:\" | Out-Null
        # bcdboot milik laptop (bcdboot.exe dari dalam image tidak bisa berjalan dari disk yang di-mount).
        $bcdOut = & "$env:SystemRoot\System32\bcdboot.exe" "${osL}:\Windows" /s "${efiL}:" /f UEFI 2>&1
        if ($LASTEXITCODE -ne 0) { throw "bcdboot gagal (kode $LASTEXITCODE, Windows=${osL}:, System=${efiL}:): $($bcdOut -join ' ')" }
        Remove-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $efi.PartitionNumber -AccessPath "${efiL}:\"
        Set-Partition -DiskNumber $disk.Number -PartitionNumber $efi.PartitionNumber -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
    } finally {
        Dismount-VHD -Path $buildVhd -ErrorAction SilentlyContinue
        if ($iso.MountedHere) { Dismount-DiskImage -ImagePath $WindowsIsoPath | Out-Null }
    }
    Rename-Item -Path $buildVhd -NewName (Split-Path $GoldenVhdPath -Leaf)
}
# Disk induk dikunci: VM hanya menulis ke differencing disk masing-masing.
# JANGAN pernah menyalakan VM langsung dari disk induk ini.
$golden = Get-Item $GoldenVhdPath
if (-not $golden.IsReadOnly) { $golden.IsReadOnly = $true }
Write-Host "  Golden Image (read-only): $($golden.FullName)" -ForegroundColor Green

# ---------------------------------------------------------------- 2. Switch
Write-Host "`n[2/3] Virtual switch" -ForegroundColor Cyan
foreach ($name in 'vSW-SiteA', 'vSW-SiteB') {
    if (Get-VMSwitch -Name $name -ErrorAction SilentlyContinue) { Write-Step "$name sudah ada, dilewati."; continue }
    New-VMSwitch -Name $name -SwitchType Internal | Out-Null
    Write-Host "  $name dibuat (Internal)." -ForegroundColor Green
}

# ---------------------------------------------------------------- 3. VM
Write-Host "`n[3/3] VM lab" -ForegroundColor Cyan
# Spesifikasi sesuai docs/ip-plan.md. Satu baris = satu VM. RamMode: Static | Dynamic.
$vms = @(
    @{ Name='RTR-01';     Os='Alpine';  Cpu=1; Ram=256MB; RamMode='Static';  Nics=@(@{Name='SiteA';    Switch='vSW-SiteA'}, @{Name='SiteB';    Switch='vSW-SiteB'}) }
    @{ Name='DC-01';      Os='Windows'; Cpu=2; Ram=2GB;   RamMode='Dynamic'; Nics=@(@{Name='SiteA';    Switch='vSW-SiteA'}); DataDisks=@(@{Name='iSCSI'; Size=60GB}) }
    @{ Name='HV-NODE-01'; Os='Windows'; Cpu=4; Ram=3GB;   RamMode='Static';  Nics=@(@{Name='Uplink-1'; Switch='vSW-SiteA'}, @{Name='Uplink-2'; Switch='vSW-SiteA'}); Nested=$true }
    @{ Name='HV-NODE-02'; Os='Windows'; Cpu=4; Ram=3GB;   RamMode='Static';  Nics=@(@{Name='Uplink-1'; Switch='vSW-SiteA'}, @{Name='Uplink-2'; Switch='vSW-SiteA'}); Nested=$true }
    @{ Name='DC-02';      Os='Windows'; Cpu=1; Ram=2GB;   RamMode='Dynamic'; Nics=@(@{Name='SiteB';    Switch='vSW-SiteB'}) }
    @{ Name='HV-DRC-01';  Os='Windows'; Cpu=4; Ram=3GB;   RamMode='Static';  Nics=@(@{Name='Uplink-1'; Switch='vSW-SiteB'}, @{Name='Uplink-2'; Switch='vSW-SiteB'}); Nested=$true; DataDisks=@(@{Name='Replica'; Size=40GB}) }
    # SCVMM: dynamic, mulai 4 GB, maks $SCVMMMaxRam (default 8 GB; laptop 64 GB: -SCVMMMaxRam 12GB s.d. 16GB).
    @{ Name='SCVMM-01';   Os='Windows'; Cpu=4; Ram=4GB;   RamMode='Dynamic'; MaxRam=$SCVMMMaxRam; Nics=@(@{Name='SiteB'; Switch='vSW-SiteB'}); OsDiskSize=60GB }
)

foreach ($vm in $vms) {
    $name = $vm.Name
    if (Get-VM -Name $name -ErrorAction SilentlyContinue) { Write-Step "$name sudah ada, dilewati."; continue }

    $vmDir = Join-Path $LabPath $name
    New-Item -ItemType Directory -Path $vmDir -Force | Out-Null
    $osDisk = Join-Path $vmDir "$name-OS.vhdx"
    # Sisa percobaan yang gagal (disk ada, VM tidak): hapus agar bisa dibuat ulang.
    Get-ChildItem $vmDir -Filter '*.vhdx' -ErrorAction SilentlyContinue | Remove-Item -Force

    if ($vm.Os -eq 'Windows') {
        New-VHD -Path $osDisk -ParentPath $GoldenVhdPath -Differencing | Out-Null
        # Perbesar differencing disk (SCVMM-01: 60 GB) HANYA jika lebih besar dari Golden Image,
        # lalu perluas partisi Windows sebelum VM pertama kali menyala.
        if ($vm.OsDiskSize -and (Get-VHD -Path $osDisk).Size -lt $vm.OsDiskSize) {
            Resize-VHD -Path $osDisk -SizeBytes $vm.OsDiskSize
            $disk = Mount-VHD -Path $osDisk -Passthru | Get-Disk
            try {
                $part = Get-Partition -DiskNumber $disk.Number | Where-Object Type -eq 'Basic' |
                    Sort-Object Size -Descending | Select-Object -First 1
                $max = (Get-PartitionSupportedSize -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber).SizeMax
                if ($part.Size -lt $max - 1MB) { Resize-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber -Size $max }
            } catch {
                # Mis. Golden Image buatan sendiri dengan partisi Recovery di belakang C:.
                Write-Warning "${name}: partisi C: tidak bisa diperluas otomatis ($($_.Exception.Message)). Perluas di Disk Management VM."
            } finally { Dismount-VHD -Path $osDisk }
        }
    } else {
        New-VHD -Path $osDisk -SizeBytes 4GB -Dynamic | Out-Null
    }

    New-VM -Name $name -Generation 2 -MemoryStartupBytes $vm.Ram -VHDPath $osDisk -Path $LabPath | Out-Null
    # New-VM selalu membuat satu adapter jaringan; dihapus karena adapter bernama ditambahkan di bawah.
    Get-VMNetworkAdapter -VMName $name | Remove-VMNetworkAdapter
    Set-VMProcessor -VMName $name -Count $vm.Cpu
    Set-VM -VMName $name -AutomaticCheckpointsEnabled $false

    if ($vm.RamMode -eq 'Static') {
        Set-VMMemory -VMName $name -DynamicMemoryEnabled $false
    } else {
        $max = if ($vm.MaxRam) { $vm.MaxRam } else { $vm.Ram }
        Set-VMMemory -VMName $name -DynamicMemoryEnabled $true -MinimumBytes 512MB -StartupBytes $vm.Ram -MaximumBytes $max
    }

    foreach ($nic in $vm.Nics) {
        Add-VMNetworkAdapter -VMName $name -Name $nic.Name -SwitchName $nic.Switch
        # Device naming: nama adapter (mis. Uplink-1) terlihat dari dalam guest.
        Set-VMNetworkAdapter -VMName $name -Name $nic.Name -DeviceNaming On
    }

    foreach ($d in $vm.DataDisks) {
        $dataPath = Join-Path $vmDir "$name-$($d.Name).vhdx"
        New-VHD -Path $dataPath -SizeBytes $d.Size -Dynamic | Out-Null
        Add-VMHardDiskDrive -VMName $name -Path $dataPath
    }

    if ($vm.Os -eq 'Alpine') {
        Set-VMFirmware -VMName $name -EnableSecureBoot Off
        Add-VMDvdDrive -VMName $name -Path $AlpineIsoPath
        Set-VMFirmware -VMName $name -FirstBootDevice (Get-VMDvdDrive -VMName $name)
    }

    if ($vm.Nested) {
        # Wajib saat VM mati: nested virtualization (hanya lewat PowerShell) + MAC spoofing (untuk VM nested & SET).
        Set-VMProcessor -VMName $name -ExposeVirtualizationExtensions $true
        Get-VMNetworkAdapter -VMName $name | Set-VMNetworkAdapter -MacAddressSpoofing On
    }

    Write-Host "  $name dibuat." -ForegroundColor Green
}

# ---------------------------------------------------------------- ringkasan
Write-Host ''
Get-VM -Name $vms.Name | Format-Table Name, State, ProcessorCount,
    @{n='RAM (MB)'; e={ $_.MemoryStartup / 1MB }}, DynamicMemoryEnabled,
    @{n='Nested'; e={ (Get-VMProcessor -VMName $_.Name).ExposeVirtualizationExtensions }}
Write-Host 'Selanjutnya: nyalakan RTR-01 (instal Alpine, lalu scripts/07-alpine/rtr-01-setup.sh).' -ForegroundColor Yellow
Write-Host 'VM Windows: saat pertama kali menyala, OOBE meminta password Administrator.' -ForegroundColor Yellow
Write-Host "Jangan pindahkan $(Split-Path $AlpineIsoPath -Leaf) selama lab dipakai (RTR-01 memakainya dari $(Split-Path $AlpineIsoPath))." -ForegroundColor Yellow
