#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Langkah terakhir Golden Image: tandai .vhdx hasil sysprep sebagai read-only.

.DESCRIPTION
    Alur Golden Image:
      1. Buat VM referensi Gen 2, instal Windows Server 2022/2025 Evaluation (Desktop Experience).
      2. (Opsional, lab offline) Matikan real-time protection Defender agar tidak ada lonjakan RAM
         di node 3 GB saat Live Migration/failover.
      3. Di DALAM VM referensi, jalankan:
            C:\Windows\System32\Sysprep\sysprep.exe /generalize /oobe /shutdown
      4. Setelah VM mati, jalankan skrip ini di LAPTOP untuk menandai disk read-only.
      5. Hapus VM referensinya (disk tetap disimpan). Semua VM Windows dibuat sebagai
         differencing disk dari file ini (lihat 02-New-LabVMs.ps1).

    JANGAN pernah menyalakan VM lain langsung dari disk induk ini.

.NOTES
    Jalankan di: laptop (L0).
#>
param(
    [Parameter(Mandatory)]
    [string]$GoldenVhdPath   # contoh: D:\HyperV-Lab\Golden\WS2022-Golden.vhdx
)

if (-not (Test-Path $GoldenVhdPath)) { throw "File tidak ditemukan: $GoldenVhdPath" }

$file = Get-Item $GoldenVhdPath
$file.IsReadOnly = $true
Write-Host "Golden image ditandai read-only: $($file.FullName)" -ForegroundColor Green
