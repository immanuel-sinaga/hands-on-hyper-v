#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Uji SCVMM: memasang ADK + WinPE, SQL Server 2022, SCVMM 2025 di SCVMM-01 lalu menambahkan
    CLU-SITEA dan HV-DRC-01. Dijalankan di laptop (L0) setelah Build-Lab.ps1, lewat PowerShell Direct.

.DESCRIPTION
    Lab VM tidak punya internet (NAT dihapus di akhir Build-Lab), jadi semua installer disiapkan di
    laptop lalu dibawa ke SCVMM-01 dalam satu disk media (VHDX) yang dipasang hot-add ke SCVMM-01.

    Fase:
      1  Laptop: cek VM + kredensial, layout offline ADK/WinPE (butuh internet laptop),
         ekstrak SCVMM_2025.zip, buat disk media SCVMM-01-Media.vhdx
      2  Pasang disk media ke SCVMM-01, VDC\svc-vmm jadi admin lokal, cek DNS/jaringan ke host
      3  Windows ADK (Deployment Tools) + WinPE add-on, senyap
      4  SQL Server 2022 (instance default) + restart + max server memory (05-scvmm\01-SQL-MaxMemory.ps1)
      5  SCVMM 2025: akun layanan VDC\svc-vmm, DKM CN=VMMDKM,DC=vdc,DC=lab
      6  Akun VDC\svc-vmmhost (admin lokal host), firewall host, daftar MPIO VMM di node cluster
         (node yang belum lengkap: drain, isi, restart satu per satu), Run As RA-vmm-host,
         host group Site-A/Site-B, tambah CLU-SITEA + HV-DRC-01
      7  Verifikasi: host OK/Responding, VM-APP-01 Running, web 10.10.10.100 dari SCVMM-01
      8  Lepas disk media dari SCVMM-01 (kecuali -KeepMedia)

    Installer dijalankan sebagai tugas terjadwal VDC\Administrator di dalam SCVMM-01
    (Invoke-VMAsDomainAdmin, sama seperti Build-Lab), agar token logon penuh dan tanpa masalah double hop.
    Gagal di tengah? Perbaiki penyebabnya lalu lanjutkan dengan -StartPhase <n>. Setiap fase aman diulang.

.EXAMPLE
    .\Install-SCVMM.ps1
.EXAMPLE
    .\Install-SCVMM.ps1 -StartPhase 6
.NOTES
    Password lab diminta saat berjalan (sama dengan Build-Lab; juga password VDC\svc-vmm).
    Untuk fase 5 dan 6 password ditulis sementara di C:\LabTmp\task-*.ps1 di dalam SCVMM-01
    dan dihapus begitu tugas selesai.
    Cache layout ADK/WinPE dan hasil ekstrak VMM disimpan di -CachePath (default C:\HyperV-Media),
    di luar folder lab sehingga tidak ikut terhapus oleh Remove-Lab.ps1 dan tidak ikut sinkron OneDrive.
#>
param(
    [string]$MediaPath = "$env:USERPROFILE\OneDrive\Documents\Hands-on Hyper-V",
    [string]$CachePath = 'C:\HyperV-Media',
    [string]$LabPath = 'C:\HyperV-Lab',
    [ValidateRange(1, 8)] [int]$StartPhase = 1,
    [switch]$KeepMedia
)

$ErrorActionPreference = 'Stop'
$ScriptsRoot = Split-Path $PSScriptRoot -Parent           # ...\scripts
$VmmVM       = 'SCVMM-01'
$SqlIsoName  = 'SQLServer2022-x64-ENU.iso'
$MediaVhd    = Join-Path $LabPath "$VmmVM\$VmmVM-Media.vhdx"
$MediaOk     = "$MediaVhd.ok"                              # berisi path relatif setup.exe VMM di dalam \VMM
$MediaLabel  = 'LabMedia'
$DkmDn       = 'CN=VMMDKM,DC=vdc,DC=lab'
$HostNames   = 'HV-NODE-01', 'HV-NODE-02', 'HV-DRC-01'

# ---------------------------------------------------------------- password & kredensial
$sec = Read-Host -AsSecureString 'Password lab (sama dengan Build-Lab; juga password VDC\svc-vmm)'
$Pw  = [Net.NetworkCredential]::new('', $sec).Password
if ($Pw -match '"') { throw 'Password berisi tanda kutip ganda ("). Setup VMM menerima password lewat baris perintah; skrip ini tidak mendukung karakter itu.' }
$LocalCred  = [pscredential]::new('.\Administrator', $sec)
$DomainCred = [pscredential]::new('VDC\Administrator', $sec)

# ---------------------------------------------------------------- helper (dari Build-Lab.ps1)
function Write-Phase($n, $text) { Write-Host "`n=== Fase $n - $text ===" -ForegroundColor Cyan }
function Write-Step($text)      { Write-Host "  > $text" -ForegroundColor Gray }

function Wait-VMReady {
    param([string]$VMName, [pscredential]$Cred, [int]$TimeoutMin = 30)
    $deadline = (Get-Date).AddMinutes($TimeoutMin)
    Write-Step "menunggu $VMName siap (PowerShell Direct, $($Cred.UserName))..."
    $tries = 0
    while ((Get-Date) -lt $deadline) {
        try {
            Invoke-Command -VMName $VMName -Credential $Cred -ScriptBlock { $env:COMPUTERNAME } -ErrorAction Stop | Out-Null
            return
        } catch {
            if ((++$tries % 8) -eq 0) { Write-Host "    belum siap: $($_.Exception.Message)" -ForegroundColor DarkGray }
            Start-Sleep -Seconds 15
        }
    }
    throw "$VMName tidak bisa dihubungi dengan $($Cred.UserName) dalam $TimeoutMin menit."
}

