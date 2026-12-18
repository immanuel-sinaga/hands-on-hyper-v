#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membuat semua VM level-1 (L1) di laptop sesuai docs/ip-plan.md.

.DESCRIPTION
    - VM Windows: differencing disk dari Golden Image (read-only).
    - VM Alpine (RTR-01): disk kosong 4 GB + ISO Alpine, Secure Boot dimatikan.
    - Host Hyper-V (HV-NODE-01/02, HV-DRC-01): RAM static, nested virtualization,
      MAC spoofing, 2 NIC bernama Uplink-1 dan Uplink-2 (device naming aktif).
    VM tidak dinyalakan otomatis.

.NOTES
    Jalankan di: laptop (L0). Jalankan 01-New-LabSwitches.ps1 dulu.
    VM-APP-01 TIDAK dibuat di sini: ia VM nested di dalam cluster (lihat scripts/04-cluster).

.EXAMPLE
    # Laptop 64 GB: SCVMM-01 boleh memakai hingga 16 GB
    .\02-New-LabVMs.ps1 -GoldenVhdPath <vhdx> -AlpineIsoPath <iso> -SCVMMMaxRam 16GB
#>
param(
    [Parameter(Mandatory)] [string]$GoldenVhdPath,   # Golden Image read-only
    [Parameter(Mandatory)] [string]$AlpineIsoPath,   # alpine-virt-x.y.z-x86_64.iso
    [string]$LabPath = 'C:\HyperV-Lab',              # tempat VM & disk disimpan (sama dengan Build-Lab/Remove-Lab)
    # RAM maksimum SCVMM-01 (dynamic, mulai 4 GB). 8 GB untuk laptop 32 GB; 12-16 GB untuk laptop 64 GB.
    [ValidateRange(8589934592, 17179869184)] [long]$SCVMMMaxRam = 8GB   # 8 GB - 16 GB
)

$ErrorActionPreference = 'Stop'

# Spesifikasi sesuai docs/ip-plan.md. RamMode: Static | Dynamic.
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

if (-not (Get-Item $GoldenVhdPath).IsReadOnly) {
    Write-Warning 'Golden Image belum read-only. Jalankan 00-Prepare-GoldenImage.ps1 dulu.'
}

foreach ($vm in $vms) {
    $name = $vm.Name
    if (Get-VM -Name $name -ErrorAction SilentlyContinue) {
        Write-Host "$name sudah ada, dilewati." -ForegroundColor Yellow
        continue
    }

    $vmDir = Join-Path $LabPath $name
    New-Item -ItemType Directory -Path $vmDir -Force | Out-Null
    $osDisk = Join-Path $vmDir "$name-OS.vhdx"
    # Sisa percobaan yang gagal (disk ada, VM tidak): hapus agar bisa dibuat ulang.
    Get-ChildItem $vmDir -Filter '*.vhdx' -ErrorAction SilentlyContinue | Remove-Item -Force

    if ($vm.Os -eq 'Windows') {
        New-VHD -Path $osDisk -ParentPath $GoldenVhdPath -Differencing | Out-Null
        # Perbesar differencing disk (mis. SCVMM 60 GB) HANYA jika lebih besar dari ukuran Golden Image.
        # Resize-VHD gagal jika diminta mengecilkan disk di bawah MinimumSize (mis. Golden Image 127 GB).
        # Setelah diperbesar, perluas partisi C: di dalam VM.
        if ($vm.OsDiskSize -and (Get-VHD -Path $osDisk).Size -lt $vm.OsDiskSize) {
            Resize-VHD -Path $osDisk -SizeBytes $vm.OsDiskSize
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
        $dvd = Get-VMDvdDrive -VMName $name
        Set-VMFirmware -VMName $name -FirstBootDevice $dvd
    }

    if ($vm.Nested) {
        # Wajib saat VM mati: nested virtualization + MAC spoofing (untuk VM nested & SET).
        Set-VMProcessor -VMName $name -ExposeVirtualizationExtensions $true
        Get-VMNetworkAdapter -VMName $name | Set-VMNetworkAdapter -MacAddressSpoofing On
    }

    Write-Host "$name dibuat." -ForegroundColor Green
}

Get-VM -Name $vms.Name | Format-Table Name, State, ProcessorCount,
    @{n='RAM (MB)'; e={ $_.MemoryStartup / 1MB }}, DynamicMemoryEnabled
