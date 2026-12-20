#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Langkah pertama di host Hyper-V nested: beri nama NIC sesuai nama di laptop (Uplink-1, Uplink-2),
    lalu instal role Hyper-V (+ restart otomatis).

.DESCRIPTION
    Kenapa NIC perlu diberi nama: dari dalam VM, kedua NIC terlihat sama ("Ethernet", "Ethernet 2"), dan
    urutannya tidak dijamin sama dengan di laptop. Laptop sudah menyalakan "device naming" pada kedua NIC
    (00-Setup-Lab.ps1), jadi nama Hyper-V-nya (Uplink-1, Uplink-2) terbaca di properti lanjutan adapter.
    Skrip ini mengganti nama adapter Windows sesuai nama itu, supaya SET memakai pasangan yang benar dan
    Uji 1 (memutus Uplink-1 di laptop) benar-benar memutus adapter yang dimaksud.

    Di video (Scene 4.1) HV-NODE-01 dikerjakan manual, dengan perintah yang sama:
        Get-NetAdapterAdvancedProperty -RegistryKeyword HyperVNetworkAdapterName | Format-Table Name, DisplayValue
        Rename-NetAdapter -Name 'Ethernet' -NewName 'Uplink-1'      # pasangkan setiap Name dengan DisplayValue-nya
        Install-WindowsFeature Hyper-V -IncludeManagementTools -Restart
    (Cara lama tanpa device naming: cocokkan MAC address di Hyper-V Manager laptop dengan Get-NetAdapter.)
    Menjalankan skrip ini setelah langkah manual aman: yang sudah sesuai dilewati.

    Pemeriksaan dulu, tanpa mengubah apa pun:
      - Windows Server (Install-WindowsFeature tersedia).
      - Nested virtualization terlihat dari dalam VM (jika role Hyper-V belum terpasang).
      - Tepat dua adapter fisik, masing-masing membawa nama Hyper-V Uplink-1 dan Uplink-2,
        atau sudah bernama Uplink-1 dan Uplink-2.
    Sudah bernama dan role sudah terpasang -> tidak ada yang dikerjakan. Semua masalah ditampilkan sekaligus.

.NOTES
    Video       : Scene 4.1 (Host & SET): manual di HV-NODE-01; skrip di HV-NODE-02 dan HV-DRC-01 (time-lapse)
    Jalankan di : HV-NODE-01, HV-NODE-02, HV-DRC-01; PowerShell sebagai Administrator (konsol VMConnect)
    Sebelumnya  : OOBE selesai di VM ini (password Administrator)
    Sesudahnya  : restart otomatis, lalu 02-New-SETSwitch.ps1 -NewName <nama host>
    Pemulihan   : nama adapter bisa dikembalikan dengan Rename-NetAdapter; role dilepas dengan
                  Uninstall-WindowsFeature Hyper-V -Restart
#>

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 11. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi;' -ForegroundColor Yellow
    Write-Host '        yang sudah sesuai akan dilewati.' -ForegroundColor Yellow
    break
}
$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }

# Nama Hyper-V adapter (device naming). Kata kunci registri tidak bergantung bahasa; nama tampilan
# bahasa Inggris dipakai sebagai cadangan.
function Get-HyperVAdapterName($adapterName) {
    $prop = Get-NetAdapterAdvancedProperty -Name $adapterName -AllProperties -ErrorAction SilentlyContinue |
        Where-Object { $_.RegistryKeyword -eq 'HyperVNetworkAdapterName' -or $_.DisplayName -eq 'Hyper-V Network Adapter Name' } |
        Select-Object -First 1
    if (-not $prop) { return $null }
    $v = "$($prop.DisplayValue)"
    if (-not $v) { $v = ($prop.RegistryValue -join '') }
    $v.Trim()
}

