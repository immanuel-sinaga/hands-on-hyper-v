#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Menyiapkan semua yang dibutuhkan sebelum SCVMM 2025 dipasang: akun, izin di host Hyper-V, ADK + WinPE,
    dan SQL Server di SCVMM-01.

.DESCRIPTION
    Jalankan di laptop, dari folder media yang sama dengan Prepare-Media.ps1. Semua VM dihubungi lewat
    PowerShell Direct: tidak perlu login ke dalam VM. Tidak ada unduhan baru; installer-nya sudah disiapkan
    Prepare-Media.ps1.

    Yang TIDAK dikerjakan script ini (manual sesudahnya): memasang SCVMM, lalu menambahkan CLU-SITEA dan
    HV-DRC-01 di konsolnya.

    Yang disiapkan, dan alasannya:
      VDC\svc-vmm        : akun yang menjalankan layanan SCVMM.
      VDC\svc-vmmhost    : akun yang dipakai SCVMM untuk masuk ke host Hyper-V. Harus akun lain: SCVMM menolak
                           mengelola host dengan akun layanannya sendiri (Error ID 10421).
      CN=VMMDKM          : tempat di Active Directory untuk kunci enkripsi SCVMM. svc-vmm diberi akses penuh.
      Admin lokal        : kedua akun di ketiga host Hyper-V, dan svc-vmm di SCVMM-01, supaya SCVMM bisa
                           memasang agent-nya di host.
      Firewall host      : File and Printer Sharing, WMI, dan Windows Remote Management, jalur SCVMM ke host.
      ADK + WinPE        : syarat instalasi SCVMM.
      SQL Server 2022    : database SCVMM. Memorinya dibatasi, karena SQL mengambil RAM sebanyak yang tersedia
                           dan bisa membuat SCVMM kehabisan RAM: 2048 MB, atau 4096 MB di laptop 64 GB.

    Urutan kerja:
      0. PEMERIKSAAN media, cluster CLU-SITEA, daftar MPIO di kedua node, ketiga host, dan SCVMM-01. Jika ada
         yang tidak sesuai, script menampilkan SEMUA masalah beserta cara memperbaikinya, lalu berhenti
         tanpa mengubah apa pun.
      1. Akun svc-vmm dan svc-vmmhost, dan container VMMDKM, di DC-01. Lalu direplikasi ke DC-02.
      2. Admin lokal dan firewall di HV-NODE-01, HV-NODE-02, HV-DRC-01, dan SCVMM-01.
      3. Installer dibawa ke SCVMM-01 lewat disk sementara (VM lab tidak punya internet). SCVMM disalin ke
         C:\SCVMM di dalam VM; disk sementara dihapus di akhir langkah 4.
      4. ADK + WinPE, lalu SQL Server 2022 dan batas memorinya. Restart SCVMM-01.
      5. Uji: akun, admin lokal, SCVMM-01, dan koneksi SCVMM-01 ke ketiga host dan cluster.

    Yang sudah ada dilewati, jadi script aman dijalankan ulang.

.EXAMPLE
    # PowerShell sebagai Administrator
    Set-ExecutionPolicy -Scope Process Bypass -Force
    cd C:\ISO                                          # folder media
    & 'C:\hands-on-hyper-v\scripts\04-scvmm\Prepare-SCVMM.ps1'

.NOTES
    Jalankan di : laptop (L0), PowerShell sebagai Administrator, dari folder media
    Sebelumnya  : cluster CLU-SITEA selesai (manual, setelah scripts/03-failover-cluster/Prepare-ClusterNodes.ps1)
    Sesudahnya  : manual di SCVMM-01 (login VDC\Administrator): C:\SCVMM\setup.exe. Isian penting:
                    Database            : localhost, instance MSSQLSERVER, database baru
                    Service account     : VDC\svc-vmm, password lab
                    Distributed Key Mgmt: CN=VMMDKM,DC=vdc,DC=lab
                  Lalu di konsol: Run As account dengan VDC\svc-vmmhost, tambah CLU-SITEA dan HV-DRC-01.
                  Setelah itu restart HV-NODE-02, lalu HV-NODE-01, dan pastikan disk 40 GB Online.
    Password    : password lab yang sama dengan Build-BaseInfra.ps1; dipakai juga untuk kedua akun baru.
    Pemulihan   : script berhenti di tengah? Perbaiki penyebabnya, lalu jalankan lagi.
