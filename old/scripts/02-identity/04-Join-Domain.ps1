#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Menggabungkan server lab ke domain vdc.lab, lalu restart.

.DESCRIPTION
    Untuk HV-NODE-01, HV-NODE-02, HV-DRC-01, dan SCVMM-01. (DC-02 bergabung lewat promosi, bukan skrip ini.)

    Pemeriksaan dulu, tanpa mengubah apa pun: nama sudah nama lab (bukan WIN-..., tanpa restart tertunda),
    IP lab sudah terpasang, DNS pertama menunjuk ke DC lab, dan vdc.lab bisa di-resolve.
    Sudah anggota vdc.lab -> tidak ada yang dikerjakan; anggota domain lain -> berhenti.
    Semua masalah ditampilkan sekaligus.

    Cara manual seperti di video (Scene 4.1, HV-NODE-01): sysdm.cpl > Change > Member of: Domain = vdc.lab >
    kredensial VDC\Administrator > restart.

.NOTES
    Video       : Scene 4.1 (HV-NODE-01 manual; host lain lewat 01-Setup-HyperVHost.ps1) dan 6.1 (SCVMM-01)
    Jalankan di : HV-NODE-01, HV-NODE-02, HV-DRC-01, SCVMM-01; PowerShell sebagai Administrator
    Sebelumnya  : host Hyper-V: dipanggil oleh 03-hyperv-hosts\01-Setup-HyperVHost.ps1; SCVMM-01: 00-Set-LabIP.ps1 -NewName SCVMM-01 lalu restart
    Sesudahnya  : host Hyper-V: 01-Setup-HyperVHost.ps1 lagi (persiapan SCVMM); SCVMM-01: instalasi SCVMM
    Pemulihan   : keluar dari domain lewat sysdm.cpl > Change > Workgroup
#>

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 11 (host Hyper-V) atau baris SCVMM-01. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi.' -ForegroundColor Yellow
    break
}
$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}

# Server yang bergabung lewat skrip ini, IP-nya, dan DC lab yang boleh jadi DNS pertama.
$Members = @{
    'HV-NODE-01' = '10.10.10.21'; 'HV-NODE-02' = '10.10.10.22'
    'HV-DRC-01'  = '10.20.20.21'; 'SCVMM-01'   = '10.20.20.40'
}
$LabDcs = '10.10.10.10', '10.20.20.10'

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
$cs = Get-CimInstance Win32_ComputerSystem
if ($cs.PartOfDomain -and $cs.Domain -eq 'vdc.lab') {
    Write-Host "  $env:COMPUTERNAME sudah anggota vdc.lab. Tidak ada yang perlu dikerjakan." -ForegroundColor Green
    exit 0
}
if ($cs.PartOfDomain) {
    Add-Problem 'Keanggotaan domain' $cs.Domain 'vdc.lab' 'keluarkan dari domain itu dulu (sysdm.cpl > Change > Workgroup), restart, lalu ulangi'
}

$name = $env:COMPUTERNAME
$pending = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName').ComputerName
if ($pending -ne $name) {
    Add-Problem 'Nama komputer' "$name (nama baru $pending menunggu restart)" $pending 'restart dulu (Restart-Computer), lalu ulangi'
} elseif (-not $Members.ContainsKey($name)) {
    $fix = if ($name -like 'WIN-*') { 'beri nama dulu: host Hyper-V lewat 01-Setup-HyperVHost.ps1, SCVMM-01 lewat 00-Set-LabIP.ps1 -NewName SCVMM-01; restart, lalu ulangi' }
           elseif ($name -like 'DC-0*') { 'DC tidak bergabung lewat skrip ini: DC-02 lewat 03-DC02-Add-DomainController.ps1' }
           else { 'periksa ejaan: sysdm.cpl > Change > Computer name, restart, lalu ulangi' }
    Add-Problem 'Nama komputer' $name "salah satu dari: $(($Members.Keys | Sort-Object) -join ', ')" $fix
} else {
    $ip = Get-NetIPAddress -AddressFamily IPv4 -IPAddress $Members[$name] -ErrorAction SilentlyContinue
    if (-not $ip) {
        $have = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notin '127.0.0.1' -and $_.IPAddress -notlike '169.254.*' }).IPAddress -join ', '
        $fix = if ($name -like 'HV-*') { 'jalankan 01-Setup-HyperVHost.ps1 (memasang IP di vNIC SET), lalu ulangi' } else { "jalankan 00-Set-LabIP.ps1 -NewName $name, lalu ulangi" }
        Add-Problem "IP $name" $(if ($have) { $have } else { '(belum ada)' }) $Members[$name] $fix
    } else {
        $dns = @((Get-DnsClientServerAddress -InterfaceIndex $ip.InterfaceIndex -AddressFamily IPv4).ServerAddresses)
        if ($dns[0] -notin $LabDcs) {
            Add-Problem "DNS di $($ip.InterfaceAlias)" ($dns -join ', ') "DC lab di urutan pertama ($($LabDcs -join ' atau '))" "jalankan lagi skrip yang memasang IP ($(if ($name -like 'HV-*') { '01-Setup-HyperVHost.ps1' } else { "00-Set-LabIP.ps1 -NewName $name" })), atau ncpa.cpl > IPv4 > DNS"
        } else {
            try { Resolve-DnsName -Name 'vdc.lab' -Type SOA -DnsOnly -ErrorAction Stop | Out-Null }
            catch { Add-Problem 'Resolusi nama vdc.lab' 'gagal' "berhasil lewat DNS $($dns[0])" 'cek DC menyala dan RTR-01 meneruskan paket; uji: ping 10.10.10.10' }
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
$script:Step = 'join domain vdc.lab'
$cred = Get-Credential -Message 'Akun Domain Admin (VDC\Administrator)' -UserName 'VDC\Administrator'
Add-Computer -DomainName 'vdc.lab' -Credential $cred
Write-Host "  $name bergabung ke vdc.lab. Restart..." -ForegroundColor Green
Restart-Computer -Force
