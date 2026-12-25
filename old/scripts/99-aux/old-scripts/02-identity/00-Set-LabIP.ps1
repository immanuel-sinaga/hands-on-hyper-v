#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Memberi nama komputer, IP statis, gateway, dan DNS sesuai rencana lab. Cukup sebutkan namanya.

.DESCRIPTION
    Semua nilai jaringan diambil dari rencana lab di bawah ($Plan), jadi IP tidak perlu (dan tidak bisa)
    diketik salah. Contoh: -NewName DC-02 -> 10.20.20.10/24, gateway 10.20.20.1, DNS 10.10.10.10.

    DNS mengikuti tahap lab:
      - DC-01 sebelum forest dibuat  : 127.0.0.1 (dirinya sendiri; layanan DNS belum ada).
      - DC-02 sebelum dipromosikan   : 10.10.10.10 (DC-01), agar bisa menemukan domain vdc.lab.
      - DC yang sudah jadi DC        : IP-nya sendiri dulu, lalu DC situs lain.
        Jalankan skrip ini lagi di DC-01 dan DC-02 setelah DC-02 dipromosikan: DNS diubah ke urutan akhir.
      - Server lain                  : DC situs sendiri dulu, lalu DC situs lain.

    Pemeriksaan dulu, tanpa mengubah apa pun:
      - Nama : sama -> dilewati; nama bawaan WIN-... -> diganti; nama lain -> berhenti.
      - IP   : belum ada (DHCP/169.254.x.x) -> dipasang; sama -> dilewati; beda -> berhenti.
      - Gateway dan DNS: sama -> dilewati; belum ada atau nilai tahap sebelumnya -> diatur; lain -> berhenti.
    Jika berhenti, semua masalah ditampilkan sekaligus beserta cara memperbaikinya.
    Skrip tidak pernah menimpa nilai yang diketik orang.

    Host Hyper-V (HV-NODE-01, HV-NODE-02, HV-DRC-01): IP dipasang di vNIC SET, bukan di adapter fisik.
    Skrip ini dipanggil oleh old-scripts/03-hyperv-hosts/01-Setup-HyperVHost.ps1; tidak perlu dijalankan sendiri.

    Cara manual seperti di video (Scene 3.1, DC-01):
      ncpa.cpl > adapter > Properties > IPv4: 10.10.10.10 / 255.255.255.0, gateway 10.10.10.1, DNS 127.0.0.1;
      sysdm.cpl > Change > Computer name: DC-01 > restart.

.EXAMPLE
    .\00-Set-LabIP.ps1 -NewName DC-01      # di DC-01, sebelum forest
.EXAMPLE
    .\00-Set-LabIP.ps1 -NewName DC-02      # di DC-02, sebelum promosi
.EXAMPLE
    .\00-Set-LabIP.ps1 -NewName SCVMM-01   # di SCVMM-01

.NOTES
    Video       : Scene 3.1 (IP & nama); DC-02 dan SCVMM-01 memakai skrip ini
    Jalankan di : VM yang dikonfigurasi, PowerShell sebagai Administrator (lewat konsol VMConnect)
    Sebelumnya  : OOBE selesai (password Administrator); RTR-01 siap
    Sesudahnya  : restart jika nama diganti; DC-01 -> 01-DC01-New-Forest.ps1, DC-02 -> 03-DC02-Add-DomainController.ps1,
                  SCVMM-01 -> 04-Join-Domain.ps1
    Pemulihan   : nilai lama ditampilkan sebelum diubah; ubah kembali lewat ncpa.cpl jika perlu
#>
param(
    [Parameter(Mandatory)] [string]$NewName,
    [string]$InterfaceAlias      # hanya untuk host Hyper-V: 'vEthernet (SET-vSwitch)' (diisi oleh skrip SET)
)

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 6, 9, 10, 11 (IP & nama). Setelah penyebabnya diperbaiki, jalankan skrip ini lagi;' -ForegroundColor Yellow
    Write-Host '        yang sudah sesuai akan dilewati.' -ForegroundColor Yellow
    break
}

$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }

# ---------------------------------------------------------------- rencana lab (satu-satunya salinan rencana IP di repo)
# DnsEarly = DNS sebelum mesin ini jadi DC (hanya DC-01/DC-02). Dns = DNS akhir.
$Plan = @{
    'DC-01'      = @{ IP='10.10.10.10'; Gw='10.10.10.1'; DnsEarly=@('127.0.0.1');   Dns=@('10.10.10.10', '10.20.20.10') }
    'HV-NODE-01' = @{ IP='10.10.10.21'; Gw='10.10.10.1'; Dns=@('10.10.10.10', '10.20.20.10'); SetHost=$true }
    'HV-NODE-02' = @{ IP='10.10.10.22'; Gw='10.10.10.1'; Dns=@('10.10.10.10', '10.20.20.10'); SetHost=$true }
    'DC-02'      = @{ IP='10.20.20.10'; Gw='10.20.20.1'; DnsEarly=@('10.10.10.10'); Dns=@('10.20.20.10', '10.10.10.10') }
    'HV-DRC-01'  = @{ IP='10.20.20.21'; Gw='10.20.20.1'; Dns=@('10.20.20.10', '10.10.10.10'); SetHost=$true }
    'SCVMM-01'   = @{ IP='10.20.20.40'; Gw='10.20.20.1'; Dns=@('10.20.20.10', '10.10.10.10') }
}
$SetAlias = 'vEthernet (SET-vSwitch)'

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan

if (-not $Plan.ContainsKey($NewName)) {
    Add-Problem 'Nama yang diminta (-NewName)' $NewName ("salah satu dari: " + (($Plan.Keys | Sort-Object) -join ', ')) `
        'periksa ejaan, lalu jalankan lagi, mis. .\00-Set-LabIP.ps1 -NewName DC-02'
} else {
    $p = $Plan[$NewName]
    $cs = Get-CimInstance Win32_ComputerSystem
    $isDC = $cs.DomainRole -ge 4
    $wantDns = if ($p.DnsEarly -and -not $isDC) { $p.DnsEarly } else { $p.Dns }
    $otherDns = if ($p.DnsEarly) { if ($isDC) { $p.DnsEarly } else { $p.Dns } } else { $null }

    # --- adapter
    if ($p.SetHost -and $InterfaceAlias -ne $SetAlias) {
        Add-Problem "Adapter untuk $NewName" $(if ($InterfaceAlias) { $InterfaceAlias } else { '(tidak disebut)' }) $SetAlias `
            'host Hyper-V mendapat IP di vNIC SET: jalankan old-scripts/03-hyperv-hosts/01-Setup-HyperVHost.ps1 (skrip itu memanggil skrip ini)'
    }
    $adapter = $null
    if ($InterfaceAlias) {
        $adapter = Get-NetAdapter -Name $InterfaceAlias -ErrorAction SilentlyContinue
        if (-not $adapter) {
            Add-Problem 'Adapter' '(tidak ada)' $InterfaceAlias 'periksa nama adapter dengan Get-NetAdapter'
        }
    } elseif (-not $p.SetHost) {
        $up = @(Get-NetAdapter | Where-Object Status -eq 'Up')
        if ($up.Count -eq 1) { $adapter = $up[0] }
        else {
            Add-Problem 'Adapter jaringan aktif' "$($up.Count) adapter ($(($up.Name) -join ', '))" '1 adapter' `
                "VM $NewName seharusnya punya 1 NIC: cek di laptop Get-VMNetworkAdapter -VMName $NewName, atau beri -InterfaceAlias <nama>"
        }
    }

    # --- nama komputer
    $active  = $env:COMPUTERNAME
    $pending = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName').ComputerName
    $renameNeeded = $false
    if ($active -eq $NewName) {
        Write-Step "nama: $NewName (sudah sesuai)"
    } elseif ($pending -eq $NewName) {
        Write-Step "nama: $NewName menunggu restart"
    } elseif ($active -like 'WIN-*' -and -not $cs.PartOfDomain) {
        $renameNeeded = $true
        Write-Step "nama: $active -> $NewName"
    } else {
        Add-Problem 'Nama komputer' $active $NewName `
            "jika ini memang ${NewName}: sysdm.cpl > Change > Computer name = $NewName > restart; jika bukan, jalankan skrip ini di VM yang benar"
    }

    # --- IP, gateway, DNS
    $ipDo = $false; $gwDo = $false; $dnsDo = $false
    if ($adapter) {
        $ifIndex = $adapter.ifIndex
        $ips = @(Get-NetIPAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '169.254.*' })
        $mine = $ips | Where-Object IPAddress -eq $p.IP | Select-Object -First 1
        if ($mine) {
            if ($mine.PrefixLength -ne 24) {
                Add-Problem "Subnet mask $($p.IP)" "/$($mine.PrefixLength)" '/24 (255.255.255.0)' "ncpa.cpl > $($adapter.Name) > IPv4 > Subnet mask = 255.255.255.0"
            } else { Write-Step "IP: $($p.IP)/24 (sudah sesuai)" }
        } elseif ($ips) {
            Add-Problem "IP di $($adapter.Name)" (($ips.IPAddress) -join ', ') "$($p.IP)/24" `
                "ncpa.cpl > $($adapter.Name) > IPv4 > IP address = $($p.IP), atau pilih 'Obtain automatically' lalu jalankan skrip ini lagi"
        } else { $ipDo = $true; Write-Step "IP: (belum ada) -> $($p.IP)/24" }

        $gws = @(Get-NetRoute -InterfaceIndex $ifIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | ForEach-Object NextHop)
        if ($gws -contains $p.Gw -and $gws.Count -eq 1) { Write-Step "gateway: $($p.Gw) (sudah sesuai)" }
        elseif (-not $gws -or $ipDo) { $gwDo = $true; Write-Step "gateway: (belum ada) -> $($p.Gw)" }
        else {
            Add-Problem "Gateway di $($adapter.Name)" ($gws -join ', ') $p.Gw "ncpa.cpl > $($adapter.Name) > IPv4 > Default gateway = $($p.Gw)"
        }

        $dns = @((Get-DnsClientServerAddress -InterfaceIndex $ifIndex -AddressFamily IPv4).ServerAddresses)
        if (($dns -join ',') -eq ($wantDns -join ',')) { Write-Step "DNS: $($wantDns -join ', ') (sudah sesuai)" }
        elseif (-not $dns -or $ipDo -or ($otherDns -and ($dns -join ',') -eq ($otherDns -join ','))) {
            $dnsDo = $true; Write-Step "DNS: $(if ($dns) { $dns -join ', ' } else { '(belum ada)' }) -> $($wantDns -join ', ')"
        } else {
            Add-Problem "DNS di $($adapter.Name)" ($dns -join ', ') ($wantDns -join ', ') `
                "ncpa.cpl > $($adapter.Name) > IPv4 > DNS server = $($wantDns -join ', ') (urutan penting)"
        }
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
$script:Step = 'IP, gateway, DNS'
if ($ipDo -or $gwDo) {
    if ($ipDo) {
        Set-NetIPInterface -InterfaceIndex $ifIndex -Dhcp Disabled
        # Hanya alamat otomatis (169.254.x.x) dan rute tanpa IP yang ada di sini: IP yang diketik orang sudah dicek di atas.
        Get-NetIPAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false
        Get-NetRoute -InterfaceIndex $ifIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false
        New-NetIPAddress -InterfaceIndex $ifIndex -IPAddress $p.IP -PrefixLength 24 -DefaultGateway $p.Gw | Out-Null
    } else {
        New-NetRoute -InterfaceIndex $ifIndex -DestinationPrefix '0.0.0.0/0' -NextHop $p.Gw | Out-Null
    }
    Write-Host "  IP $($p.IP)/24, gateway $($p.Gw) dipasang di $($adapter.Name)." -ForegroundColor Green
}
if ($dnsDo) {
    Set-DnsClientServerAddress -InterfaceIndex $ifIndex -ServerAddresses $wantDns
    Write-Host "  DNS diatur: $($wantDns -join ', ')." -ForegroundColor Green
}

$script:Step = 'ganti nama'
if ($renameNeeded) {
    Rename-Computer -NewName $NewName -Force
    Write-Host "  Nama diganti ke $NewName. RESTART diperlukan: Restart-Computer" -ForegroundColor Yellow
} elseif ($pending -eq $NewName -and $active -ne $NewName) {
    Write-Host "  Nama $NewName menunggu restart: Restart-Computer" -ForegroundColor Yellow
}
if (-not ($ipDo -or $gwDo -or $dnsDo -or $renameNeeded)) { Write-Host '  Tidak ada yang perlu diubah.' -ForegroundColor Green }