function Invoke-VM {
    param([string]$VMName, [pscredential]$Cred, [scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
    Invoke-Command -VMName $VMName -Credential $Cred -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -ErrorAction Stop
}

function Restart-VMGuest {
    param([string]$VMName, [pscredential]$WaitCred)
    Write-Step "restart $VMName"
    try { Invoke-Command -VMName $VMName -Credential $WaitCred -ScriptBlock { Restart-Computer -Force } -ErrorAction Stop } catch {}
    Start-Sleep -Seconds 45
    Wait-VMReady -VMName $VMName -Cred $WaitCred
}

# Sama dengan Build-Lab, ditambah: output ditulis per baris (tidak hilang jika tugas gagal), dan -WithLabPassword: baris $LabPw = '<password>' disisipkan di awal skrip tugas
# (dipakai untuk akun layanan VMM dan Run As account). File skrip tugas dihapus setelah tugas selesai.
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

# Cek nyata join domain (PartOfDomain), bukan dari berhasil-tidaknya login VDC\Administrator.
function Test-VMDomainJoined {
    param([string]$VMName)
    Wait-VMReady -VMName $VMName -Cred $LocalCred
    [bool](Invoke-VM $VMName $LocalCred { (Get-CimInstance Win32_ComputerSystem).PartOfDomain })
}

# ---------------------------------------------------------------- helper khusus skrip ini
function Get-FolderBytes([string]$p) { [long](Get-ChildItem $p -Recurse -File -Force | Measure-Object Length -Sum).Sum }

# Pastikan disk media terpasang ke SCVMM-01 dan online di dalam VM. Mengembalikan huruf drive-nya di dalam VM.
function Get-GuestMediaDrive {
    if (-not (Test-Path $MediaOk)) { throw "Disk media belum dibuat ($MediaVhd). Jalankan dari fase 1." }
    if (-not (Get-VMHardDiskDrive -VMName $VmmVM | Where-Object Path -eq $MediaVhd)) {
        Write-Step "pasang $(Split-Path $MediaVhd -Leaf) ke $VmmVM (hot-add SCSI)"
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
                if (-not $v.DriveLetter) {
                    Get-Partition -Volume $v | Add-PartitionAccessPath -AssignDriveLetter
                    $v = @(Get-Volume -FileSystemLabel $label)[0]
                }
                return [string]$v.DriveLetter
            }
            Start-Sleep 5
        }
        throw "Volume berlabel $label tidak muncul di dalam VM."
    } -ArgumentList $MediaLabel)
}

$ramGB    = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
$SqlMaxMB = if ($ramGB -ge 48) { 4096 } else { 2048 }       # sesuai 05-scvmm\README.md (32 GB -> 2048, 64 GB -> 4096)