$Uplinks = 'Uplink-1', 'Uplink-2'

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
if (-not (Get-Command Install-WindowsFeature -ErrorAction SilentlyContinue)) {
    Add-Problem 'Sistem operasi' 'bukan Windows Server' 'Windows Server 2025' 'jalankan skrip ini di HV-NODE-01, HV-NODE-02, atau HV-DRC-01'
}
$roleInstalled = $false
if (-not $Problems.Count) {
    $roleInstalled = (Get-WindowsFeature Hyper-V).Installed
    if ($roleInstalled) { Write-Step 'role Hyper-V sudah terpasang' }
    else {
        $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
        if (-not $cpu.VirtualizationFirmwareEnabled) {
            Add-Problem 'Nested virtualization' 'tidak terlihat dari dalam VM' 'aktif' `
                "di laptop (PowerShell Admin), VM harus mati: Set-VMProcessor -VMName <nama VM ini> -ExposeVirtualizationExtensions `$true; nyalakan lagi, lalu ulangi"
        }
    }
}

# --- adapter: sudah bernama Uplink-1/2, atau membawa nama Hyper-V-nya
$physical = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)
$renames = @()
$named = @($physical | Where-Object Name -in $Uplinks)
if ($named.Count -eq 2) {
    Write-Step 'adapter sudah bernama Uplink-1 dan Uplink-2'
} elseif ($roleInstalled -and (Get-VMSwitch -Name 'SET-vSwitch' -ErrorAction SilentlyContinue)) {
    Write-Step 'SET-vSwitch sudah ada; nama adapter tidak diubah'
} else {
    if ($physical.Count -ne 2) {
        Add-Problem 'Jumlah adapter fisik' "$($physical.Count) ($(($physical.Name) -join ', '))" '2 (Uplink-1, Uplink-2)' `
            'di laptop: Get-VMNetworkAdapter -VMName <nama VM ini> harus menunjukkan Uplink-1 dan Uplink-2'
    }
    foreach ($a in $physical) {
        $hv = Get-HyperVAdapterName $a.Name
        if (-not $hv) {
            Add-Problem "Nama Hyper-V adapter '$($a.Name)'" '(tidak terbaca)' 'Uplink-1 atau Uplink-2' `
                "di laptop, VM mati: Set-VMNetworkAdapter -VMName <nama VM ini> -Name Uplink-1 -DeviceNaming On (dan Uplink-2); nyalakan lagi, lalu ulangi"
        } elseif ($hv -notin $Uplinks) {
            Add-Problem "Nama Hyper-V adapter '$($a.Name)'" $hv 'Uplink-1 atau Uplink-2' `
                "di laptop: Rename-VMNetworkAdapter -VMName <nama VM ini> -Name '$hv' -NewName 'Uplink-1' (atau Uplink-2)"
        } elseif ($a.Name -ne $hv) {
            $renames += [pscustomobject]@{ From = $a.Name; To = $hv }
            Write-Step "$($a.Name) -> $hv"
        }
    }
    $targets = @(@($renames | ForEach-Object To) + @($physical | Where-Object Name -in $Uplinks | ForEach-Object Name) | Where-Object { $_ })
    if ($targets.Count -ne @($targets | Sort-Object -Unique).Count) {
        Add-Problem 'Nama Hyper-V kedua adapter' ($targets -join ', ') 'Uplink-1 dan Uplink-2 (berbeda)' `
            'di laptop: Get-VMNetworkAdapter -VMName <nama VM ini>; beri nama berbeda dengan Rename-VMNetworkAdapter'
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
$script:Step = 'nama adapter'
foreach ($r in $renames) {
    Rename-NetAdapter -Name $r.From -NewName $r.To
    Write-Host "  $($r.From) diganti nama menjadi $($r.To)." -ForegroundColor Green
}

$script:Step = 'instal role Hyper-V'
if ($roleInstalled) {
    Write-Host '  Role Hyper-V sudah terpasang. Lanjut: 02-New-SETSwitch.ps1 -NewName <nama host>' -ForegroundColor Green
} else {
    Write-Host '  Menginstal role Hyper-V; server restart otomatis. Setelah itu: 02-New-SETSwitch.ps1 -NewName <nama host>' -ForegroundColor Yellow
    Install-WindowsFeature Hyper-V -IncludeManagementTools -Restart | Out-Null
}
