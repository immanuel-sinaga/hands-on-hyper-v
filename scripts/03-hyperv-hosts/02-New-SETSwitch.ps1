#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membuat SET-vSwitch (Switch Embedded Teaming) dari Uplink-1 + Uplink-2, lalu memberi nama host,
    IP, gateway, dan DNS pada vNIC host (vEthernet (SET-vSwitch)).

.DESCRIPTION
    SET = teaming yang dibuat langsung di dalam virtual switch Hyper-V, bukan lapisan terpisah di bawahnya.
    Dua uplink = tidak ada single point of failure di jaringan host: jika Uplink-1 putus, trafik pindah
    ke Uplink-2 (dibuktikan di Uji 1). SET tidak bisa dibuat di Hyper-V Manager; hanya lewat PowerShell
    (atau SCVMM).

    Perintah intinya, sama dengan yang diketik di video:
        New-VMSwitch -Name 'SET-vSwitch' -NetAdapterName 'Uplink-1','Uplink-2' `
            -EnableEmbeddedTeaming $true -AllowManagementOS $true
    Skrip ini menambahkan pemeriksaan, mode load balancing Dynamic (default SET berbeda antar versi
    Windows Server, jadi diset eksplisit), lalu IP host lewat 02-identity\00-Set-LabIP.ps1.

    Pemeriksaan dulu, tanpa mengubah apa pun:
      - Role Hyper-V terpasang; Uplink-1 dan Uplink-2 ada (01-HyperVHost-Install-Role.ps1).
      - Nama komputer: nama bawaan WIN-..., nama host ini, atau nama ini menunggu restart.
      - SET-vSwitch yang sudah ada (mis. diketik manual di video): harus SET dengan tepat Uplink-1 dan
        Uplink-2 dan vNIC host aktif. Switch lain yang memakai Uplink-1/2 -> berhenti.
    Semua masalah ditampilkan sekaligus.

    Koneksi jaringan putus sebentar saat switch dibuat: jalankan dari konsol VM (VMConnect), bukan RDP.

.EXAMPLE
    .\02-New-SETSwitch.ps1 -NewName HV-NODE-01
.EXAMPLE
    .\02-New-SETSwitch.ps1 -NewName HV-DRC-01

.NOTES
    Video       : Scene 4.1 (Host & SET): di HV-NODE-01 perintah SET diketik manual lalu Get-VMSwitchTeam,
                  dan skrip ini menyusul untuk IP, nama, dan Dynamic; di dua host lainnya skrip saja
    Jalankan di : HV-NODE-01, HV-NODE-02, HV-DRC-01; PowerShell sebagai Administrator (konsol VMConnect)
    Sebelumnya  : 01-HyperVHost-Install-Role.ps1 (restart otomatis)
    Sesudahnya  : restart (nama baru), lalu 02-identity\04-Join-Domain.ps1
    Pemulihan   : Remove-VMSwitch -Name SET-vSwitch (dari konsol VMConnect), lalu jalankan skrip ini lagi
#>
param(
    [Parameter(Mandatory)] [ValidateSet('HV-NODE-01', 'HV-NODE-02', 'HV-DRC-01')] [string]$NewName
)

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 12. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi;' -ForegroundColor Yellow
    Write-Host '        yang sudah sesuai akan dilewati.' -ForegroundColor Yellow
    break
}
$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }

$Switch  = 'SET-vSwitch'
$Uplinks = 'Uplink-1', 'Uplink-2'

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan

# --- role Hyper-V
if (-not (Get-Command Get-WindowsFeature -ErrorAction SilentlyContinue) -or -not (Get-WindowsFeature Hyper-V).Installed) {
    Add-Problem 'Role Hyper-V' 'belum terpasang' 'terpasang' 'jalankan 01-HyperVHost-Install-Role.ps1 (restart otomatis), lalu ulangi'
}

# --- nama komputer
$cs = Get-CimInstance Win32_ComputerSystem
$active  = $env:COMPUTERNAME
$pending = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName').ComputerName
if ($active -ne $NewName -and $pending -ne $NewName -and -not ($active -like 'WIN-*' -and -not $cs.PartOfDomain)) {
    Add-Problem 'Nama komputer' $active "$NewName (atau nama bawaan WIN-...)" `
        "salah VM? Nama di -NewName harus nama host ini. Jika memang host ini: sysdm.cpl > Change > Computer name = $NewName > restart"
}

