#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Membangun seluruh lab dari laptop (L0) secara otomatis lewat PowerShell Direct.

.DESCRIPTION
    Satu skrip, dijalankan di laptop. Semua VM Windows dikonfigurasi lewat PowerShell Direct
    (tanpa login manual). Hanya dua bagian Alpine yang butuh mengetik beberapa baris di konsol:
    RTR-01 (3 baris) dan VM-APP-01 (3 baris). Skrip berhenti dan menampilkan baris itu. Keduanya lalu
    diinstal ke disk tanpa tanya-jawab dan boot dari disk (tetap terkonfigurasi setelah restart).

    Fase:
      1  Golden Image (langsung dari ISO, tanpa instal manual), switch, 7 VM, unattend.xml
      2  NAT sementara di laptop + server file kecil, RTR-01 diinstal ke disk (ketik 3 baris)
      3  DC-01: forest vdc.lab
      4  Sites, svc-vmm + svc-vmmhost, VMMDKM; DC-02 jadi DC kedua
      5  HV-NODE-01/02, HV-DRC-01: role Hyper-V, SET, join domain; SCVMM-01: join domain
      6  iSCSI Target (DC-01) + initiator (kedua node)
      7  Cluster CLU-SITEA + witness + CSV
      8  SCVMM-01: media instalasi (disiapkan di laptop), ADK + WinPE, SQL Server 2022 + max memory
      9  SCVMM 2025 (akun layanan VDC\svc-vmm, DKM CN=VMMDKM)
     10  CLU-SITEA + HV-DRC-01 ditambahkan ke VMM (Run As VDC\svc-vmmhost), SEBELUM ada VM di cluster
     11  VM-APP-01 di cluster (ketik 3 baris di konsolnya)
     12  Replica Broker, Replica Server, replikasi VM-APP-01, IP failover
     13  Bersihkan NAT/server file sementara, verifikasi, ringkasan

    Fase 8-10 dilewati dengan -SkipSCVMM (SCVMM-01 hanya join domain).
    Urutan dibuat agar masalah tidak terjadi, bukan diperbaiki sesudahnya:
      - Host dikelola dengan akun VDC\svc-vmmhost; VMM menolak akun layanannya sendiri (Error ID 10421).
      - Saat host ditambahkan, VMM menulis daftar perangkat MPIO dan meng-claim disk (butuh restart, bisa
        mengganggu workload). Daftar itu sudah diisi di fase 6 SEBELUM disk iSCSI terhubung, dan cluster
        ditambahkan ke VMM sebelum VM-APP-01 dibuat.

    Jika gagal di tengah, perbaiki penyebabnya lalu lanjutkan dengan -StartPhase <nomor fase>.

.EXAMPLE
    .\Build-Lab.ps1 -WindowsIsoPath C:\ISO\WS2025.iso -AlpineIsoPath C:\ISO\alpine-virt-x86_64.iso `
        -SqlIsoPath C:\ISO\SQLServer2022-x64-ENU.iso -VmmMediaPath C:\ISO\SCVMM_2025.zip `
        -AdkSetupPath C:\ISO\adksetup.exe -AdkWinPESetupPath C:\ISO\adkwinpesetup.exe
.EXAMPLE
    .\Build-Lab.ps1 -WindowsIsoPath C:\ISO\WS2025.iso -AlpineIsoPath C:\ISO\alpine-virt-x86_64.iso -SkipSCVMM
.EXAMPLE
    .\Build-Lab.ps1 -WindowsIsoPath C:\ISO\WS2025.iso -AlpineIsoPath C:\ISO\alpine-virt-x86_64.iso -StartPhase 6
