#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Menyiapkan folder media dalam satu langkah: memeriksa 6 unduhan, mengunduh layout offline ADK + WinPE,
    mengekstrak SCVMM, lalu memeriksa hasilnya.

.DESCRIPTION
    Jalankan dari folder media (folder berisi unduhan). Script ini berdiri sendiri: tidak memanggil script lain.

    Isi folder media yang diunduh sendiri (nama file boleh berbeda kecuali yang disebut):
      - ISO Windows Server 2025 Evaluation   : ISO yang berisi edisi Standard (Desktop Experience)
      - ISO SQL Server 2022 Evaluation       : SQLServer2022*.iso (pilih Download Media > ISO)
      - SCVMM 2025 Evaluation                : SCVMM*.zip
      - Windows ADK 10.1.26100.x             : adksetup.exe
      - WinPE add-on 10.1.26100.x            : adkwinpesetup.exe
      - Alpine Linux Virtual x86_64          : alpine-virt-<versi>-x86_64.iso
    File lain di folder ini (mis. SSMS) dibiarkan dan tidak dipakai.

    Yang dibuat script ini di folder yang sama (~4,5 GB):
      - ADK-offline\    : layout offline ADK  (adksetup.exe /layout, butuh internet)
      - WinPE-offline\  : layout offline WinPE (adkwinpesetup.exe /layout, butuh internet)
      - <nama zip>\     : isi SCVMM*.zip (setup.exe + amd64\Setup\VMServer.ini)
    Kenapa: lab berjalan offline. adksetup.exe dan adkwinpesetup.exe hanya pengunduh; installer
    lengkapnya diunduh di laptop dengan /layout, lalu dibawa ke SCVMM-01.

    Urutan kerja:
      0. PEMERIKSAAN. Semua diperiksa dulu tanpa mengubah apa pun. Jika ada yang tidak sesuai, script
         menampilkan SEMUA masalah beserta cara memperbaikinya, lalu berhenti.
      1. Ekstrak SCVMM (dilewati jika sudah lengkap).
      2. Layout offline ADK + WinPE (dilewati jika sudah lengkap).
      3. Pemeriksaan akhir: semua media siap.

    Sudah ada dan lengkap = dilewati, jadi script aman dijalankan ulang (juga sebagai pemeriksaan saja).
    Folder yang tidak lengkap dan bukan buatan script ini tidak pernah dihapus.

.EXAMPLE
    # PowerShell sebagai Administrator
    Set-ExecutionPolicy -Scope Process Bypass -Force  # izinkan script di jendela ini saja (default Windows 10/11: Restricted)
    cd C:\ISO                                          # folder media
    & 'C:\hands-on-hyper-v\scripts\00-preparation\Prepare-Media.ps1'

.NOTES
    Jalankan di : laptop (L0), PowerShell sebagai Administrator, dari folder media; internet aktif
    Sebelumnya  : unduh 6 file di atas ke satu folder (link: docs/membangun-lab.md)
    Sesudahnya  : scripts/01-base-infrastructure/Build-BaseInfra.ps1 dari folder media yang sama
    Pemulihan   : script berhenti di tengah? Jalankan lagi; unduhan/ekstrak yang terputus diulang.
                  Ctrl+C ikut menghentikan installer ADK/WinPE. Menutup jendela tidak.
    Jangan pindahkan folder media sampai lab selesai dibangun: langkah-langkah berikutnya memakai isinya.
    Persiapan, bukan eksekusi: folder sendiri (scripts/00-preparation), terpisah dari script pembangun lab.
#>
param(
    [string]$MediaPath = (Get-Location).Path   # folder media; default: folder saat ini (cd)
)

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'

trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Setelah penyebabnya diperbaiki, jalankan script ini lagi; yang sudah lengkap akan dilewati.' -ForegroundColor Yellow
    break
}

function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }

$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Stop-IfProblems {
    if ($script:Problems.Count -eq 0) { return }
    Write-Host ''
    $script:Problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki $($script:Problems.Count) masalah di atas, lalu jalankan script ini lagi." -ForegroundColor Yellow
    exit 1
}

