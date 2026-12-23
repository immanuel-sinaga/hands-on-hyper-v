#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membuat forest baru vdc.lab di DC-01 (AD DS + DNS).

.DESCRIPTION
    Kenapa AD dulu: cluster dan SCVMM memakai Kerberos untuk autentikasi dan DNS untuk saling menemukan.
    Kenapa vdc.lab, bukan .local: akhiran .local dipakai mDNS dan bisa mengacaukan resolusi nama.

    Pemeriksaan dulu, tanpa mengubah apa pun: nama DC-01 (tanpa restart tertunda), IP 10.10.10.10,
    DNS 127.0.0.1, belum jadi anggota domain. Jika forest vdc.lab sudah ada di DC-01 (mis. dibuat manual
    seperti di video), skrip berhenti dengan pesan "sudah ada". Semua masalah ditampilkan sekaligus.

    Password DSRM diminta saat dijalankan; tidak pernah disimpan. Server restart otomatis setelah promosi.

    Cara manual seperti di video (Scene 3.2): Server Manager > Add roles > Active Directory Domain Services;
    lalu bendera kuning > Promote this server > Add a new forest: vdc.lab; NetBIOS VDC; isi password DSRM.

.NOTES
    Video       : Scene 3.2 (Forest)
    Jalankan di : DC-01, PowerShell sebagai Administrator
    Sebelumnya  : 00-Set-LabIP.ps1 -NewName DC-01 lalu restart (atau manual seperti di video)
    Sesudahnya  : login sebagai VDC\Administrator; 02-DC01-Sites-And-Accounts.ps1;
                  lalu 00-Set-LabIP.ps1 -NewName DC-01 lagi (DNS ke urutan akhir)
    Pemulihan   : promosi tidak dibatalkan otomatis; jika gagal di tengah, lihat pesan Windows lalu ulangi
#>

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 7. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi.' -ForegroundColor Yellow
    break
}
$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
$cs = Get-CimInstance Win32_ComputerSystem
if ($cs.DomainRole -ge 4 -and $cs.Domain -eq 'vdc.lab') {
    Write-Host '  Forest vdc.lab sudah ada dan DC-01 sudah domain controller. Tidak ada yang perlu dikerjakan.' -ForegroundColor Green
    Write-Host '  Lanjut: 02-DC01-Sites-And-Accounts.ps1' -ForegroundColor Yellow
    exit 0
}

$pending = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName').ComputerName
if ($env:COMPUTERNAME -ne 'DC-01') {
    if ($pending -eq 'DC-01') {
        Add-Problem 'Nama komputer' "$env:COMPUTERNAME (DC-01 menunggu restart)" 'DC-01' 'restart dulu: Restart-Computer'
    } else {
        Add-Problem 'Nama komputer' $env:COMPUTERNAME 'DC-01' 'jalankan 00-Set-LabIP.ps1 -NewName DC-01 (atau sysdm.cpl > Change), restart, lalu ulangi'
    }
}
if ($cs.PartOfDomain) {
    Add-Problem 'Keanggotaan domain' $cs.Domain '(belum anggota domain)' 'forest dibuat di server yang belum bergabung ke domain mana pun; keluarkan dari domain itu dulu (sysdm.cpl > Change > Workgroup)'
}
$ip = Get-NetIPAddress -AddressFamily IPv4 -IPAddress '10.10.10.10' -ErrorAction SilentlyContinue
if (-not $ip) {
    $have = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -ne '127.0.0.1' }).IPAddress -join ', '
    Add-Problem 'IP DC-01' $have '10.10.10.10' 'jalankan 00-Set-LabIP.ps1 -NewName DC-01 (atau ncpa.cpl), lalu ulangi'
} else {
    $dns = @((Get-DnsClientServerAddress -InterfaceIndex $ip.InterfaceIndex -AddressFamily IPv4).ServerAddresses)
    if ($dns[0] -notin '127.0.0.1', '10.10.10.10') {
        Add-Problem 'DNS DC-01' ($dns -join ', ') '127.0.0.1' "ncpa.cpl > $($ip.InterfaceAlias) > IPv4 > Preferred DNS = 127.0.0.1 (atau jalankan 00-Set-LabIP.ps1 -NewName DC-01)"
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
$script:Step = 'instal role AD DS + DNS'
if ((Get-WindowsFeature AD-Domain-Services).Installed -and (Get-WindowsFeature DNS).Installed) {
    Write-Host '  > role AD DS + DNS sudah terpasang, dilewati.' -ForegroundColor Gray
} else {
    Install-WindowsFeature AD-Domain-Services, DNS -IncludeManagementTools | Out-Null
    Write-Host '  role AD DS + DNS terpasang.' -ForegroundColor Green
}

$script:Step = 'promosi forest vdc.lab'
$dsrm = Read-Host -AsSecureString 'Password DSRM (Safe Mode)'
Install-ADDSForest `
    -DomainName 'vdc.lab' `
    -DomainNetbiosName 'VDC' `
    -InstallDns `
    -SafeModeAdministratorPassword $dsrm `
    -Force