.NOTES
    Hanya untuk lab. Satu password dipakai untuk semua akun (Administrator lokal, VDC\Administrator,
    DSRM, VDC\svc-vmm, VDC\svc-vmmhost). Password diminta saat skrip berjalan dan disimpan di file sementara di dalam VM
    hanya selama tugas terjadwal berjalan.
    Media SCVMM: -VmmMediaPath boleh folder hasil ekstrak atau .zip yang berisi setup.exe +
    amd64\Setup\VMServer.ini. Layout offline ADK/WinPE diunduh di laptop (butuh internet) dan .zip VMM diekstrak
    ke folder yang sama dengan installernya (ADK-offline, WinPE-offline, <nama zip>), kecuali -CachePath diisi.
    Yang sudah ada dan lengkap dipakai lagi, tidak diunduh/diekstrak ulang.

    Hanya memakai file di folder ini: Setup-LabHost.ps1, SQL-MaxMemory.ps1, rtr-01-install.sh, vm-app-01-install.sh,
    vm-app-01-setup.sh, dan hv_set_ifconfig. Jangan dipisah.
    Yang perlu diketahui:
      - SCVMM ditambahkan SEBELUM VM-APP-01 dibuat (cara paling aman menurut Microsoft; lihat MPIO di atas).
      - Laptop diberi IP 10.10.10.254 dan NAT sementara agar VM-APP-01 bisa mengunduh paket; dihapus di fase 13.
      - RTR-01 diinstal ke disk tanpa tanya-jawab (rtr-01-install.sh) dan diberi rute default ke laptop selama build.
      - PASSWORD LAB TERSIMPAN SEBAGAI TEKS BIASA di C:\Windows\Panther\unattend.xml di setiap VM Windows.
        Pakai password khusus lab, jangan password asli. Jangan memakai tanda kutip ganda (").

    Media SCVMM:
      -SqlIsoPath         ISO SQL Server 2022 (Evaluation)
      -VmmMediaPath       SCVMM 2025: folder hasil ekstrak, atau .zip-nya (berisi setup.exe + amd64\Setup\VMServer.ini)
      -AdkSetupPath       adksetup.exe, ADK 10.1.26100.x (BUKAN 10.1.28000.x: tidak mendukung Windows Server 2025)
      -AdkWinPESetupPath  adkwinpesetup.exe, WinPE add-on dengan versi yang sama
    Media diperiksa di awal. Fase 8 mengunduh layout offline ADK + WinPE di laptop (butuh internet; jumlah yang
    sudah diunduh ditampilkan tiap 30 detik). Jika folder media berada di OneDrive, beberapa GB ikut disinkronkan.
    Folder yang tidak lengkap dan bukan buatan skrip ini tidak dihapus: skrip berhenti dan meminta Anda
    memindahkannya.

    Jika laptop sudah punya NAT (Docker, WSL, lab lain): Windows hanya mendukung satu NAT jenis ini, jadi skrip
    berhenti. Jika Anda tetap menghapusnya, catat dulu nama dan rentangnya:
        Get-NetNat | Format-List Name, InternalIPInterfaceAddressPrefix
        Get-NetNatStaticMapping -ErrorAction SilentlyContinue      # port forward, jika ada
        Remove-NetNat -Name '<nama>'
    Setelah Remove-Lab.ps1, buat lagi: New-NetNat -Name '<nama>' -InternalIPInterfaceAddressPrefix '<rentang>'
    (dan Add-NetNatStaticMapping untuk setiap port forward yang dicatat).

    Alat lain di folder ini:
      Remove-Lab.ps1      menghapus seluruh lab (konfirmasi HAPUS; -KeepGolden menyimpan Golden Image)
      Test-Replica.ps1    memeriksa Hyper-V Replica dan IP failover
      Restore-AfterTests.ps1  memulihkan lab setelah Uji 3 atau Uji 4
      Run-ChaosTests.ps1  gladi Uji 1-4 otomatis dengan LULUS/GAGAL; Uji 4 dibatalkan dan Site A dipulihkan
                          kecuali -Commit
#>
param(
    [Parameter(Mandatory)] [string]$WindowsIsoPath,
    [Parameter(Mandatory)] [string]$AlpineIsoPath,
    [string]$LabPath = 'C:\HyperV-Lab',
    [int]$StartPhase = 1,
    [string]$TimeZone = 'SE Asia Standard Time',  # WIB (UTC+07:00 Bangkok, Hanoi, Jakarta)
    # SCVMM (fase 8-10). Wajib kecuali -SkipSCVMM.
    [string]$SqlIsoPath,                          # SQL Server 2022 (Evaluation), ISO
    [string]$VmmMediaPath,                        # SCVMM 2025: folder hasil ekstrak atau .zip
    [string]$AdkSetupPath,                        # adksetup.exe (ADK Windows 11 / Server 2025)
    [string]$AdkWinPESetupPath,                   # adkwinpesetup.exe (WinPE add-on yang sama versinya)
    [string]$CachePath,                           # opsional: folder lain untuk layout ADK/WinPE + ekstrak VMM
    [switch]$SkipSCVMM
)

$ErrorActionPreference = 'Stop'
$GoldenVhd   = Join-Path $LabPath 'Golden\WS2025-Golden.vhdx'
$LaptopIP    = '10.10.10.254'
$FilePort    = 8080
$VmmVM       = 'SCVMM-01'
$MediaVhd    = Join-Path $LabPath "$VmmVM\$VmmVM-Media.vhdx"
$MediaLabel  = 'LabMedia'
$DkmDn       = 'CN=VMMDKM,DC=vdc,DC=lab'
$WithSCVMM   = -not $SkipSCVMM
# Daftar perangkat MPIO yang ditulis VMM saat host ditambahkan (diamati 16-12-2026 pada VMM 2025).
# Diisi di fase 6 sebelum disk iSCSI terhubung (learn.microsoft.com/system-center/vmm/hyper-v-mpio).
$VmmMpioIds  = @('NETAPP|LUN', 'NETAPP|LUN C-Mode', 'EMC|SYMMETRIX', 'HP|HSV300', 'DGC|DISK', 'DGC|LUNZ', 'DGC|RAID 0',
    'DGC|RAID 1', 'DGC|RAID 10', 'DGC|RAID 3', 'DGC|RAID 5', 'DGC|VRAID', '3PARdata|VV', 'EQLOGIC_|100E-00', 'IBM|2145')

# ---------------------------------------------------------------- password & kredensial
$sec = Read-Host -AsSecureString 'Password lab (min. 8 karakter, huruf besar+kecil+angka; dipakai untuk SEMUA akun)'
$Pw  = [Net.NetworkCredential]::new('', $sec).Password
# Aturan default domain baru: min. 7 karakter dan 3 dari 4 jenis (besar, kecil, angka, simbol). Dipakai 8.
$kinds = @('[A-Z]', '[a-z]', '[0-9]', '[^A-Za-z0-9]' | Where-Object { $Pw -cmatch $_ }).Count
if ($Pw.Length -lt 8 -or $kinds -lt 3) { throw 'Password minimal 8 karakter dengan 3 dari: huruf besar, huruf kecil, angka, simbol.' }

# ---------------------------------------------------------------- media: pemeriksaan kelengkapan
function Find-VmmSetupDir([string]$root) {
    if (-not (Test-Path $root)) { return $null }
    @(Get-ChildItem $root -Recurse -Filter 'setup.exe' -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.DirectoryName 'amd64\Setup\VMServer.ini') })[0].DirectoryName
}
function Test-AdkLayout([string]$dir, [string]$exe) {
    # $null jika layout lengkap; jika tidak, alasannya. Microsoft tidak mendokumentasikan apakah /layout melewati
    # file yang sudah ada, jadi kelengkapan diperiksa sendiri: setiap .msi di Installers\ harus bisa dibuka dan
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

# ---------------------------------------------------------------- pemeriksaan awal
foreach ($f in $WindowsIsoPath, $AlpineIsoPath) { if (-not (Test-Path $f)) { throw "File tidak ditemukan: $f" } }
# Media SCVMM diperiksa di awal agar kesalahan muncul sebelum lab dibangun (bukan di tengah).
$VmmSetupDir = $null
if ($WithSCVMM -and $StartPhase -le 9) {
    $miss = @{ SqlIsoPath = $SqlIsoPath; VmmMediaPath = $VmmMediaPath; AdkSetupPath = $AdkSetupPath; AdkWinPESetupPath = $AdkWinPESetupPath }.GetEnumerator() |
        Where-Object { -not $_.Value -or -not (Test-Path $_.Value) } | ForEach-Object { "-$($_.Key)" }
    if ($miss) { throw "Media SCVMM tidak ada/tidak ditemukan: $($miss -join ', '). Beri path-nya, atau pakai -SkipSCVMM." }
    if ($Pw -match '"') { throw 'Password berisi tanda kutip ganda ("). Setup VMM menerima password lewat baris perintah; pakai password lain.' }
    foreach ($e in $AdkSetupPath, $AdkWinPESetupPath) {
        $v = (Get-Item $e).VersionInfo.ProductVersion
        # Hanya ADK 10.1.26100.x yang mendukung Windows Server 2025; 10.1.28000.x hanya untuk Windows 11 26H1.
        if (([version]($v -replace '[^0-9.].*$', '')).Build -ne 26100) {
            throw "$(Split-Path $e -Leaf) versi ${v}: VMM 2025 butuh ADK 10.1.26100.x (untuk Windows 11 / Server 2025), bukan versi lain. Unduh ADK dan WinPE add-on 10.1.26100.x."
        }
    }
    # Folder hasil unduhan/ekstrak: di samping file aslinya, atau di -CachePath jika diisi.
    function Get-MediaDir([string]$source, [string]$name) {
        $base = if ($CachePath) { $CachePath } else { Split-Path (Resolve-Path $source).ProviderPath -Parent }
        Join-Path $base $name
    }
    $AdkLayoutDir   = Get-MediaDir $AdkSetupPath 'ADK-offline'
    $WinPELayoutDir = Get-MediaDir $AdkWinPESetupPath 'WinPE-offline'
    $madeDirs       = @($AdkLayoutDir, $WinPELayoutDir)   # folder yang dibuat skrip ini (untuk peringatan OneDrive)
    # Media VMM: folder atau .zip; yang dipakai adalah folder berisi setup.exe + amd64\Setup\VMServer.ini.
    $vmmRoot = $VmmMediaPath
    if ((Get-Item $VmmMediaPath).PSIsContainer -eq $false) {
        if ([IO.Path]::GetExtension($VmmMediaPath) -ne '.zip') { throw "-VmmMediaPath harus folder hasil ekstrak atau .zip (bukan $(Split-Path $VmmMediaPath -Leaf)). Jalankan installer pengekstraknya dulu." }
        $vmmRoot = Get-MediaDir $VmmMediaPath ([IO.Path]::GetFileNameWithoutExtension($VmmMediaPath))
        $madeDirs += $vmmRoot
        # .extract-started = ekstrak skrip ini pernah terputus: isinya tidak bisa dipercaya.
        if ((Test-Path "$vmmRoot\.extract-started") -or -not (Find-VmmSetupDir $vmmRoot)) {
            if (Test-Path $vmmRoot) {
                if ((Test-Path "$vmmRoot\.extract-started") -or -not (Get-ChildItem $vmmRoot -Force)) { Remove-Item $vmmRoot -Recurse -Force }
                else { throw "$vmmRoot sudah ada tetapi tidak berisi setup.exe + amd64\Setup\VMServer.ini, dan bukan buatan skrip ini. Pindahkan/hapus folder itu, lalu ulangi." }
            }
            New-Item $vmmRoot -ItemType Directory -Force | Out-Null
            Set-Content "$vmmRoot\.extract-started" (Get-Date -Format s)
            Write-Host "  > ekstrak $(Split-Path $VmmMediaPath -Leaf) ke $vmmRoot ..." -ForegroundColor Gray
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [IO.Compression.ZipFile]::ExtractToDirectory((Resolve-Path $VmmMediaPath).ProviderPath, $vmmRoot)
            Remove-Item "$vmmRoot\.extract-started" -Force
        } else { Write-Host "  > media SCVMM sudah diekstrak: $vmmRoot" -ForegroundColor Gray }
    }
    $VmmSetupDir = Find-VmmSetupDir $vmmRoot
    foreach ($dir in $madeDirs) {
        foreach ($od in $env:OneDrive, $env:OneDriveCommercial, $env:OneDriveConsumer) {
            if ($od -and $dir.StartsWith("$($od.TrimEnd('\'))\", [StringComparison]::OrdinalIgnoreCase)) {
                Write-Warning "$dir berada di folder OneDrive: beberapa GB akan ikut disinkronkan. Pakai -CachePath untuk folder lain jika tidak diinginkan."
                break
            }
        }
    }
    if (-not $VmmSetupDir) { throw "Media SCVMM tidak berisi setup.exe + amd64\Setup\VMServer.ini: $VmmMediaPath" }
}
if ($StartPhase -le 2) {
    $otherNat = Get-NetNat -ErrorAction SilentlyContinue | Where-Object Name -ne 'LabTempNat'
    if ($otherNat) { throw "Sudah ada NAT lain di laptop ($($otherNat.Name -join ', ')). Windows hanya mendukung satu. Cara menghapus dan membuatnya lagi: Get-Help .\Build-Lab.ps1 -Full, bagian NAT." }
}
$drive = (Split-Path $LabPath -Qualifier).TrimEnd(':')
$freeGB = [math]::Round((Get-PSDrive $drive).Free / 1GB)
if ($StartPhase -le 1 -and $freeGB -lt 80) { throw "Ruang kosong di ${drive}: hanya $freeGB GB (butuh min. 80 GB)." }
$LocalCred  = [pscredential]::new('.\Administrator', $sec)
$DomainCred = [pscredential]::new('VDC\Administrator', $sec)

# ---------------------------------------------------------------- helper
function Write-Phase($n, $text) { Write-Host "`n=== Fase $n - $text ===" -ForegroundColor Cyan }
function Write-Step($text)      { Write-Host "  > $text" -ForegroundColor Gray }

function Wait-VMReady {
    # Siap = login diterima DAN Windows selesai setup pertama. Login bisa diterima lebih awal, saat layar VM
    # masih "Finalizing your settings", lalu ditolak lagi; karena itu status setup ikut diperiksa.
    param([string]$VMName, [pscredential]$Cred, [int]$TimeoutMin = 30)
    $start = Get-Date
    $nextInfo = 2; $hinted = $false; $last = ''
    Write-Step "menunggu $VMName siap (Windows masih booting atau setup)..."
    while (((Get-Date) - $start).TotalMinutes -lt $TimeoutMin) {
        try {
            $state = Invoke-Command -VMName $VMName -Credential $Cred -ErrorAction Stop -ScriptBlock {
                (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State' -ErrorAction SilentlyContinue).ImageState
            }
            if ($state -eq 'IMAGE_STATE_COMPLETE') { Write-Step "$VMName siap."; return }
            $last = "setup Windows belum selesai ($state)"
        } catch { $last = $_.Exception.Message }
        $min = [int][math]::Floor(((Get-Date) - $start).TotalMinutes)
        if ($min -ge $nextInfo) {
            $note = if ($min -lt 10) { 'masih menyiapkan Windows. Normal, biarkan berjalan.' } else { "belum siap: $last" }
            Write-Host "    $VMName ($min menit): $note" -ForegroundColor DarkGray
            $nextInfo = $min + 2
        }
        if ($min -ge 10 -and -not $hinted -and $last -like '*credential is invalid*') {
            Write-Host "    Layar $VMName sudah 'Press Ctrl+Alt+Delete'? Berarti password berbeda dengan saat VM dibuat: Ctrl+C, lalu jalankan lagi dengan password itu." -ForegroundColor Yellow
            $hinted = $true
        }
        Start-Sleep -Seconds 15
    }
    throw "$VMName belum siap setelah $TimeoutMin menit. Lihat layarnya: Hyper-V Manager > $VMName > Connect. Masih menyiapkan Windows: tunggu, lalu lanjutkan dengan -StartPhase. Sudah di layar login: password berbeda dengan saat VM dibuat. (Pesan terakhir: $last)"
}

function Invoke-VM {
    param([string]$VMName, [pscredential]$Cred, [scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
    # Saat boot pertama, login yang baru saja berhasil bisa ditolak lagi sesaat ("credential is invalid").
    # Login ditolak = blok belum berjalan, jadi aman diulang (maks. 5 menit).
    for ($try = 1; ; $try++) {
        try {
            return Invoke-Command -VMName $VMName -Credential $Cred -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -ErrorAction Stop
        } catch {
            if ($try -ge 20 -or $_.Exception.Message -notlike '*credential is invalid*') { throw }
            if ($try -eq 1) { Write-Step "${VMName}: login ditolak sesaat, dicoba lagi..." }
            Start-Sleep -Seconds 15
        }
    }
}

function Restart-VMGuest {
    param([string]$VMName, [pscredential]$WaitCred)
    Write-Step "restart $VMName"
    try { Invoke-Command -VMName $VMName -Credential $WaitCred -ScriptBlock { Restart-Computer -Force } -ErrorAction Stop } catch {}
    Start-Sleep -Seconds 45
    Wait-VMReady -VMName $VMName -Cred $WaitCred
}

# Menjalankan skrip di dalam VM sebagai VDC\Administrator lewat tugas terjadwal (token logon penuh),
# untuk perintah yang perlu menghubungi server lain (cluster, replikasi). Menghindari masalah "double hop".
# -WithLabPassword: baris $LabPw = '<password>' disisipkan di awal skrip tugas (akun layanan VMM, Run As).
function Invoke-VMAsDomainAdmin {
    param([string]$VMName, [string]$Body, [int]$TimeoutMin = 45, [switch]$WithLabPassword)
    $sb = {
        param($body, $pw, $timeoutMin, $withPw)
        if ($withPw) { $body = "`$LabPw = '" + ($pw -replace "'", "''") + "'`r`n" + $body }
        $dir = 'C:\LabTmp'; New-Item $dir -ItemType Directory -Force | Out-Null
        $id  = [guid]::NewGuid().ToString('N').Substring(0, 8)
        $ps  = "$dir\task-$id.ps1"; $log = "$dir\task-$id.log"
        $wrapped = @"
`$ErrorActionPreference = 'Stop'
try {
    & {
$body
    } *>&1 | Out-String -Stream -Width 220 | Add-Content -Path '$log'
    exit 0
} catch {
    (`$_ | Out-String -Width 220) | Add-Content -Path '$log'
    exit 1
}
"@
        Set-Content -Path $ps -Value $wrapped -Encoding UTF8
        try {
            $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$ps`""
            Register-ScheduledTask -TaskName "Lab-$id" -Action $act -User 'VDC\Administrator' -Password $pw -RunLevel Highest | Out-Null
            Start-ScheduledTask -TaskName "Lab-$id"
            Start-Sleep -Seconds 5
            $deadline = (Get-Date).AddMinutes($timeoutMin)
            while ((Get-ScheduledTask -TaskName "Lab-$id").State -in 'Running', 'Queued') {
                if ((Get-Date) -gt $deadline) { Stop-ScheduledTask -TaskName "Lab-$id"; break }
                Start-Sleep -Seconds 5
            }
            $res = (Get-ScheduledTaskInfo -TaskName "Lab-$id").LastTaskResult
            Unregister-ScheduledTask -TaskName "Lab-$id" -Confirm:$false
        } finally {
            Remove-Item $ps -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path $log) { Get-Content $log; Remove-Item $log -Force }
        if ($res -ne 0) { throw "Tugas gagal (kode $res). Lihat output di atas." }
    }
    Invoke-VM -VMName $VMName -Cred $DomainCred -ScriptBlock $sb -ArgumentList $Body, $Pw, $TimeoutMin, ([bool]$WithLabPassword)
}

# Proses tugas memuat PSModulePath saat mulai; setup VMM menambah folder modulnya sesudahnya. Disisipkan di
# awal setiap tugas yang memakai modul VMM.
$VmmModuleLine = "`$env:PSModulePath = (@(`$env:PSModulePath -split ';') + @([Environment]::GetEnvironmentVariable('PSModulePath', 'Machine') -split ';') | Where-Object { `$_ } | Select-Object -Unique) -join ';'; Import-Module VirtualMachineManager; Get-SCVMMServer -ComputerName `$env:COMPUTERNAME | Out-Null"

function Get-FolderBytes([string]$p) { [long](Get-ChildItem $p -Recurse -File -Force | Measure-Object Length -Sum).Sum }

# Server file kecil di laptop agar Alpine (RTR-01, VM-APP-01) bisa mengambil skrip dari folder ini (LF, bukan CRLF).
$script:FileServer = $null
function Start-LabFileServer {
    if ($script:FileServer -and $script:FileServer.State -eq 'Running') { return }
    if (-not (Get-NetFirewallRule -DisplayName 'Lab temp HTTP 8080' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName 'Lab temp HTTP 8080' -Direction Inbound -Protocol TCP -LocalAddress $LaptopIP -LocalPort $FilePort -Action Allow -Profile Any | Out-Null
    }
    $script:FileServer = Start-Job -ArgumentList $PSScriptRoot, $FilePort -ScriptBlock {
        param($root, $port)
        $l = [System.Net.HttpListener]::new(); $l.Prefixes.Add("http://+:$port/"); $l.Start()
        while ($l.IsListening) {
            $c = $l.GetContext()
            $p = Join-Path $root ([IO.Path]::GetFileName($c.Request.Url.AbsolutePath))   # hanya file di folder ini
            if (Test-Path $p -PathType Leaf) {
                $b = [Text.Encoding]::UTF8.GetBytes(([IO.File]::ReadAllText($p) -replace "`r`n", "`n"))
                $c.Response.OutputStream.Write($b, 0, $b.Length)
            } else { $c.Response.StatusCode = 404 }
            $c.Response.Close()
        }
    }
}
function Stop-LabFileServer {
    if ($script:FileServer) {
        Stop-Job $script:FileServer -ErrorAction SilentlyContinue
        Remove-Job $script:FileServer -Force -ErrorAction SilentlyContinue
        $script:FileServer = $null
    }
}

# Disk media terpasang ke SCVMM-01 dan online di dalam VM; mengembalikan huruf drive-nya di dalam VM.
function Get-GuestMediaDrive {
    if (-not (Test-Path $MediaVhd)) { throw "Disk media belum dibuat ($MediaVhd). Jalankan dari fase 8." }
    if (-not (Get-VMHardDiskDrive -VMName $VmmVM | Where-Object Path -eq $MediaVhd)) {
        Add-VMHardDiskDrive -VMName $VmmVM -ControllerType SCSI -Path $MediaVhd
        Start-Sleep -Seconds 5
    }
    [string](Invoke-VM $VmmVM $DomainCred {
        param($label)
        for ($i = 0; $i -lt 24; $i++) {
            Update-HostStorageCache
            # Kebijakan SAN Windows Server membuat disk SCSI baru offline; nyalakan (disk OS tidak disentuh).
            Get-Disk | Where-Object { -not $_.IsBoot -and -not $_.IsSystem -and $_.IsOffline } | Set-Disk -IsOffline $false
            $v = @(Get-Volume -FileSystemLabel $label -ErrorAction SilentlyContinue)[0]
            if ($v) {
                if (-not $v.DriveLetter) { Get-Partition -Volume $v | Add-PartitionAccessPath -AssignDriveLetter; $v = @(Get-Volume -FileSystemLabel $label)[0] }
                return [string]$v.DriveLetter
            }
            Start-Sleep 5
        }
        throw "Volume berlabel $label tidak muncul di dalam VM."
    } -ArgumentList $MediaLabel)
}

function Remove-GuestMedia {
    $d = Get-VMHardDiskDrive -VMName $VmmVM | Where-Object Path -eq $MediaVhd
    if ($d) {
        Invoke-VM $VmmVM $DomainCred { param($l) Get-Volume -FileSystemLabel $l -ErrorAction SilentlyContinue | Get-Partition | Get-Disk | Set-Disk -IsOffline $true } -ArgumentList $MediaLabel
        $d | Remove-VMHardDiskDrive
    }
}

# Bagian umum untuk setiap VM Windows: IP statis + izinkan ping + matikan Server Manager saat logon.
$SetIpBlock = {
    param($ip, $gw, [string[]]$dns, $alias)
    $ErrorActionPreference = 'Stop'
    if (-not $alias) { $alias = (Get-NetAdapter | Where-Object Status -eq 'Up' | Sort-Object ifIndex | Select-Object -First 1).Name }
    Set-NetIPInterface -InterfaceAlias $alias -Dhcp Disabled
    Get-NetIPAddress -InterfaceAlias $alias -AddressFamily IPv4 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false
    Get-NetRoute -InterfaceAlias $alias -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false
    New-NetIPAddress -InterfaceAlias $alias -IPAddress $ip -PrefixLength 24 -DefaultGateway $gw | Out-Null
    Set-DnsClientServerAddress -InterfaceAlias $alias -ServerAddresses $dns
    if (-not (Get-NetFirewallRule -DisplayName 'Lab ICMPv4 Echo' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName 'Lab ICMPv4 Echo' -Protocol ICMPv4 -IcmpType 8 -Direction Inbound -Action Allow -Profile Any | Out-Null
    }
    Get-ScheduledTask -TaskName 'ServerManager' -ErrorAction SilentlyContinue | Disable-ScheduledTask | Out-Null
}

$JoinBlock = {
    param($pw)
    $c = [pscredential]::new('VDC\Administrator', (ConvertTo-SecureString $pw -AsPlainText -Force))
    Add-Computer -DomainName 'vdc.lab' -Credential $c -Force
}

function New-UnattendXml([string]$ComputerName) {
    $p = [Security.SecurityElement]::Escape($Pw)
@"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <ComputerName>$ComputerName</ComputerName>
      <TimeZone>$TimeZone</TimeZone>
    </component>
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-International-Core" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <InputLocale>en-US</InputLocale><SystemLocale>en-US</SystemLocale><UILanguage>en-US</UILanguage><UserLocale>en-US</UserLocale>
    </component>
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <UserAccounts>
        <AdministratorPassword><Value>$p</Value><PlainText>true</PlainText></AdministratorPassword>
      </UserAccounts>
      <OOBE><HideEULAPage>true</HideEULAPage><HideLocalAccountScreen>true</HideLocalAccountScreen><HideOnlineAccountScreens>true</HideOnlineAccountScreens><HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE><ProtectYourPC>3</ProtectYourPC></OOBE>
    </component>
  </settings>
</unattend>
"@
}

$WindowsVMs = 'DC-01', 'HV-NODE-01', 'HV-NODE-02', 'DC-02', 'HV-DRC-01', 'SCVMM-01'
$HvHosts = @(
    @{ Name = 'HV-NODE-01'; IP = '10.10.10.21'; GW = '10.10.10.1'; DNS = '10.10.10.10', '10.20.20.10' }
    @{ Name = 'HV-NODE-02'; IP = '10.10.10.22'; GW = '10.10.10.1'; DNS = '10.10.10.10', '10.20.20.10' }
    @{ Name = 'HV-DRC-01';  IP = '10.20.20.21'; GW = '10.20.20.1'; DNS = '10.20.20.10', '10.10.10.10' }
)

# Cek nyata apakah VM sudah join domain. JANGAN menilai dari berhasil-tidaknya login VDC\Administrator:
# lewat PowerShell Direct, login itu ternyata bisa berhasil di server yang belum join (password lokal sama).
function Test-VMDomainJoined {
    param([string]$VMName)
    Wait-VMReady -VMName $VMName -Cred $LocalCred
    [bool](Invoke-VM $VMName $LocalCred { (Get-CimInstance Win32_ComputerSystem).PartOfDomain })
}

# Hanya saat melanjutkan (-StartPhase 2 ke atas): $true jika server sudah menjadi domain controller vdc.lab, sehingga
# promosinya dilewati. Dibaca dari peran Windows, BUKAN dari berhasil-tidaknya login: VDC\Administrator bisa diterima
# server yang belum bergabung (password lokalnya sama), dan .\Administrator bisa ditolak setelah promosi.
function Test-VMIsDC {
    param([string]$VMName, [int]$TimeoutMin = 30)
    Write-Step "memeriksa apakah $VMName sudah menjadi domain controller..."
    $start = Get-Date
    $nextInfo = 2; $hinted = $false; $last = ''
    while (((Get-Date) - $start).TotalMinutes -lt $TimeoutMin) {
        foreach ($c in $DomainCred, $LocalCred) {
            try {
                $r = Invoke-Command -VMName $VMName -Credential $c -ErrorAction Stop -ScriptBlock {
                    $cs = Get-CimInstance Win32_ComputerSystem
                    [pscustomobject]@{ IsDC = ($cs.DomainRole -ge 4 -and $cs.Domain -eq 'vdc.lab') }
                }
                return [bool]$r.IsDC
            } catch { $last = $_.Exception.Message }
        }
        $min = [int][math]::Floor(((Get-Date) - $start).TotalMinutes)
        if ($min -ge $nextInfo) { Write-Host "    $VMName ($min menit): belum siap: $last" -ForegroundColor DarkGray; $nextInfo = $min + 2 }
        if ($min -ge 10 -and -not $hinted -and $last -like '*credential is invalid*') {
            Write-Host "    Layar $VMName sudah 'Press Ctrl+Alt+Delete'? Berarti password berbeda dengan saat VM dibuat: Ctrl+C, lalu jalankan lagi dengan password itu." -ForegroundColor Yellow
            $hinted = $true
        }
        Start-Sleep -Seconds 15
    }
    throw "$VMName belum siap setelah $TimeoutMin menit. Lihat layarnya: Hyper-V Manager > $VMName > Connect. (Pesan terakhir: $last)"
}

# Pastikan SET-vSwitch + IP host ada sebelum langkah yang butuh jaringan (cadangan; juga menampilkan peringatan jika harus diperbaiki).
function Confirm-HostNetwork {
    param([hashtable]$H)
    $r = Invoke-VM $H.Name $DomainCred {
        param($ip, $gw, [string[]]$dns)
        $fixed = $false
        if (-not (Get-VMSwitch -Name 'SET-vSwitch' -ErrorAction SilentlyContinue)) {
            New-VMSwitch -Name 'SET-vSwitch' -NetAdapterName 'Uplink-1', 'Uplink-2' -EnableEmbeddedTeaming $true -AllowManagementOS $true | Out-Null
            Start-Sleep 20; $fixed = $true
        }
        $a = 'vEthernet (SET-vSwitch)'
        if (-not (Get-NetIPAddress -InterfaceAlias $a -IPAddress $ip -ErrorAction SilentlyContinue)) {
            Set-NetIPInterface -InterfaceAlias $a -Dhcp Disabled
            Get-NetIPAddress -InterfaceAlias $a -AddressFamily IPv4 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false
            Get-NetRoute -InterfaceAlias $a -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false
            New-NetIPAddress -InterfaceAlias $a -IPAddress $ip -PrefixLength 24 -DefaultGateway $gw | Out-Null
            Set-DnsClientServerAddress -InterfaceAlias $a -ServerAddresses $dns
            Start-Sleep 10; $fixed = $true
        }
        $ok = $false
        for ($i = 0; $i -lt 12 -and -not $ok; $i++) { $ok = Test-Connection $gw -Count 1 -Quiet -ErrorAction SilentlyContinue; if (-not $ok) { Start-Sleep 5 } }
        [pscustomobject]@{ Fixed = $fixed; Reachable = $ok }
    } -ArgumentList $H.IP, $H.GW, $H.DNS
    if ($r.Fixed) { Write-Warning "$($H.Name): SET-vSwitch/IP hilang dan dibuat ulang." }
    if (-not $r.Reachable) { throw "$($H.Name): gateway $($H.GW) tidak bisa di-ping setelah cek jaringan." }
}

# ---------------------------------------------------------------- melanjutkan dari tengah
# VM lab tidak menyala sendiri setelah laptop restart. Yang sudah disiapkan fase sebelumnya dinyalakan di sini;
# DC-01 lebih dulu, karena domain dan disk cluster ada di sana.
if ($StartPhase -gt 2) {
    $need = @('RTR-01')
    if ($StartPhase -gt 3) { $need += 'DC-01' }
    if ($StartPhase -gt 4) { $need += 'DC-02' }
    if ($StartPhase -gt 5) { $need += @($HvHosts | ForEach-Object { $_.Name }) + $VmmVM }
    $started = @()
    foreach ($n in $need) {
        if ("$((Get-VM -Name $n).State)" -eq 'Running') { continue }
        Write-Step "$n mati, dinyalakan..."
        Start-VM -Name $n
        if ($n -eq 'DC-01') { Wait-VMReady -VMName $n -Cred $DomainCred } elseif ($n -ne 'RTR-01') { $started += $n }
    }
    foreach ($n in $started) { Wait-VMReady -VMName $n -Cred $DomainCred }
}

# ================================================================= FASE 1
if ($StartPhase -le 1) {
    Write-Phase 1 'Golden Image, switch, VM'
    # Setup-LabHost.ps1: Golden Image dari ISO, switch, VM.
    $global:LASTEXITCODE = 0
    & "$PSScriptRoot\Setup-LabHost.ps1" -WindowsIsoPath $WindowsIsoPath -AlpineIsoPath $AlpineIsoPath `
        -LabPath $LabPath -GoldenVhdPath $GoldenVhd
    # Kode 99 = pemeriksaan Setup-LabHost.ps1 menemukan masalah (sudah ditampilkan) dan tidak mengubah apa pun.
    if ($LASTEXITCODE -eq 99) { throw 'Pemeriksaan laptop belum lulus. Perbaiki masalah di atas, lalu jalankan perintah yang sama lagi.' }

    foreach ($name in $WindowsVMs) {
        $vhd = (Get-VMHardDiskDrive -VMName $name | Where-Object Path -like '*-OS.vhdx').Path
        Write-Step "unattend.xml -> $name"
        $disk = Mount-VHD -Path $vhd -Passthru | Get-Disk
        try {
            $part = Get-Partition -DiskNumber $disk.Number | Where-Object { $_.Type -eq 'Basic' -and $_.Size -gt 10GB } | Select-Object -First 1
            if (-not $part.DriveLetter) { $part | Add-PartitionAccessPath -AssignDriveLetter; $part = Get-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber }
            $panther = "$($part.DriveLetter):\Windows\Panther"
            New-Item $panther -ItemType Directory -Force | Out-Null
            Set-Content -Path "$panther\unattend.xml" -Value (New-UnattendXml $name) -Encoding UTF8
        } finally { Dismount-VHD -Path $vhd }
    }
}

# ================================================================= FASE 2
if ($StartPhase -le 2) {
    Write-Phase 2 'NAT sementara, server file, RTR-01'
    $ifA = 'vEthernet (vSW-SiteA)'
    if (-not (Get-NetIPAddress -InterfaceAlias $ifA -IPAddress $LaptopIP -ErrorAction SilentlyContinue)) {
        New-NetIPAddress -InterfaceAlias $ifA -IPAddress $LaptopIP -PrefixLength 24 | Out-Null
    }
    if (-not (Get-NetNat -Name 'LabTempNat' -ErrorAction SilentlyContinue)) {
        try { New-NetNat -Name 'LabTempNat' -InternalIPInterfaceAddressPrefix '10.10.10.0/24' | Out-Null }
        catch { Write-Warning "New-NetNat gagal ($($_.Exception.Message)). Hapus NAT lain (Get-NetNat) lalu ulangi fase 2." ; throw }
    }
    $rtrDvd = Get-VMDvdDrive -VMName 'RTR-01'
    if ($rtrDvd.Path) {
        # ISO masih terpasang = instalasi belum selesai (skrip instal mematikan VM, lalu ISO dilepas di bawah).
        # Jadi aman dimatikan paksa dan diulang; setup-alpine menghapus disk sebelum menginstal.
        if ("$((Get-VM -Name 'RTR-01').State)" -ne 'Off') { Stop-VM -Name 'RTR-01' -TurnOff -Force }
        Start-LabFileServer
        Start-VM -Name 'RTR-01'
        $mac = (Get-VMNetworkAdapter -VMName 'RTR-01' -Name 'SiteA').MacAddress -replace '(..)(?!$)', '$1:'
        Write-Host @"

  Buka konsol RTR-01 (vmconnect localhost RTR-01). Login: root (tanpa password). Ketik 3 baris ini:

    ip link set eth0 up; ip addr add 10.10.10.1/24 dev eth0; ip route add default via $LaptopIP
    echo nameserver 1.1.1.1 > /etc/resolv.conf
    wget -qO /tmp/i.sh http://${LaptopIP}:$FilePort/rtr-01-install.sh && sh /tmp/i.sh

  Cek dulu dengan 'ip link': eth0 harus punya MAC $($mac.ToLower()). Jika itu eth1, ganti eth0 dengan eth1
  di baris pertama. Skrip instal mengenali sendiri NIC Site A dari alamat 10.10.10.1.
  Alpine terinstal ke disk, lalu RTR-01 mati sendiri. Setelah itu skrip ini melanjutkan otomatis.
"@ -ForegroundColor Yellow
        Write-Step 'menunggu RTR-01 mati setelah instalasi...'
        $deadline = (Get-Date).AddMinutes(30)
        while ("$((Get-VM -Name 'RTR-01').State)" -ne 'Off') {
            if ((Get-Date) -gt $deadline) { Stop-LabFileServer; throw 'RTR-01 belum mati 30 menit setelah instalasi dimulai. Cek konsol RTR-01.' }
            Start-Sleep 10
        }
        Stop-LabFileServer
        Write-Step 'lepas ISO, boot dari disk...'
        $rtrDvd | Set-VMDvdDrive -Path $null
        Set-VMFirmware -VMName 'RTR-01' -FirstBootDevice (Get-VMHardDiskDrive -VMName 'RTR-01')
    } else { Write-Step 'RTR-01 sudah terinstal di disk.' }
    if ("$((Get-VM -Name 'RTR-01').State)" -ne 'Running') { Start-VM -Name 'RTR-01' }
    Write-Step 'menunggu RTR-01 (10.10.10.1)...'
    $deadline = (Get-Date).AddMinutes(5)
    while (-not (Test-Connection 10.10.10.1 -Count 1 -Quiet)) {
        if ((Get-Date) -gt $deadline) { throw 'Laptop tidak bisa ping 10.10.10.1 5 menit setelah RTR-01 boot dari disk. Cek konsol RTR-01: ip addr.' }
        Start-Sleep 5
    }
    Write-Host '  RTR-01 hidup dari disk: 10.10.10.1 / 10.20.20.1' -ForegroundColor Green
}

# ================================================================= FASE 3
if ($StartPhase -le 3) {
    Write-Phase 3 'DC-01: forest vdc.lab'
    Start-VM -Name 'DC-01'
    if ($StartPhase -gt 1 -and (Test-VMIsDC 'DC-01')) {
        Write-Step 'DC-01 sudah menjadi domain controller vdc.lab, promosi dilewati.'
    } else {
        Wait-VMReady -VMName 'DC-01' -Cred $LocalCred
        Invoke-VM 'DC-01' $LocalCred $SetIpBlock -ArgumentList '10.10.10.10', '10.10.10.1', @('127.0.0.1'), $null
        Write-Step 'instal AD DS + promosi forest (server restart otomatis)...'
        try {
            Invoke-VM 'DC-01' $LocalCred {
                param($pw)
                Install-WindowsFeature AD-Domain-Services, DNS -IncludeManagementTools | Out-Null
                Install-ADDSForest -DomainName 'vdc.lab' -DomainNetbiosName 'VDC' -InstallDns `
                    -SafeModeAdministratorPassword (ConvertTo-SecureString $pw -AsPlainText -Force) -Force -WarningAction SilentlyContinue | Out-Null
            } -ArgumentList $Pw
        } catch { Write-Step "sesi terputus karena restart (normal): $($_.Exception.Message)" }
        Start-Sleep -Seconds 60
    }
    Wait-VMReady -VMName 'DC-01' -Cred $DomainCred
    Write-Step 'menunggu layanan AD siap...'
    Invoke-VM 'DC-01' $DomainCred { for ($i = 0; $i -lt 60; $i++) { try { Get-ADDomain | Out-Null; return } catch { Start-Sleep 10 } }; throw 'AD belum siap.' }
}

