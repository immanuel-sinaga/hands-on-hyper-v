#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Menyiapkan host Hyper-V untuk SCVMM: akun VMM jadi admin lokal, Server Manager tidak dibuka saat logon.

.DESCRIPTION
    Kenapa: SCVMM mengelola host lewat Run As account RA-vmm-host (= VDC\svc-vmmhost). Akun itu harus sudah
    admin lokal di setiap host sebelum host ditambahkan ke VMM, karena VMM memasang agennya lewat akun itu.
    VDC\svc-vmm (akun layanan VMM) juga dijadikan admin, seperti konfigurasi yang sudah diuji.
    Server Manager dimatikan saat logon untuk menghemat RAM di node 3 GB; kelola server dari SCVMM-01 atau DC-01.

    Grup Administrators dicari lewat SID bawaannya (S-1-5-32-544), jadi skrip juga jalan di Windows non-Inggris.

    Pemeriksaan dulu, tanpa mengubah apa pun: dijalankan di host Hyper-V lab, anggota vdc.lab, dan kedua akun
    ada di domain. Yang sudah sesuai dilewati. Semua masalah ditampilkan sekaligus.

    ---------------------------------------------------------------------------------------------------
    Catatan instalasi SCVMM (manual, Scene 6.1; urutan di SCVMM-01, 10.20.20.40):
      1. 00-Set-LabIP.ps1 -NewName SCVMM-01, restart, 04-Join-Domain.ps1; lalu (PowerShell sebagai VDC\Administrator):
           Add-LocalGroupMember -SID S-1-5-32-544 -Member 'VDC\svc-vmm'
      2. Windows ADK 10.1.26100.x + WinPE add-on dengan versi yang sama (bukan 10.1.28000: tidak mendukung
         Windows Server 2025), fitur Deployment Tools + Windows Preinstallation Environment.
      3. SQL Server 2022 (instance default), lalu batasi memorinya. SQL secara default mengambil RAM sebanyak
         yang tersedia dan bisa membuat layanan VMM kehabisan RAM:
           sqlcmd -S localhost -E -Q "EXEC sp_configure 'show advanced options',1; RECONFIGURE; EXEC sp_configure 'max server memory (MB)',2048; RECONFIGURE;"
         (4096 untuk laptop 64 GB)
      4. SCVMM 2025 Evaluation: akun layanan VDC\svc-vmm; Distributed Key Management CN=VMMDKM,DC=vdc,DC=lab
         (dibuat oleh 02-DC01-Sites-And-Accounts.ps1). Peringatan prasyarat kuning "16 GB RAM" boleh dilewati
         jika RAM VM 8 GB.
         Kenapa VMM 2025: semua VM memakai Windows Server 2025; VMM 2022 tidak mendukung Windows Server 2025
         sebagai host maupun server VMM.
      5. Konsol VMM: Settings > Security > Run As Accounts > buat RA-vmm-host dengan VDC\svc-vmmhost; lalu
         tambahkan CLU-SITEA (host group Site-A) dan HV-DRC-01 (host group Site-B) dengan Run As itu.
         JANGAN memakai VDC\svc-vmm untuk host: VMM menolak akun layanannya sendiri (Error ID 10421).
      6. Peringatan overcommit di node 3 GB: turunkan Host Memory Reserve di properti Host Group.
      MPIO: daftar perangkat yang ditulis VMM saat host ditambahkan sudah diisi lebih dulu oleh
      04-storage\02-Node-iSCSI-Initiator.ps1, jadi menambahkan CLU-SITEA tidak memutus jalur iSCSI.
    ---------------------------------------------------------------------------------------------------

