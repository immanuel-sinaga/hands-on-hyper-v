#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Membatasi "max server memory" SQL Server di SCVMM-01 agar SQL tidak memakan RAM layanan SCVMM.

.DESCRIPTION
    SQL Server secara default mengambil RAM sebanyak yang tersedia. Di SCVMM-01 (maks. 8 GB di laptop 32 GB)
    itu bisa membuat layanan VMM kehabisan RAM. Perintah yang sama, untuk diketik/ditempel langsung:
        sqlcmd -S localhost -E -Q "EXEC sp_configure 'show advanced options',1; RECONFIGURE; EXEC sp_configure 'max server memory (MB)',2048; RECONFIGURE;"

    Pemeriksaan dulu: sqlcmd tersedia dan layanan SQL Server (MSSQLSERVER) berjalan. Nilai yang sudah sama dilewati.

.EXAMPLE
    .\SQL-MaxMemory.ps1              # laptop 32 GB -> 2048 MB
    .\SQL-MaxMemory.ps1 -MaxMB 4096  # laptop 64 GB

.NOTES
    Video       : Scene 6.1 (SCVMM), satu kalimat
    Jalankan di : SCVMM-01, setelah SQL Server 2022 terinstal (instance default MSSQLSERVER)
    Sebelumnya  : instalasi SQL Server 2022
    Sesudahnya  : instalasi SCVMM 2025 (lihat catatan di header old/scripts/06-scvmm/01-Hosts-Prepare-For-VMM.ps1)
    Dipakai oleh: Build-Lab.ps1 (disalin ke disk media sebagai 01-SQL-MaxMemory.ps1 dan dijalankan di SCVMM-01).
    Kembaran   : di jalur tutorial ini satu baris perintah sqlcmd (header old/scripts/06-scvmm/01-Hosts-Prepare-For-VMM.ps1).
#>
param(
    [ValidateSet(2048, 4096)] [int]$MaxMB = 2048,
    [string]$Instance = 'localhost'
)

$ErrorActionPreference = 'Stop'
$problems = @()
if (-not (Get-Command sqlcmd -ErrorAction SilentlyContinue)) {
    $problems += "[GAGAL] sqlcmd: ditemukan 'tidak ada', seharusnya 'terpasang bersama SQL Server 2022'.`n        Perbaiki: selesaikan instalasi SQL Server 2022 (instance default), buka PowerShell baru, lalu ulangi"
}
$svc = Get-Service -Name MSSQLSERVER -ErrorAction SilentlyContinue
if (-not $svc -or $svc.Status -ne 'Running') {
    $problems += "[GAGAL] Layanan SQL Server (MSSQLSERVER): ditemukan '$(if ($svc) { $svc.Status } else { 'tidak ada' })', seharusnya 'Running'.`n        Perbaiki: Start-Service MSSQLSERVER, atau instal SQL Server 2022 sebagai instance default"
}
if ($problems) {
    $problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki masalah di atas, lalu jalankan skrip ini lagi." -ForegroundColor Yellow
    exit 1
}

$current = ((sqlcmd -S $Instance -E -h -1 -W -Q "SET NOCOUNT ON; SELECT CAST(value_in_use AS int) FROM sys.configurations WHERE name = 'max server memory (MB)'") -join '').Trim()
if ($current -eq "$MaxMB") {
    Write-Host "  max server memory sudah $MaxMB MB, dilewati." -ForegroundColor Green
    exit 0
}

$query = @"
EXEC sp_configure 'show advanced options', 1; RECONFIGURE;
EXEC sp_configure 'max server memory (MB)', $MaxMB; RECONFIGURE;
EXEC sp_configure 'max server memory (MB)';
"@
sqlcmd -S $Instance -E -Q $query
if ($LASTEXITCODE -ne 0) { throw "sqlcmd gagal (kode $LASTEXITCODE). Lihat pesan di atas." }
Write-Host "  max server memory diatur: $current -> $MaxMB MB." -ForegroundColor Green