# ================================================================= FASE 1
if ($StartPhase -le 1) {
    Write-Phase 1 'Pemeriksaan awal + disk media (di laptop)'

    foreach ($n in 'RTR-01', 'DC-01', 'DC-02', 'HV-NODE-01', 'HV-NODE-02', 'HV-DRC-01', $VmmVM) {
        $vm = Get-VM -Name $n -ErrorAction SilentlyContinue
        if (-not $vm) { throw "VM $n tidak ada. Jalankan Build-Lab.ps1 dulu." }
        if ($vm.State -ne 'Running') {
            $hint = if ($n -eq 'RTR-01') { ' RTR-01 berjalan dari ISO: setelah dinyalakan, ketik ulang 3 baris fase 2 Build-Lab di konsolnya.' } else { '' }
            throw "VM $n tidak berjalan (State=$($vm.State)). Nyalakan dulu.$hint"
        }
    }
    Write-Step 'semua VM lab berjalan.'

    try { Invoke-Command -VMName 'DC-01' -Credential $DomainCred -ScriptBlock { 1 } -ErrorAction Stop | Out-Null }
    catch { throw "Login VDC\Administrator ke DC-01 gagal (password salah?): $($_.Exception.Message)" }
    if (-not (Test-VMDomainJoined $VmmVM)) { throw "$VmmVM belum join vdc.lab (PartOfDomain=False). Jalankan Build-Lab.ps1 -StartPhase 5." }
    Write-Step "$VmmVM sudah join domain (dicek PartOfDomain)."

    $cpu = (Get-VMProcessor -VMName $VmmVM).Count
    $mem = Get-VMMemory -VMName $VmmVM
    Write-Step ("{0}: {1} vCPU, dynamic memory={2}, startup {3} GB, maks {4} GB" -f $VmmVM, $cpu, $mem.DynamicMemoryEnabled, ($mem.Startup / 1GB), ($mem.Maximum / 1GB))
    if ($mem.Startup -lt 4GB -and $mem.Maximum -lt 4GB) { Write-Warning "VMM 2025 butuh min. 4 GB RAM; $VmmVM diberi kurang dari itu." }
    Write-Step "RAM laptop ~$ramGB GB -> SQL max server memory $SqlMaxMB MB"

    $sqlIso = Join-Path $MediaPath $SqlIsoName
    $vmmZip = Join-Path $MediaPath 'SCVMM_2025.zip'
    $adkExe = Join-Path $MediaPath 'adksetup.exe'
    $peExe  = Join-Path $MediaPath 'adkwinpesetup.exe'
    foreach ($f in $sqlIso, $vmmZip, $adkExe, $peExe) { if (-not (Test-Path $f)) { throw "File tidak ditemukan: $f" } }
    foreach ($e in $adkExe, $peExe) {
        $v = (Get-Item $e).VersionInfo.ProductVersion
        Write-Step "$(Split-Path $e -Leaf) versi $v"
        if ([version]($v -replace '[^0-9.].*$', '') -lt [version]'10.1.26100.0') {
            Write-Warning "$(Split-Path $e -Leaf) versi $v lebih lama dari ADK untuk Windows 11 24H2 / Server 2025 (10.1.26100). VMM 2025 butuh ADK Windows 11 + Server 2025."
        }
    }

    New-Item $CachePath -ItemType Directory -Force | Out-Null

    # --- ekstrak SCVMM_2025.zip dan cari setup.exe VMM (harus ada amd64\Setup\VMServer.ini di sebelahnya)
    $vmmDir = Join-Path $CachePath 'VMM'
    if (-not (Test-Path "$vmmDir\.extract-ok")) {
        if (Test-Path $vmmDir) { Remove-Item $vmmDir -Recurse -Force }
        Write-Step 'ekstrak SCVMM_2025.zip...'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($vmmZip, $vmmDir)
        Set-Content "$vmmDir\.extract-ok" (Get-Date -Format s)
    }
    $setup = Get-ChildItem $vmmDir -Recurse -Filter 'setup.exe' |
        Where-Object { Test-Path (Join-Path $_.DirectoryName 'amd64\Setup\VMServer.ini') } | Select-Object -First 1
    if (-not $setup) {
        Write-Host "`n  Isi SCVMM_2025.zip (3 tingkat pertama):" -ForegroundColor Yellow
        Get-ChildItem $vmmDir -Recurse -Depth 2 | Select-Object -First 40 |
            ForEach-Object { Write-Host ("    {0}  {1:N0} KB" -f $_.FullName.Substring($vmmDir.Length), ($_.Length / 1KB)) }
        throw 'Media setup VMM (setup.exe + amd64\Setup\VMServer.ini) tidak ditemukan di SCVMM_2025.zip. Kirim daftar di atas; jangan diekstrak manual dulu.'
    }
    $vmmRel = $setup.DirectoryName.Substring($vmmDir.Length).TrimStart('\')
    Write-Step "setup VMM: \VMM\$vmmRel\setup.exe (versi $($setup.VersionInfo.ProductVersion))"

    # --- layout offline ADK + WinPE (sekali saja; butuh internet di laptop)
    foreach ($item in @(@{ Exe = $adkExe; Dir = (Join-Path $CachePath 'ADK') }, @{ Exe = $peExe; Dir = (Join-Path $CachePath 'WinPE') })) {
        $dir = $item.Dir; $leaf = Split-Path $item.Exe -Leaf
        if (Test-Path "$dir\.layout-ok") { Write-Step "layout $leaf sudah ada: $dir"; continue }
        if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
        New-Item $dir -ItemType Directory -Force | Out-Null
        Write-Step "$leaf /layout -> $dir (mengunduh dari internet, bisa lama)..."
        $p = Start-Process -FilePath $item.Exe -ArgumentList '/quiet', '/layout', "`"$dir`"" -Wait -PassThru
        if ($p.ExitCode -ne 0) { throw "$leaf /layout gagal (kode $($p.ExitCode)). Cek internet laptop; log ADK ada di $env:TEMP." }
        if (-not (Test-Path "$dir\Installers")) { throw "$leaf /layout selesai tetapi $dir\Installers tidak ada." }
        if (-not (Test-Path "$dir\$leaf")) { Copy-Item $item.Exe $dir }
        Set-Content "$dir\.layout-ok" (Get-Date -Format s)
        Write-Step ("layout {0}: {1:N1} GB" -f $leaf, ((Get-FolderBytes $dir) / 1GB))
    }

    # --- disk media (VHDX) berisi semua installer
    $attached = Get-VMHardDiskDrive -VMName $VmmVM | Where-Object Path -eq $MediaVhd
    if ($attached -and (Test-Path $MediaOk)) {
        Write-Step 'disk media sudah ada dan terpasang, dilewati.'
    } else {
        if ($attached) {
            # Sisa percobaan yang belum selesai: lepas dulu, lalu buat ulang.
            try { Invoke-VM $VmmVM $DomainCred { param($l) Get-Volume -FileSystemLabel $l -ErrorAction SilentlyContinue | Get-Partition | Get-Disk | Set-Disk -IsOffline $true } -ArgumentList $MediaLabel } catch {}
            $attached | Remove-VMHardDiskDrive
        }
        if (Test-Path $MediaVhd) { Dismount-VHD -Path $MediaVhd -ErrorAction SilentlyContinue; Remove-Item $MediaVhd -Force }
        Remove-Item $MediaOk -Force -ErrorAction SilentlyContinue

        $need = (Get-Item $sqlIso).Length + (Get-FolderBytes (Join-Path $CachePath 'ADK')) + (Get-FolderBytes (Join-Path $CachePath 'WinPE')) + (Get-FolderBytes $vmmDir)
        $sizeGB = [math]::Max(10, [math]::Ceiling($need * 1.15 / 1GB) + 2)
        $freeGB = [math]::Round((Get-PSDrive (Split-Path $LabPath -Qualifier).TrimEnd(':')).Free / 1GB)
        if ($freeGB -lt $sizeGB + 10) { throw "Ruang kosong di $(Split-Path $LabPath -Qualifier) hanya $freeGB GB; disk media butuh ~$sizeGB GB (+10 GB cadangan)." }

        Write-Step "membuat disk media $sizeGB GB (dynamic) dan menyalin installer..."
        New-VHD -Path $MediaVhd -SizeBytes ($sizeGB * 1GB) -Dynamic | Out-Null
        $disk = Mount-VHD -Path $MediaVhd -Passthru | Get-Disk
        try {
            Initialize-Disk -Number $disk.Number -PartitionStyle GPT
            $part = New-Partition -DiskNumber $disk.Number -UseMaximumSize -AssignDriveLetter
            $part | Format-Volume -FileSystem NTFS -NewFileSystemLabel $MediaLabel -Confirm:$false | Out-Null
            $L = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber).DriveLetter
            New-Item "${L}:\SQL", "${L}:\scripts" -ItemType Directory -Force | Out-Null
            Copy-Item $sqlIso "${L}:\SQL\$SqlIsoName"
            Copy-Item (Join-Path $CachePath 'ADK') "${L}:\ADK" -Recurse
            Copy-Item (Join-Path $CachePath 'WinPE') "${L}:\WinPE" -Recurse
            Copy-Item $vmmDir "${L}:\VMM" -Recurse
            Copy-Item (Join-Path $ScriptsRoot '05-scvmm\01-SQL-MaxMemory.ps1') "${L}:\scripts\"
        } finally {
            Dismount-VHD -Path $MediaVhd
        }
        Set-Content $MediaOk $vmmRel -Encoding ASCII
        Write-Step "disk media siap: $MediaVhd"
    }
}

# ================================================================= FASE 2
if ($StartPhase -le 2) {
    Write-Phase 2 "Disk media ke $VmmVM, svc-vmm admin lokal, cek jaringan"
    $G = Get-GuestMediaDrive
    Write-Step "disk media terlihat di $VmmVM sebagai ${G}:"
    $r = Invoke-VM $VmmVM $DomainCred {
        param($hosts)
        if (-not (Get-LocalGroupMember -Group Administrators | Where-Object Name -eq 'VDC\svc-vmm')) { Add-LocalGroupMember -Group Administrators -Member 'VDC\svc-vmm' }
        $out = foreach ($h in @($hosts) + 'CLU-SITEA') {
            $fq = "$h.vdc.lab"
            $ip = try { @(Resolve-DnsName $fq -Type A -ErrorAction Stop | Where-Object IPAddress)[0].IPAddress } catch { $null }
            $wr = if ($ip) { [bool](Test-NetConnection $fq -Port 5985 -WarningAction SilentlyContinue).TcpTestSucceeded } else { $false }
            [pscustomobject]@{ Name = $fq; IP = "$ip"; WinRM5985 = "$wr" }
        }
        [pscustomobject]@{
            FreeC  = [math]::Round((Get-PSDrive C).Free / 1GB)
            MemGB  = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
            Checks = $out
        }
    } -ArgumentList (, $HostNames)
    Write-Step "C: kosong $($r.FreeC) GB, RAM terlihat di guest $($r.MemGB) GB; VDC\svc-vmm ada di Administrators lokal."
    $r.Checks | Format-Table Name, IP, WinRM5985 -AutoSize | Out-String | Write-Host
    $bad = @($r.Checks | Where-Object { -not $_.IP -or $_.WinRM5985 -ne 'True' })
    if ($bad) { throw "Dari $VmmVM tidak bisa resolve/mencapai: $($bad.Name -join ', '). Cek RTR-01 (routing Site A-B) dan DNS DC-01/DC-02." }
    if ($r.FreeC -lt 20) { throw "C: di $VmmVM hanya $($r.FreeC) GB kosong; SQL + VMM + ADK butuh lebih (disarankan >= 20 GB)." }
}

# ================================================================= FASE 3
if ($StartPhase -le 3) {
    Write-Phase 3 'Windows ADK (Deployment Tools) + WinPE add-on'
    $G = Get-GuestMediaDrive
    Invoke-VMAsDomainAdmin -VMName $VmmVM -TimeoutMin 60 -Body (@'
$kit = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\Assessment and Deployment Kit'
function Install-Kit($exe, $argList, $check, $label) {
    if (Test-Path $check) { "$label sudah terpasang."; return }
    "memasang $label ..."
    $p = Start-Process -FilePath $exe -ArgumentList $argList -Wait -PassThru
    if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) { throw "$label gagal (kode $($p.ExitCode)). Log ADK: $env:TEMP" }
    if (-not (Test-Path $check)) { throw "$label selesai (kode $($p.ExitCode)) tetapi $check tidak ada." }
    "$label terpasang (kode $($p.ExitCode))."
}
Install-Kit '__G__:\ADK\adksetup.exe' '/quiet /norestart /ceip off /features OptionId.DeploymentTools' "$kit\Deployment Tools" 'ADK Deployment Tools'
Install-Kit '__G__:\WinPE\adkwinpesetup.exe' '/quiet /norestart /ceip off /features OptionId.WindowsPreinstallationEnvironment' "$kit\Windows Preinstallation Environment" 'ADK WinPE add-on'
'@).Replace('__G__', $G)
}

# ================================================================= FASE 4
if ($StartPhase -le 4) {
    Write-Phase 4 'SQL Server 2022 (MSSQLSERVER) + max server memory'
    $G = Get-GuestMediaDrive
    Write-Step 'instal SQL Server senyap (bisa 10-30 menit)...'
    Invoke-VMAsDomainAdmin -VMName $VmmVM -TimeoutMin 60 -Body (@'
if (Get-Service MSSQLSERVER -ErrorAction SilentlyContinue) {
    'SQL Server (MSSQLSERVER) sudah terpasang.'
} else {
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
            throw "Setup SQL Server gagal (kode $($p.ExitCode)). Log lengkap: $sum"
        }
        "Setup SQL Server selesai (kode $($p.ExitCode))."
        if (Test-Path $sum) { Get-Content $sum -TotalCount 12 }
    } finally {
        Dismount-DiskImage -ImagePath $iso | Out-Null
    }
}
'@).Replace('__G__', $G).Replace('__ISO__', $SqlIsoName)

    Restart-VMGuest -VMName $VmmVM -WaitCred $DomainCred
    $G = Get-GuestMediaDrive
    Write-Step "max server memory -> $SqlMaxMB MB (01-SQL-MaxMemory.ps1)"
    Invoke-VMAsDomainAdmin -VMName $VmmVM -Body (@'
for ($i = 0; $i -lt 30 -and (Get-Service MSSQLSERVER).Status -ne 'Running'; $i++) { Start-Service MSSQLSERVER -ErrorAction SilentlyContinue; Start-Sleep 5 }
$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
if (-not (Get-Command sqlcmd -ErrorAction SilentlyContinue)) { throw 'sqlcmd tidak ditemukan setelah instalasi SQL Server.' }
& '__G__:\scripts\01-SQL-MaxMemory.ps1' -MaxMB __MAX__
$v = (sqlcmd -S localhost -E -h -1 -W -Q "SET NOCOUNT ON; SELECT CAST(value_in_use AS int) FROM sys.configurations WHERE name = 'max server memory (MB)'") -join ''
"max server memory (value_in_use) = $v MB"
if ($v.Trim() -ne '__MAX__') { throw "max server memory belum __MAX__ MB." }
'@).Replace('__G__', $G).Replace('__MAX__', "$SqlMaxMB")
}

# ================================================================= FASE 5
if ($StartPhase -le 5) {
    Write-Phase 5 'SCVMM 2025 (akun layanan VDC\svc-vmm, DKM VMMDKM)'
    $G = Get-GuestMediaDrive
    $vmmRel = (Get-Content $MediaOk -TotalCount 1).Trim()
    $guestSetup = ((@("${G}:\VMM", $vmmRel, 'setup.exe') | Where-Object { $_ }) -join '\')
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
    Write-Step "instal VMM senyap dari $guestSetup (bisa 15-40 menit)..."
    Invoke-VMAsDomainAdmin -VMName $VmmVM -TimeoutMin 90 -WithLabPassword -Body (@'
if (Get-Service SCVMMService -ErrorAction SilentlyContinue) {
    'VMM sudah terpasang.'
} else {
    $a = '/server /i /f C:\LabTmp\VMServer.ini /VmmServiceDomain VDC /VmmServiceUserName svc-vmm /VmmServiceUserPassword "' + $LabPw + '" /IACCEPTSCEULA'
    $p = Start-Process -FilePath '__SETUP__' -ArgumentList $a -Wait -PassThru
    "setup.exe VMM selesai (kode $($p.ExitCode))."
    # Jaga-jaga jika setup.exe kembali sebelum instalasi selesai: tunggu layanan muncul.
    for ($i = 0; $i -lt 45 -and -not (Get-Service SCVMMService -ErrorAction SilentlyContinue); $i++) { Start-Sleep 20 }
    if (-not (Get-Service SCVMMService -ErrorAction SilentlyContinue)) {
        $log = Get-ChildItem 'C:\ProgramData\VMMLogs' -Filter *.log -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($log) { "--- $($log.FullName) (60 baris terakhir) ---"; Get-Content $log.FullName -Tail 60 }
        throw 'Layanan SCVMMService tidak ada setelah setup VMM. Lihat C:\ProgramData\VMMLogs di SCVMM-01.'
    }
}
for ($i = 0; $i -lt 40 -and (Get-Service SCVMMService).Status -ne 'Running'; $i++) { Start-Service SCVMMService -ErrorAction SilentlyContinue; Start-Sleep 15 }
$svc = Get-CimInstance Win32_Service -Filter "Name='SCVMMService'"
"SCVMMService: $($svc.State), akun $($svc.StartName)"
if ($svc.State -ne 'Running') { throw 'SCVMMService tidak Running.' }
# Proses tugas bisa dimulai sebelum setup VMM menambah folder modulnya ke PSModulePath (Machine): muat ulang.
$env:PSModulePath = (@($env:PSModulePath -split ';') + @([Environment]::GetEnvironmentVariable('PSModulePath', 'Machine') -split ';') | Where-Object { $_ } | Select-Object -Unique) -join ';'
Import-Module VirtualMachineManager
Get-SCVMMServer -ComputerName $env:COMPUTERNAME | Out-Null
'Koneksi ke VMM server OK.'
'@).Replace('__SETUP__', $guestSetup)
}

# ================================================================= FASE 6
if ($StartPhase -le 6) {
    Write-Phase 6 'Tambah CLU-SITEA + HV-DRC-01 ke SCVMM'
    # VMM menolak akun layanannya sendiri (VDC\svc-vmm) sebagai Run As untuk host (Error ID 10421).
    # Karena itu host dikelola dengan akun terpisah VDC\svc-vmmhost (password lab), admin lokal di ketiga host.
    Write-Step 'DC-01: akun VDC\svc-vmmhost + replikasi AD ke DC-02'
    Invoke-VM 'DC-01' $DomainCred {
        param($pw)
        if (-not (Get-ADUser -Filter "SamAccountName -eq 'svc-vmmhost'")) {
            New-ADUser -Name 'svc-vmmhost' -SamAccountName 'svc-vmmhost' -UserPrincipalName 'svc-vmmhost@vdc.lab' -Description 'Run As SCVMM untuk host Hyper-V' `
                -AccountPassword (ConvertTo-SecureString $pw -AsPlainText -Force) -Enabled $true -PasswordNeverExpires $true
            'akun svc-vmmhost dibuat.'
        } else { 'akun svc-vmmhost sudah ada.' }
        # Host Site B (HV-DRC-01) dan SCVMM-01 memakai DC-02: dorong perubahan ke DC-02 sekarang.
        repadmin /syncall DC-01 /AdeP | Out-Null
    } -ArgumentList $Pw | ForEach-Object { Write-Step $_ }
    # Port agen VMM (SMB 445/139, RPC 135, WinRM 5985) di host; nyalakan grup aturan bawaannya.
    foreach ($h in $HostNames) {
        Invoke-VM $h $DomainCred {
            foreach ($g in 'File and Printer Sharing', 'Windows Management Instrumentation (WMI)', 'Windows Remote Management') {
                Enable-NetFirewallRule -DisplayGroup $g -ErrorAction SilentlyContinue
            }
            # Akun baru bisa belum tereplikasi ke DC situs ini: coba ulang hingga 5 menit.
            for ($i = 0; $i -lt 30; $i++) {
                if (Get-LocalGroupMember -Group Administrators | Where-Object Name -eq 'VDC\svc-vmmhost') { return }
                try { Add-LocalGroupMember -Group Administrators -Member 'VDC\svc-vmmhost' -ErrorAction Stop; return } catch { Start-Sleep 10 }
            }
            throw 'VDC\svc-vmmhost tidak bisa ditambahkan ke Administrators lokal (akun belum tereplikasi?).'
        }
        Write-Step "${h}: firewall File and Printer Sharing / WMI / WinRM aktif; VDC\svc-vmmhost admin lokal"
    }
    # --- MPIO: saat cluster ditambahkan, VMM menulis daftar perangkat MPIO di node dan "meng-claim" disk.
    # Dengan iSCSI + MPIO yang sedang dipakai, itu memutus-sambung jalur iSCSI (PnP) -> CSV pause, VM PausedCritical
    # (terjadi di uji 16-12-2026). Pencegahan (learn.microsoft.com/system-center/vmm/hyper-v-mpio): isi daftar itu
    # lebih dulu. Node yang belum lengkap dikosongkan (drain + CSV/quorum dipindah), diisi, di-restart, lalu kembali.
    $mpioIds = @('NETAPP|LUN', 'NETAPP|LUN C-Mode', 'EMC|SYMMETRIX', 'HP|HSV300', 'DGC|DISK', 'DGC|LUNZ', 'DGC|RAID 0',
        'DGC|RAID 1', 'DGC|RAID 10', 'DGC|RAID 3', 'DGC|RAID 5', 'DGC|VRAID', '3PARdata|VV', 'EQLOGIC_|100E-00', 'IBM|2145')
    foreach ($node in 'HV-NODE-01', 'HV-NODE-02') {
        $other = if ($node -eq 'HV-NODE-01') { 'HV-NODE-02' } else { 'HV-NODE-01' }
        $missing = @(Invoke-VM $node $DomainCred {
            param([string[]]$ids)
            $have = @(Get-MSDSMSupportedHW | ForEach-Object { "$($_.VendorId)|$($_.ProductId)" })
            @($ids | Where-Object { $have -notcontains $_ })
        } -ArgumentList (, $mpioIds))
        if (-not $missing) { Write-Step "${node}: daftar MPIO untuk VMM sudah lengkap."; continue }
        Write-Step "${node}: $($missing.Count) ID MPIO belum ada -> drain (VM live migration), pindahkan CSV + quorum ke $other"
        Invoke-VMAsDomainAdmin -VMName $node -TimeoutMin 20 -Body @'
Suspend-ClusterNode -Name $env:COMPUTERNAME -Drain -Wait | Out-Null
$other = @(Get-ClusterNode | Where-Object { $_.Name -ne $env:COMPUTERNAME })[0].Name
Get-ClusterSharedVolume | Where-Object { "$($_.OwnerNode)" -eq $env:COMPUTERNAME } | ForEach-Object { Move-ClusterSharedVolume -Name $_.Name -Node $other | Out-Null }
if ("$((Get-ClusterGroup -Name 'Cluster Group').OwnerNode)" -eq $env:COMPUTERNAME) { Move-ClusterGroup -Name 'Cluster Group' -Node $other | Out-Null }
Get-ClusterGroup | ForEach-Object { "  {0}: {1} di {2}" -f $_.Name, "$($_.State)", "$($_.OwnerNode)" }
'@
        Invoke-VM $node $DomainCred {
            param([string[]]$ids)
            foreach ($i in $ids) { $v, $p = $i -split '\|', 2; New-MSDSMSupportedHW -VendorId $v -ProductId $p | Out-Null }
        } -ArgumentList (, $missing)
        Restart-VMGuest -VMName $node -WaitCred $DomainCred
        $deadline = (Get-Date).AddMinutes(10); $st = ''
        while ($st -notin 'Up', 'Paused' -and (Get-Date) -lt $deadline) {
            Start-Sleep 15
            try { $st = Invoke-VM $other $DomainCred { param($n) "$((Get-ClusterNode -Name $n).State)" } -ArgumentList $node } catch {}
        }
        if ($st -notin 'Up', 'Paused') { throw "$node belum kembali ke cluster (State=$st) setelah restart." }
        Invoke-VMAsDomainAdmin -VMName $node -Body @'
if ("$((Get-ClusterNode -Name $env:COMPUTERNAME).State)" -eq 'Paused') { Resume-ClusterNode -Name $env:COMPUTERNAME -Failback NoFailback | Out-Null }
"node ${env:COMPUTERNAME}: $((Get-ClusterNode -Name $env:COMPUTERNAME).State)"
'@
        $deadline = (Get-Date).AddMinutes(5); $csvOk = $false
        while (-not $csvOk -and (Get-Date) -lt $deadline) {
            Start-Sleep 10
            try { $csvOk = -not (Invoke-VM $other $DomainCred { @(Get-ClusterSharedVolumeState | Where-Object { "$($_.StateInfo)" -ne 'Direct' }).Count }) } catch {}
        }
        if (-not $csvOk) { throw "CSV belum Direct di semua node setelah $node kembali. Berhenti sebelum menambah cluster ke VMM." }
        Write-Step "${node}: ID MPIO ditambahkan, node kembali, CSV Direct di semua node."
    }
    Write-Step 'Run As account, host group, tambah host (agen VMM dipasang ke host; 10-30 menit)...'
    Invoke-VMAsDomainAdmin -VMName $VmmVM -TimeoutMin 60 -WithLabPassword -Body @'
# Proses tugas bisa dimulai sebelum setup VMM menambah folder modulnya ke PSModulePath (Machine): muat ulang.
$env:PSModulePath = (@($env:PSModulePath -split ';') + @([Environment]::GetEnvironmentVariable('PSModulePath', 'Machine') -split ';') | Where-Object { $_ } | Select-Object -Unique) -join ';'
Import-Module VirtualMachineManager
Get-SCVMMServer -ComputerName $env:COMPUTERNAME | Out-Null
$ra = Get-SCRunAsAccount -Name 'RA-vmm-host' -ErrorAction SilentlyContinue
if (-not $ra) {
    $c  = New-Object System.Management.Automation.PSCredential('VDC\svc-vmmhost', (ConvertTo-SecureString $LabPw -AsPlainText -Force))
    $ra = New-SCRunAsAccount -Name 'RA-vmm-host' -Credential $c -Description 'VDC\svc-vmmhost untuk host Hyper-V'
    'Run As account RA-vmm-host (VDC\svc-vmmhost) dibuat.'
}
$root = Get-SCVMHostGroup | Where-Object { $_.Path -eq 'All Hosts' }
foreach ($g in 'Site-A', 'Site-B') {
    if (-not (Get-SCVMHostGroup | Where-Object { $_.Name -eq $g })) { New-SCVMHostGroup -Name $g -ParentHostGroup $root | Out-Null; "Host group $g dibuat." }
}
$hgA = Get-SCVMHostGroup | Where-Object { $_.Name -eq 'Site-A' }
$hgB = Get-SCVMHostGroup | Where-Object { $_.Name -eq 'Site-B' }
# Catatan cluster setengah jadi (node tertahan 'Adding' karena job Add gagal, mis. Error ID 10421):
# hapus catatannya dari database VMM saja (-Force: tanpa menghubungi host), lalu tambahkan ulang.
# Cluster, node, dan VM-nya sendiri tidak diubah.
foreach ($clu in @(Get-SCVMHostCluster | Where-Object { $_.Name -like 'CLU-SITEA*' })) {
    # Status node dibaca lewat Get-SCVMHost (di sini 'Adding'); lewat $clu.Nodes status yang sama tampil sebagai 'Pending'.
    $stuck = @(Get-SCVMHost | Where-Object { "$($_.HostCluster)" -like 'CLU-SITEA*' -and "$($_.OverallState)" -in 'Adding', 'Pending' })
    $busy  = @(Get-SCJob -All | Where-Object { "$($_.Status)" -eq 'Running' -and $_.Name -like 'Add*' })
    if ($stuck -and -not $busy) {
        "CLU-SITEA setengah ditambahkan (node Adding: $(($stuck | ForEach-Object { $_.Name }) -join ', ')); catatan lama dihapus dari VMM."
        Remove-SCVMHostCluster -VMHostCluster $clu -Force -Confirm:$false | Out-Null
        foreach ($n in @(Get-SCVMHost | Where-Object { $_.Name -like 'HV-NODE-0*' })) { Remove-SCVMHost -VMHost $n -Force -Confirm:$false | Out-Null; "catatan host $($n.Name) dihapus dari VMM." }
    } elseif ($stuck) { throw 'CLU-SITEA masih dalam proses Add (ada job Add* Running). Tunggu job selesai di konsol VMM (Jobs), lalu ulangi -StartPhase 6.' }
}
if (Get-SCVMHostCluster | Where-Object { $_.Name -like 'CLU-SITEA*' }) { 'CLU-SITEA sudah ada di VMM.' }
else { 'menambahkan CLU-SITEA.vdc.lab ...'; Add-SCVMHostCluster -Name 'CLU-SITEA.vdc.lab' -VMHostGroup $hgA -Credential $ra | Out-Null; 'CLU-SITEA ditambahkan.' }
if (Get-SCVMHost | Where-Object { $_.Name -like 'HV-DRC-01*' }) { 'HV-DRC-01 sudah ada di VMM.' }
else { 'menambahkan HV-DRC-01.vdc.lab ...'; Add-SCVMHost -ComputerName 'HV-DRC-01.vdc.lab' -VMHostGroup $hgB -Credential $ra | Out-Null; 'HV-DRC-01 ditambahkan.' }
# Sisa percobaan lama: Run As dengan akun layanan VMM tidak bisa dipakai untuk host (Error ID 10421).
# Penghapusan tidak wajib: VMM menolaknya (Error ID 26407) selama ada consumer, mis. job gagal yang mereferensikannya.
foreach ($old in @(Get-SCRunAsAccount -Name 'RA-svc-vmm' -ErrorAction SilentlyContinue)) {
    try { Remove-SCRunAsAccount -RunAsAccount $old -Confirm:$false -ErrorAction Stop | Out-Null; 'Run As account lama RA-svc-vmm dihapus.' }
    catch { "Run As account lama RA-svc-vmm dibiarkan (masih punya consumer; tidak dipakai untuk host): $($_.Exception.Message.Split([char]10)[0])" }
}
'@
}