function Get-FolderBytes([string]$dir) {
    $s = (Get-ChildItem $dir -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
    if ($s) { [long]$s } else { 0 }
}

function Mount-Iso([string]$iso) {
    # Pakai drive yang sudah ada jika ISO sedang di-mount; jika tidak, mount sekarang.
    $img = Get-DiskImage -ImagePath $iso
    $mountedHere = -not $img.Attached
    if ($mountedHere) { $img = Mount-DiskImage -ImagePath $iso -PassThru }
    $letter = $null
    for ($i = 0; $i -lt 10 -and -not $letter; $i++) {   # huruf drive kadang muncul sesaat setelah mount
        $letter = (Get-DiskImage -ImagePath $iso | Get-Volume -ErrorAction SilentlyContinue).DriveLetter
        if (-not $letter) { Start-Sleep 1 }
    }
    if (-not $letter) { throw "ISO $(Split-Path $iso -Leaf) ter-mount tetapi tidak mendapat huruf drive." }
    [pscustomobject]@{ Letter = $letter; MountedHere = $mountedHere }
}

function Test-WindowsIso([string]$iso) {
    # $null = cocok; selain itu alasan penolakan.
    $m = Mount-Iso $iso
    try {
        $wim = Get-ChildItem "$($m.Letter):\sources\install.*" -ErrorAction SilentlyContinue |
            Where-Object Extension -in '.wim', '.esd' | Select-Object -First 1
        if (-not $wim) { return 'bukan ISO instalasi Windows (tidak ada sources\install.wim/.esd)' }
        $img = Get-WindowsImage -ImagePath $wim.FullName | Where-Object ImageName -like '*Standard*Desktop*' | Select-Object -First 1
        if (-not $img) { return 'tidak berisi edisi Standard (Desktop Experience)' }
        $null
    } finally { if ($m.MountedHere) { Dismount-DiskImage -ImagePath $iso | Out-Null } }
}

function Test-SqlIso([string]$iso) {
    # SQL Server 2022 = versi 16.x.
    $m = Mount-Iso $iso
    try {
        $setup = "$($m.Letter):\setup.exe"
        if (-not (Test-Path $setup)) { return 'tidak berisi setup.exe' }
        $v = (Get-Item $setup).VersionInfo.ProductVersion
        if (([version]($v -replace '[^0-9.].*$', '')).Major -ne 16) { return "setup.exe versi $v (bukan SQL Server 2022 / 16.x)" }
        $null
    } finally { if ($m.MountedHere) { Dismount-DiskImage -ImagePath $iso | Out-Null } }
}

function Find-AlpineIso([string]$dir) {
    $isos = @(Get-ChildItem -Path $dir -Filter 'alpine-virt-*-x86_64.iso' -File -ErrorAction SilentlyContinue)
    if (-not $isos) { return $null }
    $isos | Sort-Object -Descending -Property {
        $v = $_.Name -replace '^alpine-virt-([0-9.]+)-x86_64\.iso$', '$1'
        try { [version]$v } catch { [version]'0.0' }
    } | Select-Object -First 1 -ExpandProperty FullName
}

function Find-VmmSetupDir([string]$root) {
    if (-not (Test-Path $root)) { return $null }
    @(Get-ChildItem $root -Recurse -Filter 'setup.exe' -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.DirectoryName 'amd64\Setup\VMServer.ini') })[0].DirectoryName
}

function Test-AdkLayout([string]$dir, [string]$exe) {
    # $null jika layout lengkap; jika tidak, alasannya. Setiap .msi di Installers\ harus bisa dibuka dan
    # setiap .cab yang dirujuk tabel Media-nya harus ada dan tidak kosong.
    $msis = @(Get-ChildItem (Join-Path $dir 'Installers') -Filter *.msi -ErrorAction SilentlyContinue)
    if (-not $msis) { return 'tidak ada Installers\*.msi' }
    $copy = Join-Path $dir (Split-Path $exe -Leaf)
    $want = (Get-Item $exe).VersionInfo.ProductVersion
    if ((Test-Path $copy) -and (Get-Item $copy).VersionInfo.ProductVersion -ne $want) {
        return "layout versi $((Get-Item $copy).VersionInfo.ProductVersion), installer versi $want"
    }
    $why = $null
    $wi  = New-Object -ComObject WindowsInstaller.Installer
    try {
        foreach ($m in $msis) {
            $view = $null
            try {
                $db   = $wi.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $wi, @($m.FullName, 0))
                $view = $db.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $db, @('SELECT `Cabinet` FROM `Media`'))
                [void]$view.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $view, $null)
                while ($rec = $view.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $view, $null)) {
                    $cab = $rec.GetType().InvokeMember('StringData', 'GetProperty', $null, $rec, 1)
                    if ($cab -and -not $cab.StartsWith('#')) {
                        $cp = Join-Path $m.DirectoryName $cab
                        if (-not (Test-Path $cp) -or (Get-Item $cp).Length -eq 0) { $why = "$($m.Name) butuh $cab (tidak ada/kosong)"; break }
                    }
                }
            } catch { $e = $_.Exception; if ($e.InnerException) { $e = $e.InnerException }; $why = "$($m.Name) tidak bisa dibaca: $($e.Message)" }
            finally { if ($view) { [void]$view.GetType().InvokeMember('Close', 'InvokeMethod', $null, $view, $null) } }
            if ($why) { break }
        }
    } finally {
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($wi)
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()   # lepas kunci file .msi sebelum folder mungkin dihapus
    }
    $why
}

