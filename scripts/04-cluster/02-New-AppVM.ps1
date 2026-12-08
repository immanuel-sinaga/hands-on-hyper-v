#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membuat VM-APP-01 (Alpine, nested/L2) di CSV dan menjadikannya peran HA di cluster.

.NOTES
    Jalankan di: HV-NODE-01 sebagai VDC\Administrator.
    Salin ISO Alpine ke CSV dulu agar kedua node bisa mengaksesnya, mis.:
        C:\ClusterStorage\Volume1\ISO\alpine-virt-x86_64.iso
    Setelah instalasi Alpine selesai, lepas ISO (Set-VMDvdDrive -Path $null) sebelum uji migrasi.
#>
param(
    [string]$IsoPath = 'C:\ClusterStorage\Volume1\ISO\alpine-virt-x86_64.iso',
    [string]$CsvPath = 'C:\ClusterStorage\Volume1'
)

$ErrorActionPreference = 'Stop'
$name = 'VM-APP-01'

if (-not (Test-Path $IsoPath)) { throw "ISO tidak ditemukan: $IsoPath" }

$vhd = Join-Path $CsvPath "$name\$name.vhdx"
New-Item -ItemType Directory -Path (Split-Path $vhd) -Force | Out-Null
New-VHD -Path $vhd -SizeBytes 4GB -Dynamic | Out-Null

New-VM -Name $name -Generation 2 -MemoryStartupBytes 256MB -VHDPath $vhd `
    -Path $CsvPath -SwitchName 'SET-vSwitch' | Out-Null
Set-VMMemory    -VMName $name -DynamicMemoryEnabled $false
Set-VMProcessor -VMName $name -Count 1
Set-VMFirmware  -VMName $name -EnableSecureBoot Off      # Alpine: Secure Boot harus mati
Add-VMDvdDrive  -VMName $name -Path $IsoPath
Set-VMFirmware  -VMName $name -FirstBootDevice (Get-VMDvdDrive -VMName $name)
Set-VM          -VMName $name -AutomaticCheckpointsEnabled $false

Add-ClusterVirtualMachineRole -Cluster 'CLU-SITEA' -VMName $name | Out-Null
Start-VM -Name $name

Write-Host "$name dibuat dan dijadikan peran HA. Lanjutkan instalasi Alpine lewat VMConnect," -ForegroundColor Green
Write-Host "lalu jalankan scripts/07-alpine/vm-app-01-setup.sh di dalamnya." -ForegroundColor Green