#>
param(
    [string]$MediaPath = (Get-Location).Path   # folder media; default: folder saat ini (cd)
)

$ErrorActionPreference = 'Stop'
$Domain   = 'vdc.lab'
$NetBios  = 'VDC'
$VmmVM    = 'SCVMM-01'
$DkmDn    = 'CN=VMMDKM,DC=vdc,DC=lab'
$SvcUser  = 'svc-vmm'        # menjalankan layanan SCVMM
$HostUser = 'svc-vmmhost'    # dipakai SCVMM untuk masuk ke host
$MediaLabel = 'LabMedia'
$HvHosts  = 'HV-NODE-01', 'HV-NODE-02', 'HV-DRC-01'
$Nodes    = 'HV-NODE-01', 'HV-NODE-02'
# Harus sudah diisi Prepare-ClusterNodes.ps1 (penjelasannya di header script itu).
$VmmMpioIds = @(
    'NETAPP|LUN', 'NETAPP|LUN C-Mode', 'EMC|SYMMETRIX', 'HP|HSV300', 'DGC|DISK', 'DGC|LUNZ', 'DGC|RAID 0',
    'DGC|RAID 1', 'DGC|RAID 10', 'DGC|RAID 3', 'DGC|RAID 5', 'DGC|VRAID', '3PARdata|VV', 'EQLOGIC_|100E-00',
    'IBM|2145'
)
$script:Step = 'pemeriksaan'

trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Setelah penyebabnya diperbaiki, jalankan script ini lagi; yang sudah selesai dilewati.' -ForegroundColor Yellow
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

