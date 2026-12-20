#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Menyiapkan satu host Hyper-V nested sampai siap dipakai: nama adapter, role Hyper-V, SET-vSwitch,
    IP dan nama host, join domain, lalu persiapan SCVMM. Jalankan lagi setelah setiap restart sampai
    skrip menulis "selesai".

.DESCRIPTION
    Setiap kali dijalankan, skrip memeriksa apa yang sudah ada lalu mengerjakan tahap berikutnya:
      1. Nama adapter + role Hyper-V (restart).
         Dari dalam VM kedua NIC hanya bernama "Ethernet" dan "Ethernet 2", dan urutannya tidak dijamin sama
         dengan di laptop. Laptop menyalakan "device naming" (00-Setup-Lab.ps1), jadi nama Hyper-V-nya
         (Uplink-1, Uplink-2) terbaca di properti lanjutan adapter; skrip mengganti nama adapter Windows
         sesuai nama itu. Tanpa ini, Uji 1 bisa memutus adapter yang tampilannya salah.
      2. SET-vSwitch dari Uplink-1 + Uplink-2, load balancing Dynamic (mode yang dipakai saat gladi; default
         SET bisa berbeda antar versi Windows Server), lalu nama dan IP host di vNIC SET lewat
         02-identity\00-Set-LabIP.ps1 (restart jika nama diganti).
         SET = teaming di dalam virtual switch Hyper-V; tidak ada GUI-nya, hanya PowerShell (atau SCVMM).
      3. Join domain vdc.lab lewat 02-identity\04-Join-Domain.ps1 (restart).
      4. Akun SCVMM jadi admin lokal lewat 06-scvmm\01-Hosts-Prepare-For-VMM.ps1. Lalu "selesai".
    Skrip ini memanggil skrip lain lewat path relatif: salin seluruh folder scripts ke VM.

    Di video (Scene 4.1) HV-NODE-01 dikerjakan manual dengan perintah yang sama:
        Get-NetAdapterAdvancedProperty -RegistryKeyword HyperVNetworkAdapterName | Format-Table Name, DisplayValue
        Rename-NetAdapter -Name 'Ethernet' -NewName 'Uplink-1'      # pasangkan setiap Name dengan DisplayValue-nya
        Install-WindowsFeature Hyper-V -IncludeManagementTools -Restart
        New-VMSwitch -Name 'SET-vSwitch' -NetAdapterName 'Uplink-1','Uplink-2' `
            -EnableEmbeddedTeaming $true -AllowManagementOS $true
        Get-VMSwitchTeam -Name 'SET-vSwitch'
    lalu skrip ini untuk IP, nama, dan Dynamic, dan join domain manual di sysdm.cpl.
    (Cara lama tanpa device naming: cocokkan MAC address di Hyper-V Manager laptop dengan Get-NetAdapter.)
    Menjalankan skrip ini setelah langkah manual aman: yang sudah ada dan sesuai dilewati.

    Pemeriksaan dulu di setiap tahap, tanpa mengubah apa pun: nama host cocok dengan -NewName; nested
    virtualization terlihat (sebelum role); tepat dua adapter dengan nama Hyper-V Uplink-1 dan Uplink-2;
    SET-vSwitch yang sudah ada (mis. diketik manual) harus SET dengan tepat Uplink-1 dan Uplink-2 dan vNIC
    host aktif; tidak ada switch lain yang memakai Uplink-1/2. Semua masalah ditampilkan sekaligus.

    Koneksi jaringan putus sebentar saat switch dibuat: jalankan dari konsol VM (VMConnect), bukan RDP.

.EXAMPLE
    .\01-Setup-HyperVHost.ps1 -NewName HV-NODE-02      # ulangi setelah setiap restart sampai "selesai"

.NOTES
    Video       : Scene 4.1 (Host & SET): manual di HV-NODE-01 (skrip hanya untuk IP, nama, Dynamic);
                  HV-NODE-02 dan HV-DRC-01 seluruhnya dengan skrip ini (time-lapse)
    Jalankan di : HV-NODE-01, HV-NODE-02, HV-DRC-01; PowerShell sebagai Administrator (konsol VMConnect)
    Sebelumnya  : OOBE selesai di VM ini; DC-01 dan DC-02 sudah jadi DC (README langkah 10)
    Sesudahnya  : node cluster: 04-storage; HV-DRC-01: siap ditambahkan ke SCVMM
    Pemulihan   : Rename-NetAdapter; Uninstall-WindowsFeature Hyper-V -Restart; Remove-VMSwitch -Name SET-vSwitch
                  (dari konsol VMConnect); keluar domain lewat sysdm.cpl > Change > Workgroup
#>
param(
    [Parameter(Mandatory)] [ValidateSet('HV-NODE-01', 'HV-NODE-02', 'HV-DRC-01')] [string]$NewName
)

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
function Stop-IfProblems {
    if (-not $script:Problems.Count) { Write-Host '  Semua pemeriksaan lulus.' -ForegroundColor Green; return }
    Write-Host ''
    $script:Problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki $($script:Problems.Count) masalah di atas, lalu jalankan skrip ini lagi." -ForegroundColor Yellow
    exit 1
}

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
function Get-PendingName { (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName').ComputerName }

$Switch  = 'SET-vSwitch'
$Uplinks = 'Uplink-1', 'Uplink-2'

# ================================================================= PEMERIKSAAN UMUM
Write-Host "Pemeriksaan awal ($NewName)..." -ForegroundColor Cyan
if (-not (Get-Command Install-WindowsFeature -ErrorAction SilentlyContinue)) {
    Add-Problem 'Sistem operasi' 'bukan Windows Server' 'Windows Server 2025' 'jalankan skrip ini di HV-NODE-01, HV-NODE-02, atau HV-DRC-01'
}
$cs = Get-CimInstance Win32_ComputerSystem
$active = $env:COMPUTERNAME
if ($active -ne $NewName -and (Get-PendingName) -ne $NewName -and -not ($active -like 'WIN-*' -and -not $cs.PartOfDomain)) {
    Add-Problem 'Nama komputer' $active "$NewName (atau nama bawaan WIN-...)" `
        "salah VM? Nama di -NewName harus nama host ini. Jika memang host ini: sysdm.cpl > Change > Computer name = $NewName > restart"
}
if ($cs.PartOfDomain -and $cs.Domain -ne 'vdc.lab') {
    Add-Problem 'Keanggotaan domain' $cs.Domain 'vdc.lab (atau workgroup)' 'keluarkan dari domain itu dulu (sysdm.cpl > Change > Workgroup), restart, lalu ulangi'
}
Stop-IfProblems