# ================================================================= FASE 4
if ($StartPhase -le 4) {
    Write-Phase 4 'Sites & akun; DC-02'
    if ($StartPhase -eq 4) {   # DC-01 mungkin baru dinyalakan; layanan AD menjawab beberapa saat setelah login bisa
        Write-Step 'menunggu layanan AD siap...'
        Invoke-VM 'DC-01' $DomainCred { for ($i = 0; $i -lt 60; $i++) { try { Get-ADDomain | Out-Null; return } catch { Start-Sleep 10 } }; throw 'AD belum siap.' }
    }
    Invoke-VM 'DC-01' $DomainCred {
        param($pw)
        $ErrorActionPreference = 'Stop'
        $domainDn = (Get-ADDomain).DistinguishedName
        $def = Get-ADReplicationSite -Filter "Name -eq 'Default-First-Site-Name'"
        if ($def) { Get-ADObject -Identity $def.DistinguishedName | Rename-ADObject -NewName 'Site-A-DC' }
        if (-not (Get-ADReplicationSite -Filter "Name -eq 'Site-B-DRC'")) { New-ADReplicationSite -Name 'Site-B-DRC' }
        # Yang sudah ada dilewati, agar fase ini aman diulang.
        if (-not (Get-ADReplicationSubnet -Filter "Name -eq '10.10.10.0/24'")) { New-ADReplicationSubnet -Name '10.10.10.0/24' -Site 'Site-A-DC' -ErrorAction SilentlyContinue }
        if (-not (Get-ADReplicationSubnet -Filter "Name -eq '10.20.20.0/24'")) { New-ADReplicationSubnet -Name '10.20.20.0/24' -Site 'Site-B-DRC' -ErrorAction SilentlyContinue }
        $link = Get-ADReplicationSiteLink -Identity 'DEFAULTIPSITELINK' -Properties SitesIncluded
        $included = @($link.SitesIncluded | ForEach-Object { ($_ -split ',')[0] -replace '^CN=' })
        if ('Site-B-DRC' -notin $included) { Set-ADReplicationSiteLink -Identity 'DEFAULTIPSITELINK' -SitesIncluded @{ Add = 'Site-B-DRC' } }
        Set-ADReplicationSiteLink -Identity 'DEFAULTIPSITELINK' -Replace @{ options = 1 }
        if (-not (Get-ADUser -Filter "SamAccountName -eq 'svc-vmm'")) {
            New-ADUser -Name 'svc-vmm' -SamAccountName 'svc-vmm' -AccountPassword (ConvertTo-SecureString $pw -AsPlainText -Force) -Enabled $true -PasswordNeverExpires $true -Description 'Akun layanan SCVMM'
        }
        # Run As untuk mengelola host. VMM menolak akun layanannya sendiri untuk host (Error ID 10421).
        if (-not (Get-ADUser -Filter "SamAccountName -eq 'svc-vmmhost'")) {
            New-ADUser -Name 'svc-vmmhost' -SamAccountName 'svc-vmmhost' -AccountPassword (ConvertTo-SecureString $pw -AsPlainText -Force) -Enabled $true -PasswordNeverExpires $true -Description 'Run As SCVMM untuk host Hyper-V'
        }
        $dkm = "CN=VMMDKM,$domainDn"
        if (-not (Get-ADObject -Filter "DistinguishedName -eq '$dkm'")) { New-ADObject -Name 'VMMDKM' -Type container -Path $domainDn }
        dsacls $dkm /G 'VDC\svc-vmm:GA' /I:T | Out-Null
    } -ArgumentList $Pw

    Start-VM -Name 'DC-02'
    if ($StartPhase -gt 1 -and (Test-VMIsDC 'DC-02')) {
        Write-Step 'DC-02 sudah menjadi domain controller vdc.lab, promosi dilewati.'
    } else {
        Wait-VMReady -VMName 'DC-02' -Cred $LocalCred
        Invoke-VM 'DC-02' $LocalCred $SetIpBlock -ArgumentList '10.20.20.10', '10.20.20.1', @('10.10.10.10'), $null
        $reach = Invoke-VM 'DC-02' $LocalCred { (Test-NetConnection 10.10.10.10 -Port 389 -WarningAction SilentlyContinue).TcpTestSucceeded }
        if (-not $reach) { throw 'DC-02 tidak bisa mencapai DC-01 (10.10.10.10:389). Cek routing RTR-01 (fase 2).' }
        Write-Step 'promosi DC-02 (restart otomatis)...'
        try {
            Invoke-VM 'DC-02' $LocalCred {
                param($pw)
                $s = ConvertTo-SecureString $pw -AsPlainText -Force
                Install-WindowsFeature AD-Domain-Services, DNS -IncludeManagementTools | Out-Null
                Install-ADDSDomainController -DomainName 'vdc.lab' -SiteName 'Site-B-DRC' -InstallDns `
                    -Credential ([pscredential]::new('VDC\Administrator', $s)) -SafeModeAdministratorPassword $s -Force -WarningAction SilentlyContinue | Out-Null
            } -ArgumentList $Pw
        } catch { Write-Step "sesi terputus karena restart (normal): $($_.Exception.Message)" }
        Start-Sleep -Seconds 60
    }
    Wait-VMReady -VMName 'DC-02' -Cred $DomainCred
    Invoke-VM 'DC-02' $DomainCred { $a = (Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1).Name; Set-DnsClientServerAddress -InterfaceAlias $a -ServerAddresses 10.20.20.10, 10.10.10.10 }
    Invoke-VM 'DC-01' $DomainCred { $a = (Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1).Name; Set-DnsClientServerAddress -InterfaceAlias $a -ServerAddresses 10.10.10.10, 10.20.20.10 }
}

# ================================================================= FASE 5
if ($StartPhase -le 5) {
    Write-Phase 5 'Host Hyper-V, SET, join domain; SCVMM-01'
    # Akun SCVMM harus admin lokal di setiap host. Dijalankan juga di host yang sudah join, kalau-kalau run
    # sebelumnya terputus tepat setelah join.
    $HostAdminBlock = {
        foreach ($m in 'VDC\svc-vmm', 'VDC\svc-vmmhost') {
            if (-not (Get-LocalGroupMember -Group Administrators | Where-Object Name -eq $m)) { Add-LocalGroupMember -Group Administrators -Member $m }
        }
    }
    foreach ($h in $HvHosts) {
        $n = $h.Name
        Start-VM -Name $n -ErrorAction SilentlyContinue
        if (Test-VMDomainJoined $n) { Write-Step "$n sudah join domain, dilewati."; Invoke-VM $n $DomainCred $HostAdminBlock; continue }

        Write-Step "${n}: nama NIC + role Hyper-V"
        Invoke-VM $n $LocalCred {
            foreach ($a in Get-NetAdapter -Physical) {
                $hv = (Get-NetAdapterAdvancedProperty -Name $a.Name -DisplayName 'Hyper-V Network Adapter Name' -ErrorAction SilentlyContinue).DisplayValue
                if ($hv -and $a.Name -ne $hv) { Rename-NetAdapter -Name $a.Name -NewName $hv }
            }
            if ((Get-NetAdapter -Name 'Uplink-1', 'Uplink-2' -ErrorAction SilentlyContinue | Measure-Object).Count -ne 2) { throw 'Uplink-1/Uplink-2 tidak ditemukan.' }
            Install-WindowsFeature Hyper-V -IncludeManagementTools | Out-Null
        }
        Restart-VMGuest -VMName $n -WaitCred $LocalCred
        # Role Hyper-V bisa restart dua kali: ulangi sampai layanan vmms berjalan.
        $vmmsOk = $false
        for ($i = 0; $i -lt 30 -and -not $vmmsOk; $i++) {
            # Siap = vmms jalan DAN antarmuka WMI Hyper-V (root\virtualization\v2) sudah menjawab.
            # vmms bisa sudah Running sebelum WMI siap; New-VMSwitch butuh WMI.
            try {
                $vmmsOk = Invoke-VM $n $LocalCred {
                    if ((Get-Service vmms -ErrorAction SilentlyContinue).Status -ne 'Running') { return $false }
                    try { Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemManagementService -ErrorAction Stop | Out-Null; $true }
                    catch { $false }
                }
            } catch {}
            if (-not $vmmsOk) { Start-Sleep 20 }
        }
        if (-not $vmmsOk) { throw "Hyper-V di $n belum siap (vmms/WMI) setelah 10 menit." }

        Write-Step "${n}: SET-vSwitch + IP $($h.IP)"
        Invoke-VM $n $LocalCred {
            if (-not (Get-VMSwitch -Name 'SET-vSwitch' -ErrorAction SilentlyContinue)) {
                New-VMSwitch -Name 'SET-vSwitch' -NetAdapterName 'Uplink-1', 'Uplink-2' -EnableEmbeddedTeaming $true -AllowManagementOS $true | Out-Null
            }
            Set-VMSwitchTeam -Name 'SET-vSwitch' -LoadBalancingAlgorithm Dynamic
            Start-Sleep 10
        }
        Invoke-VM $n $LocalCred $SetIpBlock -ArgumentList $h.IP, $h.GW, $h.DNS, 'vEthernet (SET-vSwitch)'

        Write-Step "${n}: join vdc.lab"
        Invoke-VM $n $LocalCred $JoinBlock -ArgumentList $Pw
        Restart-VMGuest -VMName $n -WaitCred $DomainCred
        Invoke-VM $n $DomainCred $HostAdminBlock
    }

    $n = 'SCVMM-01'
    Start-VM -Name $n -ErrorAction SilentlyContinue
    if (-not (Test-VMDomainJoined $n)) {
        Invoke-VM $n $LocalCred { $p = Get-Partition -DriveLetter C; $max = (Get-PartitionSupportedSize -DriveLetter C).SizeMax; if ($p.Size -lt $max - 1MB) { Resize-Partition -DriveLetter C -Size $max } }
        Invoke-VM $n $LocalCred $SetIpBlock -ArgumentList '10.20.20.40', '10.20.20.1', @('10.20.20.10', '10.10.10.10'), $null
        Invoke-VM $n $LocalCred $JoinBlock -ArgumentList $Pw
        Restart-VMGuest -VMName $n -WaitCred $DomainCred
    }
    # Akun layanan VMM harus admin lokal di server VMM.
    Invoke-VM $n $DomainCred { if (-not (Get-LocalGroupMember -Group Administrators | Where-Object Name -eq 'VDC\svc-vmm')) { Add-LocalGroupMember -Group Administrators -Member 'VDC\svc-vmm' } }
}

if ($StartPhase -le 6) {
    foreach ($n in @($HvHosts.Name) + 'SCVMM-01') {
        if (-not (Test-VMDomainJoined $n)) { throw "$n belum join domain vdc.lab. Jalankan ulang dengan -StartPhase 5." }
    }
    Write-Step 'semua host + SCVMM-01 sudah join domain (dicek PartOfDomain).'
}

# ================================================================= FASE 6
if ($StartPhase -le 6) {
    Write-Phase 6 'iSCSI Target + initiator'
    Invoke-VM 'DC-01' $DomainCred {
        $ErrorActionPreference = 'Stop'
        Install-WindowsFeature FS-iSCSITarget-Server -IncludeManagementTools | Out-Null
        $raw = Get-Disk | Where-Object PartitionStyle -eq 'RAW' | Select-Object -First 1
        if ($raw) { $raw | Initialize-Disk -PartitionStyle GPT -PassThru | New-Partition -DriveLetter E -UseMaximumSize | Format-Volume -FileSystem NTFS -NewFileSystemLabel iSCSI -Confirm:$false | Out-Null }
        New-Item 'E:\iSCSI' -ItemType Directory -Force | Out-Null
        $luns = @(@{ P = 'E:\iSCSI\LUN-Quorum.vhdx'; S = 1GB }, @{ P = 'E:\iSCSI\LUN-CSV-01.vhdx'; S = 40GB })
        foreach ($l in $luns) { if (-not (Get-IscsiVirtualDisk -Path $l.P -ErrorAction SilentlyContinue)) { New-IscsiVirtualDisk -Path $l.P -SizeBytes $l.S | Out-Null } }
        if (-not (Get-IscsiServerTarget -TargetName 'CLU-SITEA' -ErrorAction SilentlyContinue)) {
            New-IscsiServerTarget -TargetName 'CLU-SITEA' -InitiatorIds 'IPAddress:10.10.10.21', 'IPAddress:10.10.10.22' | Out-Null
        }
        foreach ($l in $luns) { Add-IscsiVirtualDiskTargetMapping -TargetName 'CLU-SITEA' -Path $l.P -ErrorAction SilentlyContinue }
    }
    foreach ($h in $HvHosts | Where-Object { $_.Name -ne 'HV-DRC-01' }) {
        $n = $h.Name
        Confirm-HostNetwork $h
        $need = Invoke-VM $n $DomainCred { if (-not (Get-WindowsFeature Multipath-IO).Installed) { Install-WindowsFeature Multipath-IO | Out-Null; $true } else { $false } }
        if ($need) { Restart-VMGuest -VMName $n -WaitCred $DomainCred }
        Confirm-HostNetwork $h
        Invoke-VM $n $DomainCred {
            param([string[]]$ids)
            $ErrorActionPreference = 'Stop'
            Enable-MSDSMAutomaticClaim -BusType iSCSI | Out-Null
            # Daftar MPIO yang nanti ditulis VMM, diisi SEBELUM disk iSCSI terhubung (lihat $VmmMpioIds di atas).
            $have = @(Get-MSDSMSupportedHW | ForEach-Object { "$($_.VendorId)|$($_.ProductId)" })
            foreach ($i in $ids) { if ($have -notcontains $i) { $v, $p = $i -split '\|', 2; New-MSDSMSupportedHW -VendorId $v -ProductId $p | Out-Null } }
            Set-Service MSiSCSI -StartupType Automatic; Start-Service MSiSCSI
            if (-not (Get-IscsiTargetPortal | Where-Object TargetPortalAddress -eq '10.10.10.10')) { New-IscsiTargetPortal -TargetPortalAddress 10.10.10.10 | Out-Null }
            Get-IscsiTarget | Where-Object { -not $_.IsConnected } | Connect-IscsiTarget -IsPersistent $true -IsMultipathEnabled $true | Out-Null
            Install-WindowsFeature Failover-Clustering -IncludeManagementTools | Out-Null
            "$($env:COMPUTERNAME): $((Get-Disk | Where-Object BusType -eq 'iSCSI').Count) disk iSCSI"
        } -ArgumentList (, $VmmMpioIds)
    }
}

# ================================================================= FASE 7
if ($StartPhase -le 7) {
    Write-Phase 7 'Cluster CLU-SITEA'
    foreach ($h in $HvHosts) { Confirm-HostNetwork $h }
    Invoke-VM 'HV-NODE-01' $DomainCred {
        Get-Disk | Where-Object { $_.BusType -eq 'iSCSI' -and $_.PartitionStyle -eq 'RAW' } | ForEach-Object {
            $label = if ($_.Size -le 2GB) { 'Quorum' } else { 'CSV01' }
            Set-Disk -Number $_.Number -IsOffline $false
            Initialize-Disk -Number $_.Number -PartitionStyle GPT
            New-Partition -DiskNumber $_.Number -UseMaximumSize | Format-Volume -FileSystem NTFS -NewFileSystemLabel $label -Confirm:$false | Out-Null
        }
    }
    Write-Step 'validasi + buat cluster (5-15 menit)...'
    Invoke-VMAsDomainAdmin -VMName 'HV-NODE-01' -Body @'
$nodes = 'HV-NODE-01', 'HV-NODE-02'
# Semua perintah cluster di bawah memakai cluster LOKAL (node ini anggotanya), bukan nama CLU-SITEA,
# karena nama itu bisa belum terdaftar di DNS sesaat setelah dibuat ("No such host is known").
if (-not (Get-Cluster -ErrorAction SilentlyContinue)) {
    Test-Cluster -Node $nodes -WarningAction SilentlyContinue | Out-Null
    New-Cluster -Name CLU-SITEA -Node $nodes -StaticAddress 10.10.10.30 -NoStorage -WarningAction SilentlyContinue | Out-Null
}
for ($i = 0; $i -lt 30 -and -not (Get-Cluster -ErrorAction SilentlyContinue); $i++) { Start-Sleep 10 }
$avail = Get-ClusterAvailableDisk
$q = $avail | Where-Object Size -le 2GB
$c = $avail | Where-Object Size -gt 2GB
if ($q) { $r = $q | Add-ClusterDisk; $r.Name = 'Disk-Quorum'; Set-ClusterQuorum -DiskWitness 'Disk-Quorum' | Out-Null }
if ($c) { $r = $c | Add-ClusterDisk; $r.Name = 'Disk-CSV01'; Add-ClusterSharedVolume -Name 'Disk-CSV01' | Out-Null }
Get-ClusterNode | Format-Table Name, State
Get-ClusterQuorum | Format-List QuorumResource
Get-ClusterSharedVolume | Format-Table Name, State, OwnerNode
'@
}

# ================================================================= FASE 8
if ($WithSCVMM -and $StartPhase -le 8) {
    Write-Phase 8 'SCVMM-01: media instalasi, ADK + WinPE, SQL Server 2022'
    $sqlIsoName = Split-Path $SqlIsoPath -Leaf
    $ramGB      = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
    $sqlMaxMB   = if ($ramGB -ge 48) { 4096 } else { 2048 }   # 32 GB -> 2048, 64 GB -> 4096 (lihat SQL-MaxMemory.ps1)

    # --- layout offline ADK + WinPE (di laptop, sekali; butuh internet laptop). Ukurannya tidak diumumkan Microsoft,
    #     jadi jumlah yang sudah diunduh ditampilkan berkala.
    foreach ($item in @(@{ Exe = $AdkSetupPath; Dir = $AdkLayoutDir }, @{ Exe = $AdkWinPESetupPath; Dir = $WinPELayoutDir })) {
        $dir = $item.Dir; $leaf = Split-Path $item.Exe -Leaf
        # .layout-started = unduhan skrip ini pernah terputus; .layout-ok = layout buatan skrip ini.
        $ours = (Test-Path "$dir\.layout-started") -or (Test-Path "$dir\.layout-ok")
        $why  = if (Test-Path "$dir\.layout-started") { 'unduhan sebelumnya terputus' }
                elseif (Test-Path $dir) { Test-AdkLayout $dir $item.Exe } else { 'belum ada' }
        if (-not $why) {
            Write-Step "layout $leaf sudah lengkap, dipakai lagi: $dir"
            if (-not (Test-Path "$dir\.layout-ok")) { Set-Content "$dir\.layout-ok" (Get-Date -Format s) }
            continue
        }
        if (Test-Path $dir) {
            if ($ours -or -not (Get-ChildItem $dir -Force)) { Write-Step "layout $leaf di $dir tidak dipakai ($why); diunduh ulang."; Remove-Item $dir -Recurse -Force }
            else { throw "$dir sudah ada tetapi tidak lengkap ($why), dan bukan buatan skrip ini. Pindahkan/hapus folder itu, lalu ulangi." }
        }
        New-Item $dir -ItemType Directory -Force | Out-Null
        Set-Content "$dir\.layout-started" (Get-Date -Format s)
        Write-Step "$leaf /layout -> $dir (mengunduh dari internet)..."
        $p = Start-Process -FilePath $item.Exe -ArgumentList '/quiet', '/layout', "`"$dir`"" -PassThru
        $null = $p.Handle   # agar ExitCode terbaca setelah proses selesai (Windows PowerShell 5.1)
        while (-not $p.HasExited) {
            Start-Sleep 30
            Write-Host ("    {0:HH:mm:ss}  {1}: {2:N2} GB" -f (Get-Date), $leaf, ((Get-FolderBytes $dir) / 1GB)) -ForegroundColor DarkGray
        }
        if ($p.ExitCode -ne 0) { throw "$leaf /layout gagal (kode $($p.ExitCode)). Cek internet laptop; log ADK ada di $env:TEMP." }
        if (-not (Test-Path "$dir\$leaf")) { Copy-Item $item.Exe $dir }
        $why = Test-AdkLayout $dir $item.Exe
        if ($why) { throw "$leaf /layout selesai tetapi layout tidak lengkap: $why. Jalankan ulang skrip (folder ini akan diunduh ulang)." }
        Remove-Item "$dir\.layout-started" -Force
        Set-Content "$dir\.layout-ok" (Get-Date -Format s)
        Write-Step ("layout {0}: {1:N2} GB" -f $leaf, ((Get-FolderBytes $dir) / 1GB))
    }

    # --- disk media (VHDX): semua installer untuk SCVMM-01 (VM lab tidak punya internet)
    if (Test-Path "$MediaVhd.ok") { Write-Step 'disk media sudah ada.' }
    else {
        Remove-GuestMedia
        if (Test-Path $MediaVhd) { Dismount-VHD -Path $MediaVhd -ErrorAction SilentlyContinue; Remove-Item $MediaVhd -Force }
        $need   = (Get-Item $SqlIsoPath).Length + (Get-FolderBytes $AdkLayoutDir) + (Get-FolderBytes $WinPELayoutDir) + (Get-FolderBytes $VmmSetupDir)
        $sizeGB = [math]::Max(10, [math]::Ceiling($need * 1.15 / 1GB) + 2)
        $free   = [math]::Round((Get-PSDrive (Split-Path $LabPath -Qualifier).TrimEnd(':')).Free / 1GB)
        if ($free -lt $sizeGB + 10) { throw "Ruang kosong di $(Split-Path $LabPath -Qualifier) hanya $free GB; disk media butuh ~$sizeGB GB (+10 GB cadangan)." }
        Write-Step "membuat disk media $sizeGB GB (dynamic) dan menyalin installer..."
        New-VHD -Path $MediaVhd -SizeBytes ($sizeGB * 1GB) -Dynamic | Out-Null
        $disk = Mount-VHD -Path $MediaVhd -Passthru | Get-Disk
        try {
            Initialize-Disk -Number $disk.Number -PartitionStyle GPT
            $part = New-Partition -DiskNumber $disk.Number -UseMaximumSize -AssignDriveLetter
            $part | Format-Volume -FileSystem NTFS -NewFileSystemLabel $MediaLabel -Confirm:$false | Out-Null
            $L = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber).DriveLetter
            New-Item "${L}:\SQL", "${L}:\scripts" -ItemType Directory -Force | Out-Null
            Copy-Item $SqlIsoPath "${L}:\SQL\$sqlIsoName"
            Copy-Item $AdkLayoutDir "${L}:\ADK" -Recurse
            Copy-Item $WinPELayoutDir "${L}:\WinPE" -Recurse
            Copy-Item $VmmSetupDir "${L}:\VMM" -Recurse
            # Nama 01-SQL-MaxMemory.ps1 di disk media dipertahankan: disk media yang sudah ada (.ok) dipakai ulang.
            Copy-Item (Join-Path $PSScriptRoot 'SQL-MaxMemory.ps1') "${L}:\scripts\01-SQL-MaxMemory.ps1"
        } finally { Dismount-VHD -Path $MediaVhd }
        Set-Content "$MediaVhd.ok" (Get-Date -Format s)
    }
    $G = Get-GuestMediaDrive
    Write-Step "disk media di ${VmmVM}: ${G}:"

    # --- prasyarat di SCVMM-01: ruang disk, RAM, nama & WinRM host (VMM menghubungi host lewat jaringan)
    # Nama CLU-SITEA didaftarkan di DNS sisi Site A saat fase 7; DC-02 (DNS utama SCVMM-01) baru menerimanya setelah
    # replikasi AD. Jawaban "tidak ada" juga disimpan di cache klien DNS SCVMM-01. Jadi: ulangi hingga 10 menit,
    # kosongkan cache sebelum tiap percobaan.
    $r = Invoke-VM $VmmVM $DomainCred {
        $deadline = (Get-Date).AddMinutes(10)
        do {
            Clear-DnsClientCache
            $out = foreach ($h in 'HV-NODE-01', 'HV-NODE-02', 'HV-DRC-01', 'CLU-SITEA') {
                $fq = "$h.vdc.lab"
                $ip = try { @(Resolve-DnsName $fq -Type A -ErrorAction Stop | Where-Object IPAddress)[0].IPAddress } catch { $null }
                $wr = if ($ip) { [bool](Test-NetConnection $fq -Port 5985 -WarningAction SilentlyContinue).TcpTestSucceeded } else { $false }
                "$fq|$ip|$wr"
            }
            $ok = -not ($out | Where-Object { $_ -notmatch '\|True$' })
            if (-not $ok) { Start-Sleep 30 }
        } until ($ok -or (Get-Date) -gt $deadline)
        [pscustomobject]@{ FreeC = [math]::Round((Get-PSDrive C).Free / 1GB); MemGB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1); Checks = @($out) }
    }
    Write-Step "SCVMM-01: C: kosong $($r.FreeC) GB, RAM terlihat $($r.MemGB) GB"
    $bad = @($r.Checks | Where-Object { $_ -notmatch '\|True$' })
    if ($bad) { throw "Dari SCVMM-01 tidak bisa resolve/mencapai WinRM: $($bad -join '; '). Cek RTR-01 dan DNS." }
    if ($r.FreeC -lt 20) { throw "C: di SCVMM-01 hanya $($r.FreeC) GB kosong (butuh >= 20 GB untuk ADK + SQL + VMM)." }

    Write-Step 'Windows ADK (Deployment Tools) + WinPE add-on...'
    Invoke-VMAsDomainAdmin -VMName $VmmVM -TimeoutMin 60 -Body (@'
$kit = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\Assessment and Deployment Kit'
function Install-Kit($exe, $argList, $check, $label) {
    if (Test-Path $check) { "$label sudah terpasang."; return }
    $p = Start-Process -FilePath $exe -ArgumentList $argList -Wait -PassThru
    if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) { throw "$label gagal (kode $($p.ExitCode)). Log ADK: $env:TEMP" }
    if (-not (Test-Path $check)) { throw "$label selesai (kode $($p.ExitCode)) tetapi $check tidak ada." }
    "$label terpasang (kode $($p.ExitCode))."
}
Install-Kit '__G__:\ADK\adksetup.exe' '/quiet /norestart /ceip off /features OptionId.DeploymentTools' "$kit\Deployment Tools" 'ADK Deployment Tools'
Install-Kit '__G__:\WinPE\adkwinpesetup.exe' '/quiet /norestart /ceip off /features OptionId.WindowsPreinstallationEnvironment' "$kit\Windows Preinstallation Environment" 'ADK WinPE add-on'
'@).Replace('__G__', $G)

    Write-Step 'SQL Server 2022 (instance default MSSQLSERVER), senyap...'
    Invoke-VMAsDomainAdmin -VMName $VmmVM -TimeoutMin 60 -Body (@'
if (Get-Service MSSQLSERVER -ErrorAction SilentlyContinue) { 'SQL Server (MSSQLSERVER) sudah terpasang.' }
else {
    $iso = '__G__:\SQL\__ISO__'
    $img = Mount-DiskImage -ImagePath $iso -PassThru
    try {
        $d = ($img | Get-Volume).DriveLetter
        $a = '/Q /ACTION=Install /IACCEPTSQLSERVERLICENSETERMS /SUPPRESSPRIVACYSTATEMENTNOTICE /UpdateEnabled=False ' +
             '/FEATURES=SQLENGINE /INSTANCENAME=MSSQLSERVER /SQLSVCACCOUNT="NT Service\MSSQLSERVER" ' +
             '/SQLSYSADMINACCOUNTS="VDC\Administrator" "BUILTIN\Administrators" /TCPENABLED=1'
        $p = Start-Process -FilePath "${d}:\setup.exe" -ArgumentList $a -Wait -PassThru
        $sum = 'C:\Program Files\Microsoft SQL Server\160\Setup Bootstrap\Log\Summary.txt'
        if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) {
            if (Test-Path $sum) { Get-Content $sum -TotalCount 60 }
            throw "Setup SQL Server gagal (kode $($p.ExitCode)). Log: $sum"
        }
        "Setup SQL Server selesai (kode $($p.ExitCode))."
        if (Test-Path $sum) { Get-Content $sum -TotalCount 12 }
    } finally { Dismount-DiskImage -ImagePath $iso | Out-Null }
}
'@).Replace('__G__', $G).Replace('__ISO__', ($sqlIsoName -replace "'", "''"))
    Restart-VMGuest -VMName $VmmVM -WaitCred $DomainCred   # ADK/SQL bisa meminta restart (kode 3010)
    $G = Get-GuestMediaDrive
    Write-Step "max server memory -> $sqlMaxMB MB (01-SQL-MaxMemory.ps1)"
    Invoke-VMAsDomainAdmin -VMName $VmmVM -Body (@'
for ($i = 0; $i -lt 30 -and (Get-Service MSSQLSERVER).Status -ne 'Running'; $i++) { Start-Service MSSQLSERVER -ErrorAction SilentlyContinue; Start-Sleep 5 }
$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
if (-not (Get-Command sqlcmd -ErrorAction SilentlyContinue)) { throw 'sqlcmd tidak ditemukan setelah instalasi SQL Server.' }
& '__G__:\scripts\01-SQL-MaxMemory.ps1' -MaxMB __MAX__
$v = ((sqlcmd -S localhost -E -h -1 -W -Q "SET NOCOUNT ON; SELECT CAST(value_in_use AS int) FROM sys.configurations WHERE name = 'max server memory (MB)'") -join '').Trim()
"max server memory (value_in_use) = $v MB"
if ($v -ne '__MAX__') { throw 'max server memory belum __MAX__ MB.' }
'@).Replace('__G__', $G).Replace('__MAX__', "$sqlMaxMB")
}

# ================================================================= FASE 9
if ($WithSCVMM -and $StartPhase -le 9) {
    Write-Phase 9 'SCVMM 2025 (akun layanan VDC\svc-vmm, DKM VMMDKM)'
    $G = Get-GuestMediaDrive
    $ini = @"
[OPTIONS]
UserName=Administrator
CompanyName=VDC Lab
ProgramFiles=C:\Program Files\Microsoft System Center\Virtual Machine Manager
CreateNewSqlDatabase=1
SqlInstanceName=MSSQLSERVER
SqlDatabaseName=VirtualManagerDB
RemoteDatabaseImpersonation=0
SqlMachineName=$VmmVM
CreateNewLibraryShare=1
LibraryShareName=MSSCVMMLibrary
LibrarySharePath=C:\ProgramData\Virtual Machine Manager Library Files
LibraryShareDescription=Virtual Machine Manager Library Files
SQMOptIn=0
MUOptIn=0
VmmServiceLocalAccount=0
TopContainerName=$DkmDn
HighlyAvailable=0
Upgrade=0
"@
    Invoke-VM $VmmVM $DomainCred { param($t) New-Item C:\LabTmp -ItemType Directory -Force | Out-Null; Set-Content C:\LabTmp\VMServer.ini $t -Encoding ASCII } -ArgumentList $ini
    Write-Step 'instal VMM senyap (15-40 menit)...'
    Invoke-VMAsDomainAdmin -VMName $VmmVM -TimeoutMin 90 -WithLabPassword -Body (@'
if (Get-Service SCVMMService -ErrorAction SilentlyContinue) { 'VMM sudah terpasang.' }
else {
    $a = '/server /i /f C:\LabTmp\VMServer.ini /VmmServiceDomain VDC /VmmServiceUserName svc-vmm /VmmServiceUserPassword "' + $LabPw + '" /IACCEPTSCEULA'
    $p = Start-Process -FilePath '__G__:\VMM\setup.exe' -ArgumentList $a -Wait -PassThru
    "setup.exe VMM selesai (kode $($p.ExitCode))."
    # Jika setup.exe kembali sebelum instalasi selesai: tunggu layanan muncul.
    for ($i = 0; $i -lt 45 -and -not (Get-Service SCVMMService -ErrorAction SilentlyContinue); $i++) { Start-Sleep 20 }
    if (-not (Get-Service SCVMMService -ErrorAction SilentlyContinue)) {
        $log = @(Get-ChildItem 'C:\ProgramData\VMMLogs' -Filter *.log -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)[0]
        if ($log) { "--- $($log.FullName) (60 baris terakhir) ---"; Get-Content $log.FullName -Tail 60 }
        throw 'Layanan SCVMMService tidak ada setelah setup VMM. Lihat C:\ProgramData\VMMLogs di SCVMM-01.'
    }
}
for ($i = 0; $i -lt 40 -and (Get-Service SCVMMService).Status -ne 'Running'; $i++) { Start-Service SCVMMService -ErrorAction SilentlyContinue; Start-Sleep 15 }
$svc = Get-CimInstance Win32_Service -Filter "Name='SCVMMService'"
"SCVMMService: $($svc.State), akun $($svc.StartName)"
if ($svc.State -ne 'Running') { throw 'SCVMMService tidak Running.' }
'@).Replace('__G__', $G)
    Invoke-VMAsDomainAdmin -VMName $VmmVM -Body ($VmmModuleLine + "`r`n'Koneksi ke VMM server OK.'")
    Remove-GuestMedia
    Write-Step "disk media dilepas dari $VmmVM."
}

# ================================================================= FASE 10
if ($WithSCVMM -and $StartPhase -le 10) {
    Write-Phase 10 'CLU-SITEA + HV-DRC-01 ke VMM (sebelum ada VM di cluster)'
    $nodes = 'HV-NODE-01', 'HV-NODE-02'
    if (Invoke-VM 'HV-NODE-01' $DomainCred { [bool](Get-ClusterGroup -Name 'VM-APP-01' -ErrorAction SilentlyContinue) }) {
        Write-Warning 'VM-APP-01 sudah ada di cluster; urutan "VMM sebelum workload" tidak berlaku pada run ini (daftar MPIO tetap mencegah).'
    }
    # Port agen VMM ke host: SMB 445/139, RPC 135, WinRM 5985 (learn.microsoft.com/system-center/vmm/plan-ports-protocols).
    foreach ($h in $HvHosts.Name) {
        Invoke-VM $h $DomainCred {
            foreach ($g in 'File and Printer Sharing', 'Windows Management Instrumentation (WMI)', 'Windows Remote Management') { Enable-NetFirewallRule -DisplayGroup $g -ErrorAction SilentlyContinue }
        }
    }
    # Pencegahan MPIO harus sudah ada (fase 6). Jika belum, berhenti: menambah cluster sekarang akan memutus jalur iSCSI.
    $before = @{}
    foreach ($n in $nodes) {
        $st = Invoke-VM $n $DomainCred {
            param([string[]]$ids)
            $have = @(Get-MSDSMSupportedHW | ForEach-Object { "$($_.VendorId)|$($_.ProductId)" })
            [pscustomobject]@{ Missing = @($ids | Where-Object { $have -notcontains $_ }); List = ($have -join ';'); Mark = Get-Date }
        } -ArgumentList (, $VmmMpioIds)
        if ($st.Missing.Count) { throw "${n}: daftar MPIO untuk VMM belum lengkap ($($st.Missing -join ', ')). Lab ini dibangun tanpa fase 6 versi baru; bangun ulang lab." }
        $before[$n] = $st
    }
    Write-Step 'daftar MPIO untuk VMM sudah ada di kedua node.'
    Write-Step 'Run As RA-vmm-host (VDC\svc-vmmhost), host group Site-A/Site-B, tambah host (agen VMM dipasang)...'
    Invoke-VMAsDomainAdmin -VMName $VmmVM -TimeoutMin 60 -WithLabPassword -Body ($VmmModuleLine + "`r`n" + @'
$ra = Get-SCRunAsAccount -Name 'RA-vmm-host' -ErrorAction SilentlyContinue
if (-not $ra) {
    $c  = New-Object System.Management.Automation.PSCredential('VDC\svc-vmmhost', (ConvertTo-SecureString $LabPw -AsPlainText -Force))
    $ra = New-SCRunAsAccount -Name 'RA-vmm-host' -Credential $c -Description 'VDC\svc-vmmhost untuk host Hyper-V'
    'Run As account RA-vmm-host dibuat.'
}
$root = Get-SCVMHostGroup | Where-Object { $_.Path -eq 'All Hosts' }
foreach ($g in 'Site-A', 'Site-B') {
    if (-not (Get-SCVMHostGroup | Where-Object { $_.Name -eq $g })) { New-SCVMHostGroup -Name $g -ParentHostGroup $root | Out-Null; "Host group $g dibuat." }
}
$hgA = Get-SCVMHostGroup | Where-Object { $_.Name -eq 'Site-A' }
$hgB = Get-SCVMHostGroup | Where-Object { $_.Name -eq 'Site-B' }
if (Get-SCVMHostCluster | Where-Object { $_.Name -like 'CLU-SITEA*' }) { 'CLU-SITEA sudah ada di VMM.' }
else { Add-SCVMHostCluster -Name 'CLU-SITEA.vdc.lab' -VMHostGroup $hgA -Credential $ra | Out-Null; 'CLU-SITEA ditambahkan.' }
if (Get-SCVMHost | Where-Object { $_.Name -like 'HV-DRC-01*' }) { 'HV-DRC-01 sudah ada di VMM.' }
else { Add-SCVMHost -ComputerName 'HV-DRC-01.vdc.lab' -VMHostGroup $hgB -Credential $ra | Out-Null; 'HV-DRC-01 ditambahkan.' }
'@)
    # Periksa storage setelah agen VMM terpasang: daftar MPIO tidak boleh berubah dan tidak boleh ada error disk.
    Start-Sleep 60
    $changed = @()
    foreach ($n in $nodes) {
        $after = Invoke-VM $n $DomainCred {
            param($mark)
            [pscustomobject]@{
                List   = (@(Get-MSDSMSupportedHW | ForEach-Object { "$($_.VendorId)|$($_.ProductId)" }) -join ';')
                Errors = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 140, 5120, 5142; StartTime = $mark } -ErrorAction SilentlyContinue).Count
                Csv    = "$(@(Get-ClusterSharedVolumeState | Where-Object { $_.Node -eq $env:COMPUTERNAME })[0].StateInfo)"
            }
        } -ArgumentList $before[$n].Mark
        Write-Step ("{0}: daftar MPIO {1}, error disk baru {2}, CSV {3}" -f $n, $(if ($after.List -eq $before[$n].List) { 'tidak berubah' } else { 'BERUBAH' }), $after.Errors, $after.Csv)
        if ($after.List -ne $before[$n].List -or $after.Errors -gt 0 -or $after.Csv -ne 'Direct') { $changed += $n }
    }
    # Jika VMM tetap mengubah MPIO/disk, Microsoft menyatakan host perlu restart. Belum ada VM di cluster,
    # jadi restart node satu per satu di sini aman; workload baru dibuat di fase 11.
    foreach ($n in $changed) {
        Write-Warning "${n}: VMM mengubah MPIO/storage; restart node (dokumentasi VMM: restart diperlukan setelah claim MPIO)."
        Restart-VMGuest -VMName $n -WaitCred $DomainCred
        $other = @($nodes | Where-Object { $_ -ne $n })[0]
        $deadline = (Get-Date).AddMinutes(10); $ok = $false
        while (-not $ok -and (Get-Date) -lt $deadline) {
            Start-Sleep 15
            try { $ok = Invoke-VM $other $DomainCred { param($x) "$((Get-ClusterNode -Name $x).State)" -eq 'Up' -and -not @(Get-ClusterSharedVolumeState | Where-Object { "$($_.StateInfo)" -ne 'Direct' }).Count } -ArgumentList $n } catch {}
        }
        if (-not $ok) { throw "$n belum Up dengan CSV Direct 10 menit setelah restart." }
    }
}

# ================================================================= FASE 11
if ($StartPhase -le 11) {
    Write-Phase 11 'VM-APP-01 di cluster'
    $s = New-PSSession -VMName 'HV-NODE-01' -Credential $DomainCred
    try {
        Invoke-Command -Session $s { New-Item 'C:\ClusterStorage\Volume1\ISO' -ItemType Directory -Force | Out-Null }
        if (-not (Invoke-Command -Session $s { Test-Path 'C:\ClusterStorage\Volume1\ISO\alpine.iso' })) {
            Write-Step 'menyalin ISO Alpine ke CSV...'
            Copy-Item -Path $AlpineIsoPath -Destination 'C:\ClusterStorage\Volume1\ISO\alpine.iso' -ToSession $s
        }
    } finally { Remove-PSSession $s }

    Invoke-VMAsDomainAdmin -VMName 'HV-NODE-01' -Body @'
$name = 'VM-APP-01'
if (-not (Get-VM -Name $name -ErrorAction SilentlyContinue)) {
    $vhd = "C:\ClusterStorage\Volume1\$name\$name.vhdx"
    New-Item -ItemType Directory -Path (Split-Path $vhd) -Force | Out-Null
    New-VHD -Path $vhd -SizeBytes 4GB -Dynamic | Out-Null
    New-VM -Name $name -Generation 2 -MemoryStartupBytes 256MB -VHDPath $vhd -Path C:\ClusterStorage\Volume1 -SwitchName 'SET-vSwitch' | Out-Null
    Set-VMMemory -VMName $name -DynamicMemoryEnabled $false
    Set-VMProcessor -VMName $name -Count 1
    Set-VMFirmware -VMName $name -EnableSecureBoot Off
    Add-VMDvdDrive -VMName $name -Path 'C:\ClusterStorage\Volume1\ISO\alpine.iso'
    Set-VMFirmware -VMName $name -FirstBootDevice (Get-VMDvdDrive -VMName $name)
    Set-VM -VMName $name -AutomaticCheckpointsEnabled $false
    Add-ClusterVirtualMachineRole -VMName $name | Out-Null
}
Start-VM -Name $name -ErrorAction SilentlyContinue
'VM-APP-01 menyala dari ISO.'
'@

    Start-LabFileServer

    Write-Host @"

  Buka konsol VM-APP-01: vmconnect localhost HV-NODE-01 -> login VDC\Administrator -> Hyper-V Manager
  -> klik dua kali VM-APP-01. Login: root (tanpa password). Ketik 3 baris ini:

    ip link set eth0 up; ip addr add 10.10.10.100/24 dev eth0; ip route add default via 10.10.10.1
    echo nameserver 1.1.1.1 > /etc/resolv.conf
    wget -qO /tmp/i.sh http://${LaptopIP}:$FilePort/vm-app-01-install.sh && sh /tmp/i.sh

  Alpine terinstal ke disk, lalu VM mati sendiri. Setelah itu skrip ini melanjutkan otomatis.
"@ -ForegroundColor Yellow

    Write-Step 'menunggu VM-APP-01 mati setelah instalasi...'
    Invoke-VM 'HV-NODE-01' $DomainCred {
        for ($i = 0; $i -lt 180; $i++) {
            if ("$((Get-VM -Name 'VM-APP-01').State)" -eq 'Off') { return }
            Start-Sleep 10
        }
        throw 'VM-APP-01 belum mati setelah 30 menit.'
    }

    Write-Step 'lepas ISO, boot dari disk; first-boot memasang hvtools + web (perlu internet lewat RTR-01)...'
    Invoke-VMAsDomainAdmin -VMName 'HV-NODE-01' -Body @'
Set-VMDvdDrive -VMName 'VM-APP-01' -Path $null
Set-VMFirmware -VMName 'VM-APP-01' -FirstBootDevice (Get-VMHardDiskDrive -VMName 'VM-APP-01')
Start-ClusterGroup -Name 'VM-APP-01' | Out-Null
'@
    Write-Step 'menunggu http://10.10.10.100 ...'
    $deadline = (Get-Date).AddMinutes(15); $up = $false
    while (-not $up -and (Get-Date) -lt $deadline) {
        try { $r = Invoke-WebRequest 'http://10.10.10.100' -UseBasicParsing -TimeoutSec 5; $up = $r.Content -match 'masih hidup' } catch { Start-Sleep 10 }
    }
    Stop-LabFileServer
    if (-not $up) { throw 'Halaman VM-APP-01 belum muncul. Di konsol VM-APP-01, cek: cat /var/log/firstboot.log. Setelah halamannya terbuka, lanjutkan dengan -StartPhase 12 (bukan 11).' }
    Write-Host '  VM-APP-01 hidup: http://10.10.10.100' -ForegroundColor Green
}

# ================================================================= FASE 12
if ($StartPhase -le 12) {
    Write-Phase 12 'Hyper-V Replica'
    foreach ($h in $HvHosts) { Confirm-HostNetwork $h }
    Invoke-VMAsDomainAdmin -VMName 'HV-NODE-01' -Body @'
if (-not (Get-ClusterGroup -Name 'CLU-SITEA-RB' -ErrorAction SilentlyContinue)) {
    Add-ClusterServerRole -Name 'CLU-SITEA-RB' -StaticAddress 10.10.10.31 | Out-Null
    Add-ClusterResource -Name 'Virtual Machine Replication Broker' -Type 'Virtual Machine Replication Broker' -Group 'CLU-SITEA-RB' | Out-Null
    Add-ClusterResourceDependency -Resource 'Virtual Machine Replication Broker' -Provider 'CLU-SITEA-RB' | Out-Null
}
Start-ClusterGroup -Name 'CLU-SITEA-RB' | Out-Null
Get-ClusterGroup -Name 'CLU-SITEA-RB' | Format-Table Name, State, OwnerNode
# Cluster juga Replica Server (arah balik HV-DRC-01 -> CLU-SITEA, untuk Reverse Replication / failback).
$store = 'C:\ClusterStorage\Volume1\Replica'
New-Item -ItemType Directory -Path $store -Force | Out-Null
$settings = @{ ReplicationEnabled = $true; AllowedAuthenticationType = 'Kerberos'; KerberosAuthenticationPort = 80
               ReplicationAllowedFromAnyServer = $true; DefaultStorageLocation = $store }
Set-VMReplicationServer @settings
foreach ($n in (Get-ClusterNode).Name) {
    Invoke-Command -ComputerName $n { Enable-NetFirewallRule -DisplayName 'Hyper-V Replica HTTP Listener (TCP-In)' }
    $s = Get-VMReplicationServer -ComputerName $n
    if (-not $s.ReplicationEnabled) { Set-VMReplicationServer -ComputerName $n @settings; $s = Get-VMReplicationServer -ComputerName $n }
    '{0}: ReplicationEnabled={1}, Auth={2}, Port={3}, AnyServer={4}, Store={5}' -f $n, $s.ReplicationEnabled,
        $s.AllowedAuthenticationType, $s.KerberosAuthenticationPort, $s.ReplicationAllowedFromAnyServer, $s.DefaultStorageLocation
}
'@
    Invoke-VM 'HV-DRC-01' $DomainCred {
        $ErrorActionPreference = 'Stop'
        $raw = Get-Disk | Where-Object PartitionStyle -eq 'RAW' | Select-Object -First 1
        if ($raw) { $raw | Initialize-Disk -PartitionStyle GPT -PassThru | New-Partition -DriveLetter R -UseMaximumSize | Format-Volume -FileSystem NTFS -NewFileSystemLabel Replica -Confirm:$false | Out-Null }
        New-Item 'R:\Replica' -ItemType Directory -Force | Out-Null
        Set-VMReplicationServer -ReplicationEnabled $true -AllowedAuthenticationType Kerberos -KerberosAuthenticationPort 80 -ReplicationAllowedFromAnyServer $true -DefaultStorageLocation 'R:\Replica'
        Enable-NetFirewallRule -DisplayName 'Hyper-V Replica HTTP Listener (TCP-In)'
    }
    Write-Step 'aktifkan replikasi + replikasi awal...'
    Invoke-VMAsDomainAdmin -VMName 'HV-NODE-01' -TimeoutMin 40 -Body @'
# Pastikan VM ada di node ini, supaya cmdlet replikasi berjalan lokal (tanpa double hop).
if ((Get-ClusterGroup -Name 'VM-APP-01').OwnerNode.Name -ne $env:COMPUTERNAME) {
    Move-ClusterVirtualMachineRole -Name 'VM-APP-01' -Node $env:COMPUTERNAME -MigrationType Live | Out-Null
}
& {
    if (-not (Get-VMReplication -VMName 'VM-APP-01' -ErrorAction SilentlyContinue)) {
        Enable-VMReplication -VMName 'VM-APP-01' -ReplicaServerName 'HV-DRC-01.vdc.lab' -ReplicaServerPort 80 -AuthenticationType Kerberos -ReplicationFrequencySec 30
        Start-VMInitialReplication -VMName 'VM-APP-01'
    }
    for ($i = 0; $i -lt 200; $i++) {
        $r = Get-VMReplication -VMName 'VM-APP-01'
        if ($r.State -eq 'Replicating') { break }
        Start-Sleep 10
    }
    Get-VMReplication -VMName 'VM-APP-01' | Format-Table VMName, State, Health, PrimaryServer, ReplicaServer
}
'@
    Invoke-VM 'HV-DRC-01' $DomainCred {
        Get-VMNetworkAdapter -VMName 'VM-APP-01' | Where-Object { -not $_.SwitchName } | Connect-VMNetworkAdapter -SwitchName 'SET-vSwitch'
        Set-VMNetworkAdapterFailoverConfiguration -VMName 'VM-APP-01' -IPv4Address 10.20.20.100 -IPv4SubnetMask 255.255.255.0 -IPv4DefaultGateway 10.20.20.1 -IPv4PreferredDNSServer 10.20.20.10
        Get-VMReplication -VMName 'VM-APP-01' | Format-Table VMName, State, Health, Mode
    }
    # Arah balik: nama CLU-SITEA-RB baru dibuat di Site A; DC-02 (DNS utama HV-DRC-01) menerimanya setelah
    # replikasi AD, dan jawaban "tidak ada" ikut di-cache. Ulangi hingga 10 menit, kosongkan cache tiap percobaan.
    Write-Step 'uji arah balik HV-DRC-01 -> CLU-SITEA-RB (Kerberos, port 80)...'
    $t = Invoke-VMAsDomainAdmin -VMName 'HV-DRC-01' -TimeoutMin 15 -Body @'
$deadline = (Get-Date).AddMinutes(10); $ok = $false; $last = ''
do {
    Clear-DnsClientCache
    try { Test-VMReplicationConnection -ReplicaServerName 'CLU-SITEA-RB.vdc.lab' -ReplicaServerPort 80 -AuthenticationType Kerberos -ErrorAction Stop | Out-Null; $ok = $true }
    catch { $last = $_.Exception.Message; Start-Sleep -Seconds 30 }
} until ($ok -or (Get-Date) -gt $deadline)
"CEK-BALIK=$ok"
if (-not $ok) { "terakhir: $last" }
'@
    if (($t -join "`n") -match 'CEK-BALIK=True') { Write-Host '  Arah balik siap: HV-DRC-01 -> CLU-SITEA-RB.vdc.lab' -ForegroundColor Green }
    else { $t | ForEach-Object { Write-Host "    $_" }; Write-Warning 'Arah balik ke CLU-SITEA-RB belum bisa (replikasi Site A -> Site B tetap jalan). Ulangi cek ini nanti dari HV-DRC-01: Test-VMReplicationConnection -ReplicaServerName CLU-SITEA-RB.vdc.lab -ReplicaServerPort 80 -AuthenticationType Kerberos' }
}

# ================================================================= FASE 13
if ($StartPhase -le 13) {
    Write-Phase 13 'Bersih-bersih + ringkasan'
    Remove-NetNat -Name 'LabTempNat' -Confirm:$false -ErrorAction SilentlyContinue
    Get-NetFirewallRule -DisplayName 'Lab temp HTTP 8080' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    Write-Host '  NAT sementara dihapus (lab offline). IP laptop 10.10.10.254 dibiarkan agar laptop bisa membuka http://10.10.10.100.' -ForegroundColor Gray
    Invoke-VMAsDomainAdmin -VMName 'HV-NODE-01' -Body @'
Get-ClusterNode | Format-Table Name, State
Get-ClusterGroup | Format-Table Name, State, OwnerNode
'@
    if ($WithSCVMM) {
        Write-Step 'verifikasi VMM: host OK + Responding, VM-APP-01 Running, web dari SCVMM-01...'
        $out = Invoke-VMAsDomainAdmin -VMName $VmmVM -TimeoutMin 20 -Body ($VmmModuleLine + "`r`n" + @'
$want = 'HV-NODE-01', 'HV-NODE-02', 'HV-DRC-01'
$deadline = (Get-Date).AddMinutes(10)
do {
    $hosts = @(Get-SCVMHost | Where-Object { $want -contains $_.Name.Split('.')[0].ToUpper() })
    $hosts | ForEach-Object { Read-SCVMHost -VMHost $_ | Out-Null }
    # VM-APP-01 dibuat setelah host ditambahkan; baca ulang dari host agar status di VMM terkini.
    Get-SCVirtualMachine -Name 'VM-APP-01' | ForEach-Object { Read-SCVirtualMachine -VM $_ | Out-Null }
    $hosts = @(Get-SCVMHost | Where-Object { $want -contains $_.Name.Split('.')[0].ToUpper() })
    $vms   = @(Get-SCVirtualMachine -Name 'VM-APP-01')
    $hostOk = ($hosts.Count -eq 3) -and -not ($hosts | Where-Object { "$($_.CommunicationState)" -ne 'Responding' -or "$($_.OverallState)" -ne 'OK' })
    $vmOk   = [bool]($vms | Where-Object { "$($_.Status)" -eq 'Running' -and "$($_.VMHost)" -match 'HV-NODE-0[12]' })
    if (-not ($hostOk -and $vmOk)) { Start-Sleep 30 }
} until (($hostOk -and $vmOk) -or (Get-Date) -gt $deadline)
$hosts | Select-Object Name, @{ n = 'OverallState'; e = { "$($_.OverallState)" } }, @{ n = 'Communication'; e = { "$($_.CommunicationState)" } }, @{ n = 'Cluster'; e = { "$($_.HostCluster)" } } | Format-Table -AutoSize
$vms | Select-Object Name, @{ n = 'VMHost'; e = { "$($_.VMHost)" } }, @{ n = 'Status'; e = { "$($_.Status)" } }, @{ n = 'UnsupportedReason'; e = { "$($_.UnsupportedReason)" } } | Format-Table -AutoSize
$webOk = try { (Invoke-WebRequest 'http://10.10.10.100' -UseBasicParsing -TimeoutSec 10).Content -match 'masih hidup' } catch { $false }
"CEK-HOST=$hostOk"; "CEK-VM=$vmOk"; "CEK-WEB=$webOk"
'@)
        $out | ForEach-Object { Write-Host $_ }
        $text = $out -join "`n"
        foreach ($c in @(@('CEK-HOST', 'Ketiga host di VMM: OK + Responding'), @('CEK-VM', 'VM-APP-01 Running di HV-NODE-01/02 (VMM)'), @('CEK-WEB', 'Web 10.10.10.100 dari SCVMM-01'))) {
            $ok = $text -match "$($c[0])=True"
            Write-Host ("  {0}: {1}" -f $(if ($ok) { 'LULUS' } else { 'GAGAL' }), $c[1]) -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
        }
    }
    Write-Host "`nLab selesai. Selanjutnya Test-Replica.ps1, lalu keempat uji: manual, atau otomatis dengan Run-ChaosTests.ps1." -ForegroundColor Green
}