# ---------------------------------------------------------------- PowerShell Direct
function Invoke-VM {
    param([string]$VMName, [pscredential]$Cred, [scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
    Invoke-Command -VMName $VMName -Credential $Cred -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -ErrorAction Stop
}

# Menjalankan perintah di dalam VM sebagai VDC\Administrator lewat tugas terjadwal (token logon penuh),
# untuk installer ADK dan SQL Server, yang tidak cocok dijalankan lewat sesi remote.
function Invoke-VMAsDomainAdmin {
    param([string]$VMName, [string]$Body, [int]$TimeoutMin = 60)
    $sb = {
        param($body, $pw, $timeoutMin)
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
    Invoke-VM -VMName $VMName -Cred $DomainCred -ScriptBlock $sb -ArgumentList $Body, $Pw, $TimeoutMin
}

function Get-FolderBytes([string]$p) { [long](Get-ChildItem $p -Recurse -File -Force | Measure-Object Length -Sum).Sum }

function Find-VmmSetupDir([string]$root) {
    @(Get-ChildItem $root -Recurse -Filter 'setup.exe' -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.DirectoryName 'amd64\Setup\VMServer.ini') } |
        ForEach-Object { $_.DirectoryName })[0]
}

# Keadaan SCVMM-01. Dipakai untuk pemeriksaan, menunggu restart, dan uji akhir.
$VmmBlock = {
    $kit = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\Assessment and Deployment Kit'
    $svc = Get-Service MSSQLSERVER -ErrorAction SilentlyContinue
    $mem = ''
    if ($svc -and "$($svc.Status)" -eq 'Running') {
        $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
        try { $mem = ((sqlcmd -S localhost -E -h -1 -W -Q "SET NOCOUNT ON; SELECT CAST(value_in_use AS int) FROM sys.configurations WHERE name = 'max server memory (MB)'") -join '').Trim() } catch {}
    }
    [pscustomobject]@{
        Boot   = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('s')
        FreeGB = [math]::Round((Get-PSDrive C).Free / 1GB)
        Adk    = Test-Path "$kit\Deployment Tools"
        WinPE  = Test-Path "$kit\Windows Preinstallation Environment"
        Sql    = [bool]$svc
        SqlMem = $mem
        Setup  = Test-Path 'C:\SCVMM\.copy-ok'
        Vmm    = [bool](Get-Service SCVMMService -ErrorAction SilentlyContinue)
    }
}

# ================================================================= 0. PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
if (-not (Get-Module -ListAvailable -Name Hyper-V)) {
    Add-Problem 'Hyper-V di laptop' 'tidak aktif' 'aktif' 'jalankan script ini di laptop yang dipakai Build-BaseInfra.ps1'
    Stop-IfProblems
}
$vms = @('RTR-01', 'DC-01', 'DC-02') + $HvHosts + $VmmVM
foreach ($n in $vms) {
    $vm = Get-VM -Name $n -ErrorAction SilentlyContinue
    if (-not $vm) { Add-Problem "VM $n" 'tidak ada' 'ada' 'jalankan Build-BaseInfra.ps1' }
    elseif ("$($vm.State)" -ne 'Running') { Add-Problem "VM $n" "$($vm.State)" 'Running' "Hyper-V Manager > $n > Start" }
}
Stop-IfProblems

$sec = Read-Host -AsSecureString 'Password lab (sama dengan saat Build-BaseInfra.ps1)'
$Pw  = [Net.NetworkCredential]::new('', $sec).Password
$DomainCred = [pscredential]::new("$NetBios\Administrator", $sec)

# --- semua server bisa dihubungi (yang masih boot dicoba lagi, total +-2 menit)
Write-Step 'menghubungi DC-01, ketiga host Hyper-V, dan SCVMM-01...'
$left = @('DC-01') + $HvHosts + $VmmVM
for ($i = 0; $i -lt 8; $i++) {
    # Keanggotaan domain dibaca dari Windows: login VDC\Administrator bisa diterima server yang belum bergabung.
    $left = @($left | Where-Object {
        $n = $_
        try {
            $d = Invoke-VM $n $DomainCred { $cs = Get-CimInstance Win32_ComputerSystem; if ($cs.PartOfDomain) { [string]$cs.Domain } else { 'belum bergabung' } }
            if ($d -ne $Domain) { Add-Problem "Domain $n" $d $Domain 'jalankan scripts/02-active-directory/Join-Domain.ps1' }
            $false
        } catch { $true }
    })
    if (-not $left) { break }
    Write-Step "belum bisa login: $($left -join ', ')"
    if ($i -lt 7) { Start-Sleep 15 }
}
foreach ($n in $left) {
    Add-Problem $n 'tidak bisa login lewat PowerShell Direct' "$NetBios\Administrator dengan password lab" `
        'cek password yang diketik, atau tunggu sampai VM selesai boot'
}
Stop-IfProblems

# --- SCVMM-01
$vmm = Invoke-VM $VmmVM $DomainCred $VmmBlock
$needInstall = -not ($vmm.Adk -and $vmm.WinPE -and $vmm.Sql)
$needMedia   = -not $vmm.Vmm -and ($needInstall -or -not $vmm.Setup)
if ($vmm.Vmm) { Write-Step 'SCVMM sudah terpasang di SCVMM-01; installer tidak dibawa lagi.' }
if ($needMedia -and $vmm.FreeGB -lt 25) {
    Add-Problem 'Ruang kosong C: di SCVMM-01' "$($vmm.FreeGB) GB" 'min. 25 GB' 'di SCVMM-01: Disk Management > C: > Extend Volume, atau hapus file yang tidak dipakai'
}

# Disk sementara dibuat di folder VM SCVMM-01.
$osDisk   = @(Get-VMHardDiskDrive -VMName $VmmVM)[0].Path
$MediaVhd = Join-Path (Split-Path $osDisk) "$VmmVM-Media.vhdx"

# --- media (hanya jika masih ada yang harus dibawa ke SCVMM-01)
if ($needMedia) {
    $fix = 'jalankan scripts/00-preparation/Prepare-Media.ps1 dari folder media, lalu jalankan script ini dari folder yang sama (cd)'
    $SqlIso   = @(Get-ChildItem -Path $MediaPath -Filter 'SQLServer2022*.iso' -File -ErrorAction SilentlyContinue)[0]
    $AdkDir   = Join-Path $MediaPath 'ADK-offline'
    $WinPEDir = Join-Path $MediaPath 'WinPE-offline'
    $zip      = @(Get-ChildItem -Path $MediaPath -Filter 'SCVMM*.zip' -File -ErrorAction SilentlyContinue)[0]
    $VmmDir   = $null
    if ($zip) {
        $x = Join-Path $MediaPath $zip.BaseName
        if ((Test-Path $x) -and -not (Test-Path "$x\.extract-started")) { $VmmDir = Find-VmmSetupDir $x }
    }
    if (-not $SqlIso) { Add-Problem "ISO SQL Server 2022 di $MediaPath" 'tidak ada' 'SQLServer2022*.iso' $fix }
    foreach ($l in @(@{ D = $AdkDir; E = 'adksetup.exe' }, @{ D = $WinPEDir; E = 'adkwinpesetup.exe' })) {
        if (-not (Test-Path "$($l.D)\$($l.E)") -or -not (Test-Path "$($l.D)\Installers") -or (Test-Path "$($l.D)\.layout-started")) {
            Add-Problem "Folder $($l.D)" 'tidak ada atau belum lengkap' 'hasil Prepare-Media.ps1' $fix
        }
    }
    if (-not $VmmDir) { Add-Problem "SCVMM 2025 di $MediaPath" 'tidak ada atau belum diekstrak' 'hasil Prepare-Media.ps1' $fix }

    if ($Problems.Count -eq 0) {
        $need   = $SqlIso.Length + (Get-FolderBytes $AdkDir) + (Get-FolderBytes $WinPEDir) + (Get-FolderBytes $VmmDir)
        $sizeGB = [math]::Max(10, [math]::Ceiling($need * 1.15 / 1GB) + 2)
        $drive  = (Split-Path $MediaVhd -Qualifier).TrimEnd(':')
        $freeGB = [math]::Round((Get-PSDrive $drive).Free / 1GB)
        if ($freeGB -lt $sizeGB + 10) { Add-Problem "Ruang kosong di ${drive}: laptop" "$freeGB GB" "min. $($sizeGB + 10) GB (disk sementara + isi SCVMM-01)" "kosongkan drive ${drive}:" }
    }
}

# --- cluster (dibaca dari HV-NODE-01) dan daftar MPIO di kedua node
$c = Invoke-VM 'HV-NODE-01' $DomainCred {
    if (-not (Get-Command Get-Cluster -ErrorAction SilentlyContinue)) { return [pscustomobject]@{ Name = ''; Up = @(); Csv = 0 } }
    $k = Get-Cluster -ErrorAction SilentlyContinue
    if (-not $k) { return [pscustomobject]@{ Name = ''; Up = @(); Csv = 0 } }
    [pscustomobject]@{
        Name = [string]$k.Name
        Up   = @(Get-ClusterNode | Where-Object { "$($_.State)" -eq 'Up' } | ForEach-Object { [string]$_.Name })
        Csv  = @(Get-ClusterSharedVolume | Where-Object { "$($_.State)" -eq 'Online' }).Count
    }
}
$fcm = 'di HV-NODE-01: Failover Cluster Manager'
if ($c.Name -ne 'CLU-SITEA') {
    Add-Problem 'Cluster' $(if ($c.Name) { $c.Name } else { 'belum ada' }) 'CLU-SITEA' "$fcm > Create Cluster (HV-NODE-01 dan HV-NODE-02, 10.10.10.30)"
} else {
    foreach ($n in $Nodes) { if ($c.Up -notcontains $n) { Add-Problem "Node $n di cluster" 'tidak Up' 'Up' "$fcm > Nodes: cek $n, lalu More Actions > Start Cluster Service" } }
    if (-not $c.Csv) { Add-Problem 'Cluster Shared Volume' 'tidak ada yang Online' 'Online' "$fcm > Storage > Disks > disk 40 GB > Add to Cluster Shared Volumes" }
}
foreach ($n in $Nodes) {
    $miss = @(Invoke-VM $n $DomainCred {
        param([string[]]$ids)
        $have = @()
        if ((Get-WindowsFeature Multipath-IO).Installed) { $have = @(Get-MSDSMSupportedHW | ForEach-Object { "$($_.VendorId)|$($_.ProductId)" }) }
        $ids | Where-Object { $have -notcontains $_ }
    } -ArgumentList (, $VmmMpioIds))
    if ($miss.Count) {
        Add-Problem "Daftar MPIO di $n" "$($miss.Count) entri kurang" 'lengkap' 'jalankan scripts/03-failover-cluster/Prepare-ClusterNodes.ps1 (ikuti petunjuknya jika iSCSI sudah terhubung)'
    }
}
Stop-IfProblems
Write-Host '  Semua pemeriksaan lulus: cluster, host, SCVMM-01, dan media siap.' -ForegroundColor Green

# ================================================================= 1. AKUN
Write-Host "`n[1/4] Akun SCVMM dan VMMDKM di Active Directory" -ForegroundColor Cyan
$script:Step = 'akun SCVMM di DC-01'
$made = @(Invoke-VM 'DC-01' $DomainCred {
    param($pw, $svcUser, $hostUser, $dkm, $nb)
    $ErrorActionPreference = 'Stop'
    $s = ConvertTo-SecureString $pw -AsPlainText -Force
    foreach ($u in @(@($svcUser, 'Akun layanan SCVMM'), @($hostUser, 'Run As SCVMM untuk host Hyper-V'))) {
        if (-not (Get-ADUser -Filter "SamAccountName -eq '$($u[0])'")) {
            New-ADUser -Name $u[0] -SamAccountName $u[0] -AccountPassword $s -Enabled $true -PasswordNeverExpires $true -Description $u[1]
            $u[0]
        }
    }
    if (-not (Get-ADObject -Filter "DistinguishedName -eq '$dkm'")) {
        New-ADObject -Name 'VMMDKM' -Type container -Path ($dkm -replace '^CN=VMMDKM,')
        'VMMDKM'
    }
    dsacls $dkm /G "$nb\${svcUser}:GA" /I:T | Out-Null
    if ($LASTEXITCODE) { throw "dsacls gagal memberi $svcUser akses ke $dkm (kode $LASTEXITCODE)." }
} -ArgumentList $Pw, $SvcUser, $HostUser, $DkmDn, $NetBios)
foreach ($n in $SvcUser, $HostUser, 'VMMDKM') {
    if ($made -contains $n) { Write-Host "  $n dibuat." -ForegroundColor Green } else { Write-Step "$n sudah ada, dilewati." }
}

# Akun dibuat di DC-01, tetapi HV-DRC-01 dan SCVMM-01 membacanya dari DC-02. Jadwal bawaan antar situs = 3 jam.
# Change Notification dari Join-Domain.ps1 pun baru berlaku setelah setelannya sampai ke DC-02 dan KCC
# menghitung ulang. Jadi: dorong replikasi sekarang, jalankan KCC, lalu pastikan akunnya ada di DC-02.
$script:Step = 'replikasi akun ke DC-02'
Write-Step 'mengirim akun baru ke DC-02 (replikasi antar situs)...'
$missing = @()
for ($i = 0; $i -lt 10; $i++) {
    if ($i % 3 -eq 0) {
        Invoke-VMAsDomainAdmin -VMName 'DC-01' -TimeoutMin 5 -Body @'
cmd.exe /c "repadmin /syncall DC-01 /AdeP >nul 2>&1"
cmd.exe /c "repadmin /kcc DC-01 >nul 2>&1"
cmd.exe /c "repadmin /kcc DC-02 >nul 2>&1"
'@ | Out-Null
    }
    $missing = @(Invoke-VM 'DC-02' $DomainCred {
        param([string[]]$users, $dkm)
        $ErrorActionPreference = 'Stop'
        foreach ($u in $users) { if (-not (Get-ADUser -Filter "SamAccountName -eq '$u'" -Server localhost)) { $u } }
        if (-not (Get-ADObject -Filter "DistinguishedName -eq '$dkm'" -Server localhost)) { 'VMMDKM' }
    } -ArgumentList @($SvcUser, $HostUser), $DkmDn)
    if (-not $missing) { break }
    if ($i -lt 9) { Start-Sleep 15 }
}
if ($missing) { throw "$($missing -join ', ') belum sampai ke DC-02. Di DC-01 (PowerShell Admin) jalankan: repadmin /syncall DC-01 /AdeP, lalu repadmin /showrepl DC-02 untuk melihat errornya." }
Write-Host '  DC-02 sudah menerima akun dan VMMDKM.' -ForegroundColor Green

# ================================================================= 2. ADMIN LOKAL + FIREWALL
Write-Host "`n[2/4] Admin lokal dan firewall di host" -ForegroundColor Cyan
$AdminBlock = {
    param([string[]]$accounts, $firewall)
    $ErrorActionPreference = 'Stop'
    foreach ($a in $accounts) {
        # Akun baru butuh waktu untuk sampai ke domain controller di Site B.
        for ($i = 0; $i -lt 20; $i++) {
            try { Add-LocalGroupMember -SID 'S-1-5-32-544' -Member $a; break }
            catch {
                if ($_.FullyQualifiedErrorId -like 'MemberExists*') { break }
                if ($i -eq 19) { throw }
                Start-Sleep 15
            }
        }
    }
    if ($firewall) {
        foreach ($g in 'File and Printer Sharing', 'Windows Management Instrumentation (WMI)', 'Windows Remote Management') { Enable-NetFirewallRule -DisplayGroup $g }
    }
}
foreach ($n in $HvHosts) {
    $script:Step = "admin lokal dan firewall di $n"
    Invoke-VM $n $DomainCred $AdminBlock -ArgumentList @("$NetBios\$SvcUser", "$NetBios\$HostUser"), $true
    Write-Host "  ${n}: $SvcUser dan $HostUser admin lokal, firewall dibuka." -ForegroundColor Green
}
$script:Step = "admin lokal di $VmmVM"
Invoke-VM $VmmVM $DomainCred $AdminBlock -ArgumentList @("$NetBios\$SvcUser"), $false
Write-Host "  ${VmmVM}: $SvcUser admin lokal." -ForegroundColor Green

# ================================================================= 3. INSTALLER KE SCVMM-01
Write-Host "`n[3/4] Installer ke $VmmVM" -ForegroundColor Cyan
if (-not $needMedia) { Write-Step 'tidak ada yang perlu dibawa, dilewati.' }
else {
    $script:Step = 'membuat disk sementara'
    # Sisa dari run sebelumnya yang terputus: lepas dan buat lagi.
    Get-VMHardDiskDrive -VMName $VmmVM | Where-Object Path -eq $MediaVhd | Remove-VMHardDiskDrive
    if (Test-Path $MediaVhd) { Dismount-VHD -Path $MediaVhd -ErrorAction SilentlyContinue; Remove-Item $MediaVhd -Force }
    Write-Step "menyalin installer ke disk sementara ($([math]::Round($need / 1GB, 1)) GB)..."
    New-VHD -Path $MediaVhd -SizeBytes ($sizeGB * 1GB) -Dynamic | Out-Null
    $disk = Mount-VHD -Path $MediaVhd -Passthru | Get-Disk
    try {
        Initialize-Disk -Number $disk.Number -PartitionStyle GPT
        $part = New-Partition -DiskNumber $disk.Number -UseMaximumSize -AssignDriveLetter
        $part | Format-Volume -FileSystem NTFS -NewFileSystemLabel $MediaLabel -Confirm:$false | Out-Null
        $L = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber).DriveLetter
        New-Item "${L}:\SQL" -ItemType Directory -Force | Out-Null
        Copy-Item $SqlIso.FullName "${L}:\SQL\sql.iso"
        Copy-Item $AdkDir "${L}:\ADK" -Recurse
        Copy-Item $WinPEDir "${L}:\WinPE" -Recurse
        Copy-Item $VmmDir "${L}:\VMM" -Recurse
    } finally { Dismount-VHD -Path $MediaVhd }

    $script:Step = "memasang disk sementara di $VmmVM"
    Add-VMHardDiskDrive -VMName $VmmVM -ControllerType SCSI -Path $MediaVhd
    $G = [string](Invoke-VM $VmmVM $DomainCred {
        param($label)
        for ($i = 0; $i -lt 24; $i++) {
            Update-HostStorageCache
            # Windows Server membuat disk SCSI baru offline; nyalakan (disk OS tidak disentuh).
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

    $script:Step = 'menyalin SCVMM ke C:\SCVMM'
    Write-Step 'menyalin SCVMM ke C:\SCVMM di dalam VM...'
    Invoke-VM $VmmVM $DomainCred {
        param($g)
        $ErrorActionPreference = 'Stop'
        if (Test-Path 'C:\SCVMM\.copy-ok') { return }
        if (Test-Path 'C:\SCVMM') { Remove-Item 'C:\SCVMM' -Recurse -Force }
        Copy-Item "${g}:\VMM" 'C:\SCVMM' -Recurse
        Set-Content 'C:\SCVMM\.copy-ok' (Get-Date -Format s)
    } -ArgumentList $G
    Write-Host '  Installer siap di SCVMM-01.' -ForegroundColor Green
}

# ================================================================= 4. ADK, WINPE, SQL SERVER
Write-Host "`n[4/4] ADK, WinPE, dan SQL Server di $VmmVM" -ForegroundColor Cyan
if (-not $needInstall) { Write-Step 'ADK, WinPE, dan SQL Server sudah terpasang, dilewati.' }
elseif (-not $needMedia) { Write-Step 'SCVMM sudah terpasang, dilewati.' }
else {
    $script:Step = 'ADK + WinPE'
    Write-Step 'memasang ADK (Deployment Tools) dan WinPE...'
    Invoke-VMAsDomainAdmin -VMName $VmmVM -Body (@'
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
'@).Replace('__G__', $G) | ForEach-Object { if ("$_".Trim()) { Write-Step "$_" } }

    $script:Step = 'SQL Server 2022'
    Write-Step 'memasang SQL Server 2022...'
    Invoke-VMAsDomainAdmin -VMName $VmmVM -Body (@'
if (Get-Service MSSQLSERVER -ErrorAction SilentlyContinue) { 'SQL Server sudah terpasang.' }
else {
    $iso = '__G__:\SQL\sql.iso'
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
        "SQL Server terpasang (kode $($p.ExitCode))."
    } finally { Dismount-DiskImage -ImagePath $iso | Out-Null }
}
'@).Replace('__G__', $G) | ForEach-Object { if ("$_".Trim()) { Write-Step "$_" } }

    $script:Step = "restart $VmmVM"
    Write-Step "restart $VmmVM..."   # ADK/SQL bisa meminta restart; SCVMM dipasang tanpa restart yang tertunda
    try { Invoke-VM $VmmVM $DomainCred { Restart-Computer -Force } } catch {}   # sesi terputus karena restart: normal
    $deadline = (Get-Date).AddMinutes(20); $ok = $false; $last = 'tidak menjawab'
    while (-not $ok -and (Get-Date) -lt $deadline) {
        Start-Sleep 15
        try { $ok = (Invoke-VM $VmmVM $DomainCred $VmmBlock).Boot -ne $vmm.Boot } catch { $last = $_.Exception.Message }
    }
    if (-not $ok) { throw "$VmmVM belum siap dalam 20 menit: $last" }
}

$script:Step = 'batas memori SQL Server'
$ramGB  = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
$SqlMax = if ($ramGB -ge 48) { 4096 } else { 2048 }
$r = Invoke-VM $VmmVM $DomainCred {
    param($max)
    for ($i = 0; $i -lt 30 -and "$((Get-Service MSSQLSERVER).Status)" -ne 'Running'; $i++) { Start-Service MSSQLSERVER -ErrorAction SilentlyContinue; Start-Sleep 5 }
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    if (-not (Get-Command sqlcmd -ErrorAction SilentlyContinue)) { throw 'sqlcmd tidak ditemukan setelah instalasi SQL Server.' }
    $q = "EXEC sp_configure 'show advanced options',1; RECONFIGURE; EXEC sp_configure 'max server memory (MB)',$max; RECONFIGURE;"
    for ($i = 0; $i -lt 12; $i++) {   # SQL baru menerima koneksi beberapa saat setelah layanannya Running
        $out = sqlcmd -S localhost -E -b -Q $q 2>&1
        if ($LASTEXITCODE -eq 0) { return 'ok' }
        Start-Sleep 10
    }
    "$out"
} -ArgumentList $SqlMax
if ($r -ne 'ok') { throw "sqlcmd: $r" }
Write-Host "  Memori SQL Server dibatasi $SqlMax MB." -ForegroundColor Green

if (Test-Path $MediaVhd) {   # juga sisa run sebelumnya yang terputus
    $script:Step = 'melepas disk sementara'
    Invoke-VM $VmmVM $DomainCred { param($l) Get-Volume -FileSystemLabel $l -ErrorAction SilentlyContinue | Get-Partition | Get-Disk | Set-Disk -IsOffline $true } -ArgumentList $MediaLabel
    Get-VMHardDiskDrive -VMName $VmmVM | Where-Object Path -eq $MediaVhd | Remove-VMHardDiskDrive
    Remove-Item $MediaVhd -Force
    Write-Step 'disk sementara dihapus.'
}

# ================================================================= UJI
Write-Host "`nUji hasil" -ForegroundColor Cyan
$failed = @()
function Add-Result([string]$What, [string[]]$Bad, [string]$Good) {
    if ($Bad) { $script:failed += "$What ($($Bad -join '; '))"; Write-Host "  GAGAL: ${What}: $($Bad -join '; ')" -ForegroundColor Red }
    else { Write-Host "  LULUS: $What -> $Good" -ForegroundColor Green }
}
foreach ($n in $HvHosts) {
    $script:Step = "uji $n"
    $in = @(Invoke-VM $n $DomainCred { Get-LocalGroupMember -SID 'S-1-5-32-544' | ForEach-Object { [string]$_.Name } })
    Add-Result $n @("$NetBios\$SvcUser", "$NetBios\$HostUser" | Where-Object { $in -notcontains $_ } | ForEach-Object { "$_ bukan admin lokal" }) 'kedua akun admin lokal'
}
$script:Step = "uji $VmmVM"
$s = Invoke-VM $VmmVM $DomainCred $VmmBlock
$bad = @()
if (-not $s.Adk)   { $bad += 'ADK tidak ada' }
if (-not $s.WinPE) { $bad += 'WinPE tidak ada' }
if ($s.SqlMem -ne "$SqlMax") { $bad += "memori SQL Server '$($s.SqlMem)', seharusnya $SqlMax MB" }
if (-not $s.Setup -and -not $s.Vmm) { $bad += 'C:\SCVMM tidak lengkap' }
Add-Result $VmmVM $bad "ADK, WinPE, SQL Server ($SqlMax MB)"

# Nama cluster didaftarkan di DNS Site A; DC-02 menerimanya setelah replikasi. Ulangi hingga 10 menit.
$script:Step = "koneksi $VmmVM ke host"
$bad = @(Invoke-VM $VmmVM $DomainCred {
    param([string[]]$names, $domain)
    for ($i = 0; $i -lt 20; $i++) {
        Clear-DnsClientCache
        $bad = @(foreach ($h in $names) {
            $fq = "$h.$domain"
            if (-not (Resolve-DnsName $fq -Type A -ErrorAction SilentlyContinue)) { "$h tidak ditemukan di DNS" }
            elseif (-not (Test-NetConnection $fq -Port 5985 -WarningAction SilentlyContinue).TcpTestSucceeded) { "$h port 5985 tidak terjangkau" }
        })
        if (-not $bad) { break }
        if ($i -lt 19) { Start-Sleep 30 }
    }
    $bad
} -ArgumentList ($HvHosts + 'CLU-SITEA'), $Domain)
Add-Result "$VmmVM ke host" $bad 'HV-NODE-01, HV-NODE-02, HV-DRC-01, CLU-SITEA'
if ($failed) { $script:Step = 'uji hasil'; throw ($failed -join '; ') }

if ($s.Vmm) { Write-Host "`nSemua siap; SCVMM sudah terpasang." -ForegroundColor Green; exit 0 }
Write-Host "`nSCVMM-01 siap. Selanjutnya manual di SCVMM-01 (login $NetBios\Administrator): C:\SCVMM\setup.exe" -ForegroundColor Green
Write-Host '  Database             : localhost, instance MSSQLSERVER'
Write-Host "  Service account      : $NetBios\$SvcUser"
Write-Host "  Distributed Key Mgmt : $DkmDn"