# ================================================================= TAHAP 1: NAMA ADAPTER + ROLE
$script:Step = 'tahap 1: nama adapter dan role'
$roleInstalled = (Get-WindowsFeature Hyper-V).Installed
$setExists = $roleInstalled -and [bool](Get-VMSwitch -Name $Switch -ErrorAction SilentlyContinue)
if ($roleInstalled) { Write-Step 'role Hyper-V sudah terpasang' }
else {
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    if (-not $cpu.VirtualizationFirmwareEnabled) {
        Add-Problem 'Nested virtualization' 'tidak terlihat dari dalam VM' 'aktif' `
            "di laptop (PowerShell Admin), VM harus mati: Set-VMProcessor -VMName $NewName -ExposeVirtualizationExtensions `$true; nyalakan lagi, lalu ulangi"
    }
}

$renames = @()
$physical = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)
if (@($physical | Where-Object Name -in $Uplinks).Count -eq 2) {
    Write-Step 'adapter sudah bernama Uplink-1 dan Uplink-2'
} elseif ($setExists) {
    Write-Step "$Switch sudah ada; nama adapter tidak diubah"
} else {
    if ($physical.Count -ne 2) {
        Add-Problem 'Jumlah adapter fisik' "$($physical.Count) ($(($physical.Name) -join ', '))" '2 (Uplink-1, Uplink-2)' `
            "di laptop: Get-VMNetworkAdapter -VMName $NewName harus menunjukkan Uplink-1 dan Uplink-2"
    }
    foreach ($a in $physical) {
        $hv = Get-HyperVAdapterName $a.Name
        if (-not $hv) {
            Add-Problem "Nama Hyper-V adapter '$($a.Name)'" '(tidak terbaca)' 'Uplink-1 atau Uplink-2' `
                "di laptop, VM mati: Set-VMNetworkAdapter -VMName $NewName -Name Uplink-1 -DeviceNaming On (dan Uplink-2); nyalakan lagi, lalu ulangi"
        } elseif ($hv -notin $Uplinks) {
            Add-Problem "Nama Hyper-V adapter '$($a.Name)'" $hv 'Uplink-1 atau Uplink-2' `
                "di laptop: Rename-VMNetworkAdapter -VMName $NewName -Name '$hv' -NewName 'Uplink-1' (atau Uplink-2)"
        } elseif ($a.Name -ne $hv) {
            $renames += [pscustomobject]@{ From = $a.Name; To = $hv }
            Write-Step "$($a.Name) -> $hv"
        }
    }
    $targets = @(@($renames | ForEach-Object To) + @($physical | Where-Object Name -in $Uplinks | ForEach-Object Name) | Where-Object { $_ })
    if ($targets.Count -ne @($targets | Sort-Object -Unique).Count) {
        Add-Problem 'Nama Hyper-V kedua adapter' ($targets -join ', ') 'Uplink-1 dan Uplink-2 (berbeda)' `
            "di laptop: Get-VMNetworkAdapter -VMName $NewName; beri nama berbeda dengan Rename-VMNetworkAdapter"
    }
}
Stop-IfProblems