# ================================================================= 0. PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
$Work = [ordered]@{}   # pekerjaan yang perlu dilakukan di langkah 1-2

if (-not (Test-Path $MediaPath -PathType Container)) {
    Add-Problem 'Folder media' $MediaPath 'folder yang berisi unduhan' 'cd ke folder tempat file diunduh, atau beri -MediaPath <folder>'
    Stop-IfProblems
}
$MediaPath = (Resolve-Path $MediaPath).ProviderPath
Write-Step "folder media: $MediaPath"

# --- ISO Windows Server 2025 (ISO lain selain Alpine & SQL diperiksa satu per satu)
$WindowsIso = $null; $rejected = @()
foreach ($c in Get-ChildItem -Path $MediaPath -Filter '*.iso' -File | Where-Object { $_.Name -notlike 'alpine*' -and $_.Name -notlike 'SQLServer*' }) {
    $why = Test-WindowsIso $c.FullName
    if (-not $why) { $WindowsIso = $c.FullName; break }
    $rejected += "$($c.Name): $why"
}
if ($WindowsIso) { Write-Step "Windows Server 2025 : $(Split-Path $WindowsIso -Leaf)" }
else {
    Add-Problem 'ISO Windows Server 2025' $(if ($rejected) { $rejected -join '; ' } else { 'tidak ada' }) `
        'ISO Windows Server 2025 Evaluation (berisi Standard Desktop Experience)' 'unduh ISO dari Evaluation Center (lihat docs/membangun-lab.md) ke folder ini'
}

# --- ISO SQL Server 2022
$sqlIsos = @(Get-ChildItem -Path $MediaPath -Filter 'SQLServer2022*.iso' -File)
if (-not $sqlIsos) {
    Add-Problem 'ISO SQL Server 2022' 'tidak ada' 'SQLServer2022*.iso' 'Evaluation Center > SQL Server 2022 > Download Media > ISO, simpan ke folder ini'
} else {
    $why = Test-SqlIso $sqlIsos[0].FullName
    if ($why) { Add-Problem "ISO SQL Server 2022 ($($sqlIsos[0].Name))" $why 'ISO SQL Server 2022 Evaluation' 'unduh ulang ISO (Download Media > ISO)' }
    else { Write-Step "SQL Server 2022     : $($sqlIsos[0].Name)" }
}

# --- ISO Alpine
$AlpineIso = Find-AlpineIso $MediaPath
if ($AlpineIso) { Write-Step "Alpine              : $(Split-Path $AlpineIso -Leaf)" }
else { Add-Problem 'ISO Alpine' 'tidak ada' 'alpine-virt-<versi>-x86_64.iso' 'unduh Alpine Linux Virtual x86_64 (lihat docs/membangun-lab.md) ke folder ini' }

# --- ADK + WinPE: installer harus versi 10.1.26100.x; layout dibuat di samping installer
$layouts = @(
    @{ Exe = Join-Path $MediaPath 'adksetup.exe';      Dir = Join-Path $MediaPath 'ADK-offline';   Name = 'Windows ADK' }
    @{ Exe = Join-Path $MediaPath 'adkwinpesetup.exe'; Dir = Join-Path $MediaPath 'WinPE-offline'; Name = 'WinPE add-on' }
)
foreach ($l in $layouts) {
    $leaf = Split-Path $l.Exe -Leaf
    if (-not (Test-Path $l.Exe -PathType Leaf)) {
        Add-Problem $l.Name 'tidak ada' $leaf "unduh $($l.Name) 10.1.26100.x (lihat docs/membangun-lab.md) ke folder ini"; continue
    }
    $v = (Get-Item $l.Exe).VersionInfo.ProductVersion
    # Hanya ADK 10.1.26100.x yang mendukung Windows Server 2025; 10.1.28000.x tidak.
    if (([version]($v -replace '[^0-9.].*$', '')).Build -ne 26100) {
        Add-Problem "$($l.Name) ($leaf)" "versi $v" '10.1.26100.x' "unduh $($l.Name) 10.1.26100.x (bukan 10.1.28000); ADK dan WinPE harus versi yang sama"; continue
    }
    $dir = $l.Dir
    $ours = (Test-Path "$dir\.layout-started") -or (Test-Path "$dir\.layout-ok")
    $why  = if (Test-Path "$dir\.layout-started") { 'unduhan sebelumnya terputus' }
            elseif (Test-Path $dir) { Test-AdkLayout $dir $l.Exe } else { 'belum ada' }
    if (-not $why) { Write-Step "$($l.Name) $v : layout lengkap ($(Split-Path $dir -Leaf))" }
    elseif ((Test-Path $dir) -and -not $ours -and (Get-ChildItem $dir -Force)) {
        Add-Problem "Folder $(Split-Path $dir -Leaf)" "tidak lengkap ($why)" 'layout lengkap' 'folder ini bukan buatan script ini: pindahkan atau hapus, lalu jalankan lagi'
    } else { Write-Step "$($l.Name) $v : layout akan diunduh ($why)"; $Work["layout-$leaf"] = $l }
}

# --- SCVMM: folder hasil ekstrak, atau .zip yang akan diekstrak ke folder bernama sama
$vmmZip = @(Get-ChildItem -Path $MediaPath -Filter 'SCVMM*.zip' -File)[0]
$VmmDir = if ($vmmZip) { Join-Path $MediaPath $vmmZip.BaseName } else { $null }
if (-not $vmmZip) {
    Add-Problem 'SCVMM 2025' 'tidak ada' 'SCVMM*.zip' 'unduh System Center 2025 Virtual Machine Manager Evaluation (lihat docs/membangun-lab.md) ke folder ini'
} elseif ((Test-Path "$VmmDir\.extract-started") -or -not (Find-VmmSetupDir $VmmDir)) {
    $ours = Test-Path "$VmmDir\.extract-started"
    if ((Test-Path $VmmDir) -and -not $ours -and (Get-ChildItem $VmmDir -Force)) {
        Add-Problem "Folder $($vmmZip.BaseName)" 'tidak berisi setup.exe + amd64\Setup\VMServer.ini' 'hasil ekstrak lengkap' 'folder ini bukan buatan script ini: pindahkan atau hapus, lalu jalankan lagi'
    } else { Write-Step "SCVMM 2025          : $($vmmZip.Name) akan diekstrak"; $Work['vmm'] = $true }
} else { Write-Step "SCVMM 2025          : sudah diekstrak ($($vmmZip.BaseName))" }

# --- ruang disk untuk yang akan dibuat (hasil uji: ADK ~1,5 GB, WinPE ~1,9 GB, SCVMM ~1,1 GB)
if ($Work.Count) {
    $root   = [System.IO.Path]::GetPathRoot($MediaPath)
    $freeGB = [math]::Round((Get-PSDrive -Name $root.TrimEnd(':\')).Free / 1GB, 1)
    if ($freeGB -lt 6) { Add-Problem "Ruang kosong di $root" "$freeGB GB" 'min. 6 GB' 'kosongkan drive ini, atau pindahkan folder media ke drive lain' }
}

# --- installer dari jalankan sebelumnya (mis. jendela ditutup saat mengunduh) masih menulis ke folder yang sama
if (@($Work.Keys | Where-Object { $_ -like 'layout-*' }) -and (Get-Process adksetup, adkwinpesetup -ErrorAction SilentlyContinue)) {
    Add-Problem 'Installer ADK/WinPE' 'masih berjalan dari sebelumnya' 'tidak berjalan' 'Get-Process adksetup, adkwinpesetup -ErrorAction SilentlyContinue | Stop-Process -Force'
}

Stop-IfProblems
Write-Host '  Semua pemeriksaan lulus.' -ForegroundColor Green

# ================================================================= 1. EKSTRAK SCVMM
if ($Work.Contains('vmm')) {
    $script:Step = 'ekstrak SCVMM'
    Write-Host "`n[1/3] Ekstrak SCVMM" -ForegroundColor Cyan
    if (Test-Path $VmmDir) { Remove-Item $VmmDir -Recurse -Force }   # hanya folder kosong atau buatan script ini
    New-Item $VmmDir -ItemType Directory -Force | Out-Null
    Set-Content "$VmmDir\.extract-started" (Get-Date -Format s)
    Write-Step "$($vmmZip.Name) -> $VmmDir ..."
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($vmmZip.FullName, $VmmDir)
    if (-not (Find-VmmSetupDir $VmmDir)) { throw "isi $($vmmZip.Name) tidak berisi setup.exe + amd64\Setup\VMServer.ini. Unduh ulang zip-nya." }
    Remove-Item "$VmmDir\.extract-started" -Force
    Set-Content "$VmmDir\.extract-ok" (Get-Date -Format s)
    Write-Host '  SCVMM diekstrak.' -ForegroundColor Green
} else { Write-Host "`n[1/3] Ekstrak SCVMM: sudah ada, dilewati." -ForegroundColor Cyan }