# ================================================================= FASE 7
if ($StartPhase -le 7) {
    Write-Phase 7 'Verifikasi host + VM-APP-01'
    $out = Invoke-VMAsDomainAdmin -VMName $VmmVM -TimeoutMin 20 -Body @'
# Proses tugas bisa dimulai sebelum setup VMM menambah folder modulnya ke PSModulePath (Machine): muat ulang.
$env:PSModulePath = (@($env:PSModulePath -split ';') + @([Environment]::GetEnvironmentVariable('PSModulePath', 'Machine') -split ';') | Where-Object { $_ } | Select-Object -Unique) -join ';'
Import-Module VirtualMachineManager
Get-SCVMMServer -ComputerName $env:COMPUTERNAME | Out-Null
$want = 'HV-NODE-01', 'HV-NODE-02', 'HV-DRC-01'
Get-SCVMHost | Where-Object { $want -contains $_.Name.Split('.')[0].ToUpper() } | ForEach-Object { Read-SCVMHost -VMHost $_ | Out-Null }
$deadline = (Get-Date).AddMinutes(10)
do {
    $hosts = @(Get-SCVMHost | Where-Object { $want -contains $_.Name.Split('.')[0].ToUpper() })
    $hostOk = ($hosts.Count -eq 3) -and -not ($hosts | Where-Object { "$($_.CommunicationState)" -ne 'Responding' -or "$($_.OverallState)" -ne 'OK' })
    if (-not $hostOk) { Start-Sleep 30 }
} until ($hostOk -or (Get-Date) -gt $deadline)
$hosts | Select-Object Name, @{ n = 'OverallState'; e = { "$($_.OverallState)" } }, @{ n = 'Communication'; e = { "$($_.CommunicationState)" } }, @{ n = 'Cluster'; e = { "$($_.HostCluster)" } } | Format-Table -AutoSize
# Status VM di VMM bisa tertinggal (mis. UnsupportedCluster setelah node restart/VM pindah); refresh VM dulu.
$vmDeadline = (Get-Date).AddMinutes(5)
do {
    Get-SCVirtualMachine -Name 'VM-APP-01' | ForEach-Object { try { Read-SCVirtualMachine -VM $_ -ErrorAction Stop | Out-Null } catch { "refresh $($_.Exception.Message.Split([char]10)[0])" } }
    $vms = @(Get-SCVirtualMachine -Name 'VM-APP-01')
    $vmOk = [bool]($vms | Where-Object { "$($_.Status)" -eq 'Running' -and "$($_.VMHost)" -match 'HV-NODE-0[12]' })
    if (-not $vmOk) { Start-Sleep 30 }
} until ($vmOk -or (Get-Date) -gt $vmDeadline)
$vms | Select-Object Name, @{ n = 'VMHost'; e = { "$($_.VMHost)" } }, @{ n = 'Status'; e = { "$($_.Status)" } }, @{ n = 'UnsupportedReason'; e = { "$($_.UnsupportedReason)" } } | Format-Table -AutoSize
$webOk = try { (Invoke-WebRequest 'http://10.10.10.100' -UseBasicParsing -TimeoutSec 10).Content -match 'masih hidup' } catch { $false }
"CEK-HOST=$hostOk"
"CEK-VM=$vmOk"
"CEK-WEB=$webOk"
'@
    $out | ForEach-Object { Write-Host $_ }
    $text = $out -join "`n"
    $checks = [ordered]@{
        'Ketiga host OverallState OK + Responding' = $text -match 'CEK-HOST=True'
        'VM-APP-01 Running di HV-NODE-01/02'       = $text -match 'CEK-VM=True'
        'Web 10.10.10.100 menjawab dari SCVMM-01'  = $text -match 'CEK-WEB=True'
    }
    Write-Host ''
    foreach ($k in $checks.Keys) {
        $ok = $checks[$k]
        Write-Host ("  {0}: {1}" -f $(if ($ok) { 'LULUS' } else { 'GAGAL' }), $k) -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
    }
    if ($checks.Values -contains $false) { Write-Warning 'Ada cek GAGAL. Lihat tabel di atas (mis. OverallState NeedsAttention = peringatan host di konsol VMM).' }
}

# ================================================================= FASE 8
if ($StartPhase -le 8) {
    Write-Phase 8 'Lepas disk media'
    if ($KeepMedia) {
        Write-Step '-KeepMedia: disk media tetap terpasang.'
    } else {
        $d = Get-VMHardDiskDrive -VMName $VmmVM | Where-Object Path -eq $MediaVhd
        if ($d) {
            try { Invoke-VM $VmmVM $DomainCred { param($l) Get-Volume -FileSystemLabel $l -ErrorAction SilentlyContinue | Get-Partition | Get-Disk | Set-Disk -IsOffline $true } -ArgumentList $MediaLabel } catch {}
            $d | Remove-VMHardDiskDrive
            Write-Step "disk media dilepas dari $VmmVM (file $MediaVhd tetap ada; aman dihapus jika tidak diulang)."
        } else { Write-Step 'disk media tidak terpasang.' }
    }
    Write-Host "`nSelesai. Konsol VMM: login ke $VmmVM (vmconnect localhost $VmmVM) -> Virtual Machine Manager Console -> localhost:8100." -ForegroundColor Green
}