# --- Hyper-V siap (WMI) dan switch
if (-not $Problems.Count) {
    # Setelah restart role Hyper-V, layanan vmms bisa sudah jalan sebelum antarmuka WMI Hyper-V siap;
    # New-VMSwitch lalu gagal ("could not access an expected WMI class"). Tunggu sampai WMI menjawab (maks. 10 menit).
    $ready = $false
    for ($i = 0; $i -lt 60 -and -not $ready; $i++) {
        try { Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemManagementService -ErrorAction Stop | Out-Null; $ready = $true }
        catch { if ($i -eq 0) { Write-Host '  Menunggu Hyper-V siap...' -ForegroundColor Yellow }; Start-Sleep 10 }
    }
    if (-not $ready) {
        Add-Problem 'Hyper-V (WMI)' 'belum siap setelah 10 menit' 'siap' 'restart host ini, lalu ulangi'
    }
}
$createSwitch = $false
if (-not $Problems.Count) {
    $set = Get-VMSwitch -Name $Switch -ErrorAction SilentlyContinue
    if ($set) {
        $team = Get-VMSwitchTeam -Name $Switch -ErrorAction SilentlyContinue
        $members = @()
        if ($team) { $members = @($team.NetAdapterInterfaceDescription | ForEach-Object { (Get-NetAdapter -InterfaceDescription $_).Name }) }
        if (-not $set.EmbeddedTeamingEnabled -or (($members | Sort-Object) -join ',') -ne ($Uplinks -join ',')) {
            $found = if ($set.EmbeddedTeamingEnabled) { "SET dengan $($members -join ', ')" } else { "switch biasa ($($set.SwitchType))" }
            Add-Problem "Switch $Switch" $found 'SET dengan tepat Uplink-1 dan Uplink-2' `
                "dari konsol VMConnect: Remove-VMSwitch -Name $Switch, lalu jalankan skrip ini lagi (atau ketik ulang perintah SET di header skrip ini)"
        } elseif (-not $set.AllowManagementOS) {
            Add-Problem "Switch $Switch, vNIC host" 'tidak ada (AllowManagementOS mati)' 'ada' "Set-VMSwitch -Name $Switch -AllowManagementOS `$true"
        } else { Write-Step "$Switch sudah ada (SET: Uplink-1, Uplink-2)" }
    } else {
        foreach ($u in $Uplinks) {
            if (-not (Get-NetAdapter -Name $u -ErrorAction SilentlyContinue)) {
                Add-Problem "Adapter $u" 'tidak ada' 'ada' 'jalankan 01-HyperVHost-Install-Role.ps1 (memberi nama Uplink-1/Uplink-2), lalu ulangi'
            }
        }
        # Uplink yang sudah dipakai switch lain tidak bisa masuk SET.
        foreach ($other in @(Get-VMSwitch -SwitchType External -ErrorAction SilentlyContinue)) {
            $descs = @($other.NetAdapterInterfaceDescriptions) + @($other.NetAdapterInterfaceDescription) | Where-Object { $_ }
            $used = @($descs | ForEach-Object { (Get-NetAdapter -InterfaceDescription $_ -ErrorAction SilentlyContinue).Name } | Where-Object { $_ -in $Uplinks })
            if ($used) {
                Add-Problem "Adapter $($used -join ', ')" "dipakai switch '$($other.Name)'" "bebas untuk $Switch" "Hyper-V Manager > Virtual Switch Manager > hapus '$($other.Name)' (atau Remove-VMSwitch -Name '$($other.Name)'), lalu ulangi"
            }
        }
        if (-not $Problems.Count) { $createSwitch = $true; Write-Step "$Switch akan dibuat dari Uplink-1 + Uplink-2" }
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
$script:Step = 'membuat SET-vSwitch'
if ($createSwitch) {
    Write-Host '  Membuat SET-vSwitch (jaringan host putus sebentar)...' -ForegroundColor Gray
    New-VMSwitch -Name $Switch `
        -NetAdapterName $Uplinks `
        -EnableEmbeddedTeaming $true `
        -AllowManagementOS $true | Out-Null
    Write-Host "  $Switch dibuat." -ForegroundColor Green
}

$script:Step = 'load balancing Dynamic'
if ("$((Get-VMSwitchTeam -Name $Switch).LoadBalancingAlgorithm)" -ne 'Dynamic') {
    Set-VMSwitchTeam -Name $Switch -LoadBalancingAlgorithm Dynamic
    Write-Host '  Load balancing diatur ke Dynamic.' -ForegroundColor Green
} else { Write-Step 'load balancing sudah Dynamic' }

Get-VMSwitchTeam -Name $Switch | Format-List Name, NetAdapterInterfaceDescription, TeamingMode, LoadBalancingAlgorithm

$script:Step = 'nama dan IP host'
& "$PSScriptRoot\..\02-identity\00-Set-LabIP.ps1" `
    -NewName $NewName `
    -InterfaceAlias "vEthernet ($Switch)"
if ($LASTEXITCODE -eq 1) { exit 1 }   # 00-Set-LabIP menemukan masalah dan sudah menjelaskannya

Write-Host 'Selanjutnya: restart (jika nama diganti), lalu 02-identity\04-Join-Domain.ps1.' -ForegroundColor Yellow