# ================================================================= 2. LAYOUT ADK + WINPE
$todo = @($Work.Keys | Where-Object { $_ -like 'layout-*' })
if ($todo) {
    Write-Host "`n[2/3] Layout offline ADK + WinPE (butuh internet)" -ForegroundColor Cyan
    foreach ($k in $todo) {
        $l = $Work[$k]; $dir = $l.Dir; $leaf = Split-Path $l.Exe -Leaf
        $script:Step = "layout $leaf"
        if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }   # hanya folder kosong atau buatan script ini
        New-Item $dir -ItemType Directory -Force | Out-Null
        Set-Content "$dir\.layout-started" (Get-Date -Format s)
        Write-Step "$leaf /layout -> $dir (mengunduh)..."
        $p = Start-Process -FilePath $l.Exe -ArgumentList '/quiet', '/layout', "`"$dir`"" -PassThru
        $null = $p.Handle   # agar ExitCode terbaca setelah proses selesai (Windows PowerShell 5.1)
        try {
            while (-not $p.HasExited) {
                Start-Sleep 30
                Write-Host ("    {0:HH:mm:ss}  {1}: {2:N2} GB" -f (Get-Date), $leaf, ((Get-FolderBytes $dir) / 1GB)) -ForegroundColor DarkGray
            }
        } finally {
            # Ctrl+C: installer adalah program terpisah dan tetap mengunduh jika tidak ikut dihentikan.
            if (-not $p.HasExited) {
                foreach ($q in [Diagnostics.Process]::GetProcessesByName([IO.Path]::GetFileNameWithoutExtension($leaf))) { try { $q.Kill() } catch {} }
            }
        }
        if ($p.ExitCode -ne 0) { throw "$leaf /layout gagal (kode $($p.ExitCode)). Cek internet laptop; log ADK ada di $env:TEMP." }
        if (-not (Test-Path "$dir\$leaf")) { Copy-Item $l.Exe $dir }
        $why = Test-AdkLayout $dir $l.Exe
        if ($why) { throw "$leaf /layout selesai tetapi layout tidak lengkap: $why. Jalankan ulang script (folder ini akan diunduh ulang)." }
        Remove-Item "$dir\.layout-started" -Force
        Set-Content "$dir\.layout-ok" (Get-Date -Format s)
        Write-Step ("{0}: {1:N2} GB" -f (Split-Path $dir -Leaf), ((Get-FolderBytes $dir) / 1GB))
    }
    Write-Host '  Layout selesai.' -ForegroundColor Green
} else { Write-Host "`n[2/3] Layout ADK + WinPE: sudah lengkap, dilewati." -ForegroundColor Cyan }

# ================================================================= 3. PEMERIKSAAN AKHIR
$script:Step = 'pemeriksaan akhir'
Write-Host "`n[3/3] Pemeriksaan akhir" -ForegroundColor Cyan
foreach ($l in $layouts) {
    $why = Test-AdkLayout $l.Dir $l.Exe
    if ($why) { Add-Problem "Folder $(Split-Path $l.Dir -Leaf)" $why 'layout lengkap' 'jalankan script ini lagi' }
}
if (-not (Find-VmmSetupDir $VmmDir)) { Add-Problem "Folder $($vmmZip.BaseName)" 'tidak lengkap' 'setup.exe + amd64\Setup\VMServer.ini' 'jalankan script ini lagi' }
Stop-IfProblems

Write-Host ''
Write-Host "Media siap di $MediaPath" -ForegroundColor Green
Write-Host "  Windows Server 2025 : $(Split-Path $WindowsIso -Leaf)"
Write-Host "  SQL Server 2022     : $($sqlIsos[0].Name)"
Write-Host "  SCVMM 2025          : $($vmmZip.BaseName)\"
Write-Host '  ADK + WinPE         : ADK-offline\, WinPE-offline\'
Write-Host "  Alpine              : $(Split-Path $AlpineIso -Leaf)"
Write-Host ''
Write-Host 'Selanjutnya: scripts\01-base-infrastructure\Build-BaseInfra.ps1 dari folder ini.' -ForegroundColor Yellow
Write-Host 'Jangan pindahkan folder ini sampai lab selesai dibangun: langkah-langkah berikutnya memakai isinya.' -ForegroundColor Yellow