.NOTES
    Video       : Scene 4.1 (time-lapse bersama skrip host lainnya) dan 6.1 (SCVMM): satu kalimat:
                  "akun VMM harus admin di setiap host, skrip sudah mengaturnya"
    Jalankan di : HV-NODE-01, HV-NODE-02, HV-DRC-01; dipanggil otomatis oleh 03-hyperv-hosts\01-Setup-HyperVHost.ps1
                  (tahap terakhir), bisa juga dijalankan sendiri
    Sebelumnya  : join domain (restart); 02-DC01-Sites-And-Accounts.ps1 di DC-01 (membuat kedua akun)
    Sesudahnya  : 04-storage (node cluster) atau, untuk HV-DRC-01, langsung siap ditambahkan ke SCVMM
    Pemulihan   : Remove-LocalGroupMember -SID S-1-5-32-544 -Member 'VDC\svc-vmmhost' (dan svc-vmm);
                  Enable-ScheduledTask -TaskName ServerManager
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

$Hosts    = 'HV-NODE-01', 'HV-NODE-02', 'HV-DRC-01'
$Accounts = 'VDC\svc-vmmhost', 'VDC\svc-vmm'
$AdminSid = 'S-1-5-32-544'   # grup Administrators bawaan, nama apa pun bahasanya

# SID anggota grup Administrators. Get-LocalGroupMember bisa gagal jika grup memuat SID yatim;
# cadangannya lewat ADSI.
function Get-AdminMemberSids {
    try { @(Get-LocalGroupMember -SID $AdminSid | ForEach-Object { "$($_.SID)" }) }
    catch {
        $name = (Get-LocalGroup -SID $AdminSid).Name
        @(([ADSI]"WinNT://./$name,group").psbase.Invoke('Members') | ForEach-Object {
            $bytes = $_.GetType().InvokeMember('objectSid', 'GetProperty', $null, $_, $null)
            "$([System.Security.Principal.SecurityIdentifier]::new($bytes, 0))"
        })
    }
}

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
if ($env:COMPUTERNAME -notin $Hosts) {
    Add-Problem 'Mesin' $env:COMPUTERNAME ($Hosts -join ', ') 'jalankan skrip ini di ketiga host Hyper-V (SCVMM-01 diatur manual, lihat catatan di header)'
}
$cs = Get-CimInstance Win32_ComputerSystem
if (-not $cs.PartOfDomain -or $cs.Domain -ne 'vdc.lab') {
    Add-Problem 'Keanggotaan domain' $(if ($cs.PartOfDomain) { $cs.Domain } else { 'WORKGROUP' }) 'vdc.lab' 'jalankan 03-hyperv-hosts\01-Setup-HyperVHost.ps1 sampai tahap join domain'
}
$sids = @{}
if (-not $Problems.Count) {
    foreach ($a in $Accounts) {
        try { $sids[$a] = "$(([System.Security.Principal.NTAccount]$a).Translate([System.Security.Principal.SecurityIdentifier]))" }
        catch {
            Add-Problem "Akun $a" 'tidak ditemukan di domain' 'ada' 'di DC-01: jalankan 02-DC01-Sites-And-Accounts.ps1 (atau buat akun itu di ADUC), lalu ulangi'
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
$script:Step = 'admin lokal'
$members = Get-AdminMemberSids
foreach ($a in $Accounts) {
    if ($sids[$a] -in $members) { Write-Step "$a sudah admin lokal"; continue }
    Add-LocalGroupMember -SID $AdminSid -Member $a
    Write-Host "  $a dijadikan admin lokal." -ForegroundColor Green
}

$script:Step = 'Server Manager saat logon'
$task = Get-ScheduledTask -TaskName 'ServerManager' -ErrorAction SilentlyContinue
if (-not $task) { Write-Step 'task ServerManager tidak ada, dilewati' }
elseif ("$($task.State)" -eq 'Disabled') { Write-Step 'Server Manager sudah tidak dibuka saat logon' }
else { $task | Disable-ScheduledTask | Out-Null; Write-Host '  Server Manager tidak lagi dibuka saat logon.' -ForegroundColor Green }

Write-Host "`n$env:COMPUTERNAME siap dikelola SCVMM (Run As RA-vmm-host = VDC\svc-vmmhost)." -ForegroundColor Green