foreach ($r in $renames) {
    Rename-NetAdapter -Name $r.From -NewName $r.To
    Write-Host "  $($r.From) diganti nama menjadi $($r.To)." -ForegroundColor Green
}
if (-not $roleInstalled) {
    Write-Host '  Menginstal role Hyper-V; server restart otomatis. Setelah itu jalankan skrip ini lagi.' -ForegroundColor Yellow
    Install-WindowsFeature Hyper-V -IncludeManagementTools -Restart | Out-Null
    exit 0
}

# ================================================================= TAHAP 2: SET-vSwitch, NAMA, IP
$script:Step = 'tahap 2: SET-vSwitch'
# Setelah restart role Hyper-V, layanan vmms bisa sudah jalan sebelum antarmuka WMI Hyper-V siap;
# New-VMSwitch lalu gagal ("could not access an expected WMI class"). Tunggu sampai WMI menjawab (maks. 10 menit).
$ready = $false
for ($i = 0; $i -lt 60 -and -not $ready; $i++) {
    try { Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemManagementService -ErrorAction Stop | Out-Null; $ready = $true }
    catch { if ($i -eq 0) { Write-Host '  Menunggu Hyper-V siap...' -ForegroundColor Yellow }; Start-Sleep 10 }
}
if (-not $ready) { Add-Problem 'Hyper-V (WMI)' 'belum siap setelah 10 menit' 'siap' 'restart host ini, lalu ulangi' }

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
                Add-Problem "Adapter $u" 'tidak ada' 'ada' 'nama adapter belum benar; lihat pesan tahap 1 di atas atau Rename-NetAdapter, lalu ulangi'
            }
        }
        # Uplink yang sudah dipakai switch lain (mis. dari wizard role di Server Manager) tidak bisa masuk SET.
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
Stop-IfProblems

if ($createSwitch) {
    Write-Host '  Membuat SET-vSwitch (jaringan host putus sebentar)...' -ForegroundColor Gray
    New-VMSwitch -Name $Switch -NetAdapterName $Uplinks -EnableEmbeddedTeaming $true -AllowManagementOS $true | Out-Null
    Write-Host "  $Switch dibuat." -ForegroundColor Green
}
$script:Step = 'tahap 2: load balancing Dynamic'
if ("$((Get-VMSwitchTeam -Name $Switch).LoadBalancingAlgorithm)" -ne 'Dynamic') {
    Set-VMSwitchTeam -Name $Switch -LoadBalancingAlgorithm Dynamic
    Write-Host '  Load balancing diatur ke Dynamic.' -ForegroundColor Green
} else { Write-Step 'load balancing sudah Dynamic' }

$script:Step = 'tahap 2: nama dan IP host'
$global:LASTEXITCODE = 0
& "$PSScriptRoot\..\02-identity\00-Set-LabIP.ps1" -NewName $NewName -InterfaceAlias "vEthernet ($Switch)"
if ($LASTEXITCODE -eq 1) { exit 1 }   # 00-Set-LabIP menemukan masalah dan sudah menjelaskannya
if ($env:COMPUTERNAME -ne (Get-PendingName)) {
    Write-Host "  Nama $NewName berlaku setelah restart. Restart sekarang; setelah itu jalankan skrip ini lagi." -ForegroundColor Yellow
    Restart-Computer -Force
    exit 0
}

# ================================================================= TAHAP 3: JOIN DOMAIN
$script:Step = 'tahap 3: join domain'
$wasMember = (Get-CimInstance Win32_ComputerSystem).PartOfDomain
if (-not $wasMember) {
    Write-Host '  Join domain vdc.lab (server restart otomatis; setelah itu jalankan skrip ini lagi)...' -ForegroundColor Cyan
}
$global:LASTEXITCODE = 0
& "$PSScriptRoot\..\02-identity\04-Join-Domain.ps1"
if ($LASTEXITCODE -eq 1) { exit 1 }
if (-not $wasMember) { exit 0 }   # baru saja bergabung: restart sedang berjalan

# ================================================================= TAHAP 4: PERSIAPAN SCVMM
$script:Step = 'tahap 4: persiapan SCVMM'
$global:LASTEXITCODE = 0
& "$PSScriptRoot\..\06-scvmm\01-Hosts-Prepare-For-VMM.ps1"
if ($LASTEXITCODE -eq 1) { exit 1 }

Get-VMSwitchTeam -Name $Switch | Format-List Name, NetAdapterInterfaceDescription, TeamingMode, LoadBalancingAlgorithm
$next = if ($NewName -eq 'HV-DRC-01') { 'HV-DRC-01 siap ditambahkan ke SCVMM (Scene 6.1).' } else { 'Selanjutnya: 04-storage (README langkah 12-13).' }
Write-Host "`n$NewName selesai. $next" -ForegroundColor Green
