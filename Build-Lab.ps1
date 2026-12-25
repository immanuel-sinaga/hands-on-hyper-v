#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membangun lab "Hands-on Hyper-V" di satu laptop: dua site, tujuh VM, Failover Cluster, SCVMM, dan Hyper-V Replica.

.DESCRIPTION
    Simpan file ini di folder yang sama dengan unduhan, lalu jalankan. Script membuka menu:
      1  Bangun lab. Berhenti di tengah: melanjutkan dari fase terakhir. Lab sudah jadi: menyalakan semua VM
         dan memulihkan lab (juga setelah Uji 3 dan Uji 4).
      2  Periksa unduhan, dan buka halaman unduhannya.
      3  Jalankan uji.
      4  Periksa Hyper-V Replica.
      5  Hapus lab.
      6  Matikan lab dengan urutan yang aman, sebelum laptop dimatikan.
    Tanpa menu: pakai salah satu parameter di bawah.

    Laptop: RAM 32 GB, CPU 8 thread dengan virtualisasi aktif di BIOS, SSD 80 GB kosong, Windows 11 Pro + Hyper-V.

    Enam unduhan, di folder yang sama dengan file ini (tanpa SCVMM: cukup dua yang pertama):
      Windows Server 2025 (ISO)     https://www.microsoft.com/en-us/evalcenter/download-windows-server-2025
      Alpine Virtual 3.23.4 (ISO)   https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-virt-3.23.4-x86_64.iso
      SQL Server 2022 (ISO)         https://www.microsoft.com/en-us/evalcenter/download-sql-server-2022
      SCVMM 2025 (.zip)             https://www.microsoft.com/en-us/evalcenter/download-system-center-2025
      ADK + WinPE 10.1.26100 (exe)  https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install

    Fase:
      1  Golden Image dari ISO Windows, dua virtual switch, tujuh VM
      2  Router RTR-01 (Alpine)
      3  DC-01: forest vdc.lab
      4  Site, akun SCVMM, DC-02
      5  Hyper-V dan SET di ketiga host; semua server masuk domain
      6  iSCSI Target di DC-01, initiator dan MPIO di kedua node
      7  Cluster CLU-SITEA, disk witness, CSV
      8  ADK, WinPE, dan SQL Server di SCVMM-01
      9  SCVMM 2025
     10  Cluster dan HV-DRC-01 ditambahkan ke SCVMM (sebelum ada VM di cluster)
     11  VM-APP-01 di cluster
     12  Hyper-V Replica dan IP failover
     13  Bersih-bersih dan pemeriksaan
    Fase 8-10 dilewati jika lab dibangun tanpa SCVMM.

.PARAMETER Build
    Menu 1 tanpa membuka menu: membangun, melanjutkan, atau menyalakan lab.
.PARAMETER Check
    Memeriksa Hyper-V Replica di kedua arah, lalu Test Failover. Tidak mengubah lab.
.PARAMETER Test
    Menjalankan uji otomatis dengan LULUS/GAGAL, misalnya -Test 1,2,3,4. Lab dipulihkan sesudahnya.
      1 kabel jaringan putus (SET)   2 Live Migration   3 server mati mendadak   4 Site A padam
.PARAMETER Remove
    Menghapus seluruh lab setelah Anda mengetik HAPUS. Unduhan tidak disentuh. TIDAK BISA DIBATALKAN.
.PARAMETER Stop
    Mematikan semua VM lab dengan urutan yang aman. Menyalakannya lagi: -Build.
.PARAMETER LabPath
    Tempat VM dan disknya. Default C:\HyperV-Lab. Hanya perlu disebut saat pertama kali.
.PARAMETER MediaPath
    Folder unduhan. Default: folder tempat file ini berada.
.PARAMETER SkipSCVMM
    Membangun lab tanpa SCVMM.
.PARAMETER StartPhase
    Memaksa mulai dari fase tertentu. Biasanya tidak perlu: script mengingat fase terakhir.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File C:\ISO\Build-Lab.ps1
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File C:\ISO\Build-Lab.ps1 -Build -LabPath D:\HyperV-Lab

.NOTES
    Hanya untuk belajar. Satu password dipakai untuk semua akun lab. Di laptop, password disimpan terenkripsi
    untuk akun Windows Anda (<LabPath>\lab-state.json) supaya tidak diminta lagi.

    Sudah ada NAT lain (Docker, lab lain)? Windows hanya mendukung satu. Catat dulu, lalu hapus:
        Get-NetNat | Format-List Name, InternalIPInterfaceAddressPrefix
        Remove-NetNat -Name '<nama>'

    Jika failover Uji 4 sudah dikunci (Remove Recovery Points), VM-APP-01 tinggal di Site B. Kembali ke Site A:
      a. Sambungkan lagi RTR-01 (SiteA), nyalakan DC-01 lalu kedua node; matikan VM-APP-01 lama di cluster.
      b. HV-DRC-01 > VM-APP-01 > Replication > Reverse Replication ke CLU-SITEA-RB.vdc.lab, Kerberos port 80.
      c. Di replika sisi cluster: Failover TCP/IP 10.10.10.100, 255.255.255.0, gateway 10.10.10.1, DNS 10.10.10.10.
      d. Shut Down VM-APP-01 di HV-DRC-01, lalu Planned Failover ke Site A.
#>
param(
    [switch]$Build,
    [switch]$Check,
    [string]$Test,
    [switch]$Remove,
    [switch]$Stop,
    [string]$LabPath,
    [switch]$SkipSCVMM,
    [ValidateRange(0, 13)] [int]$StartPhase = 0,
    [string]$MediaPath
)

$ErrorActionPreference = 'Stop'
$script:Step = 'persiapan'
trap {
    Write-Host "`n[BERHENTI] $script:Step`: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '           Perbaiki penyebabnya, lalu ulangi dari menu. Yang sudah selesai dilewati.' -ForegroundColor Yellow
    exit 1
}

# ================================================================= RENCANA LAB
$Domain    = 'vdc.lab'
$NetBios   = 'VDC'
$LaptopIP  = '10.10.10.254'
$FilePort  = 8080
$NatName   = 'LabTempNat'
$FwRule    = 'Lab temp HTTP 8080'
$VmmVM     = 'SCVMM-01'
$AppVM     = 'VM-APP-01'
$AppUrl    = 'http://10.10.10.100'
$Drc       = 'HV-DRC-01'
$Nodes     = 'HV-NODE-01', 'HV-NODE-02'
$Broker    = 'CLU-SITEA-RB'
$BrokerIp  = '10.10.10.31'
$Csv       = 'C:\ClusterStorage\Volume1'
$MediaLabel = 'LabMedia'
$DkmDn     = 'CN=VMMDKM,DC=vdc,DC=lab'
$TimeZone  = 'SE Asia Standard Time'   # WIB (UTC+07:00)
$WindowsVMs = 'DC-01', 'HV-NODE-01', 'HV-NODE-02', 'DC-02', 'HV-DRC-01', 'SCVMM-01'
$HvHosts = @(
    @{ Name = 'HV-NODE-01'; IP = '10.10.10.21'; GW = '10.10.10.1'; DNS = '10.10.10.10', '10.20.20.10' }
    @{ Name = 'HV-NODE-02'; IP = '10.10.10.22'; GW = '10.10.10.1'; DNS = '10.10.10.10', '10.20.20.10' }
    @{ Name = 'HV-DRC-01';  IP = '10.20.20.21'; GW = '10.20.20.1'; DNS = '10.20.20.10', '10.10.10.10' }
)

# ================================================================= ALAT BANTU
function Write-Phase($n, $text) { $script:Step = "Fase $n"; Write-Host "`n[$('#' * ($n - 1))>$('.' * (13 - $n))] Fase $n dari 13: $text" -ForegroundColor Cyan }
function Write-Step($text)      { Write-Host "  > $text" -ForegroundColor Gray }

$script:Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Stop-IfProblems {
    if ($script:Problems.Count -eq 0) { return }
    Write-Host ''
    $script:Problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki $($script:Problems.Count) masalah di atas, lalu ulangi dari menu." -ForegroundColor Yellow
    exit 1
}

# Selama script berjalan: laptop tidak Sleep, dan klik di jendela tidak menghentikan script (QuickEdit dimatikan).
function Enable-LongRun {
    try {
        Add-Type -Namespace Lab -Name Native -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int id);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint mode);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint mode);
'@
        [void][Lab.Native]::SetThreadExecutionState([uint32]2147483649)   # ES_CONTINUOUS + ES_SYSTEM_REQUIRED
        $h = [Lab.Native]::GetStdHandle(-10); $m = [uint32]0
        if ([Lab.Native]::GetConsoleMode($h, [ref]$m)) { [void][Lab.Native]::SetConsoleMode($h, ($m -band 4294967231) -bor 128) }
    } catch { Write-Warning "Matikan Sleep sendiri selama script berjalan ($($_.Exception.Message))." }
}

# ---------------------------------------------------------------- fase terakhir dan password (lab-state.json)
function Read-State {
    if (Test-Path $StateFile) { try { return (Get-Content $StateFile -Raw | ConvertFrom-Json) } catch { Write-Warning "$StateFile tidak terbaca, diabaikan." } }
    [pscustomobject]@{ Done = 0; SkipSCVMM = $false; Password = ''; Creating = '' }
}
function Save-State {
    New-Item $LabPath -ItemType Directory -Force | Out-Null
    $script:State | ConvertTo-Json | Set-Content $StateFile -Encoding ASCII
}
function Complete-Phase([int]$n) { if ($script:State.Done -lt $n) { $script:State.Done = $n; Save-State } }

function Get-LabPassword([switch]$New) {
    if ($script:State.Password) {
        try { return (ConvertTo-SecureString $script:State.Password) } catch { Write-Step 'password tersimpan tidak bisa dibuka di akun Windows ini.' }
    }
    if (-not $New) { return (Read-Host -AsSecureString 'Password lab (sama dengan saat lab dibuat)') }
    Write-Host "`nBuat password khusus lab: min. 8 karakter, berisi 3 dari huruf besar, huruf kecil, angka, simbol." -ForegroundColor Cyan
    while ($true) {
        $s  = Read-Host -AsSecureString 'Password lab'
        $p1 = [Net.NetworkCredential]::new('', $s).Password
        $kinds = @('[A-Z]', '[a-z]', '[0-9]', '[^A-Za-z0-9]' | Where-Object { $p1 -cmatch $_ }).Count
        if ($p1.Length -lt 8 -or $kinds -lt 3) { Write-Host '  Terlalu lemah: Windows Server akan menolaknya.' -ForegroundColor Yellow; continue }
        # Setup SCVMM menerima password lewat baris perintah.
        if ($p1 -match '"') { Write-Host '  Jangan pakai tanda kutip ganda (").' -ForegroundColor Yellow; continue }
        $p2 = [Net.NetworkCredential]::new('', (Read-Host -AsSecureString 'Ketik sekali lagi')).Password
        if ($p1 -cne $p2) { Write-Host '  Tidak sama, ulangi.' -ForegroundColor Yellow; continue }
        return $s
    }
}

# ---------------------------------------------------------------- PowerShell Direct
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
    throw "$VMName belum siap setelah $TimeoutMin menit. Lihat layarnya: Hyper-V Manager > $VMName > Connect. Masih menyiapkan Windows: tunggu, lalu ulangi dari menu. Sudah di layar login: password berbeda dengan saat VM dibuat. (Pesan terakhir: $last)"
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

# Menjalankan script di dalam VM sebagai VDC\Administrator lewat tugas terjadwal (token logon penuh),
# untuk perintah yang perlu menghubungi server lain (cluster, replikasi). Menghindari masalah "double hop".
# -WithLabPassword: baris $LabPw = '<password>' disisipkan di awal script tugas (akun layanan VMM, Run As).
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

# Cek nyata apakah VM sudah join domain. JANGAN menilai dari berhasil-tidaknya login VDC\Administrator:
# lewat PowerShell Direct, login itu ternyata bisa berhasil di server yang belum join (password lokal sama).
function Test-VMDomainJoined {
    param([string]$VMName)
    Wait-VMReady -VMName $VMName -Cred $LocalCred
    [bool](Invoke-VM $VMName $LocalCred { (Get-CimInstance Win32_ComputerSystem).PartOfDomain })
}

# $true jika server sudah menjadi domain controller vdc.lab: promosinya dilewati. Dibaca dari peran Windows, bukan dari
# berhasil-tidaknya login (alasannya sama dengan di atas); .\Administrator bisa ditolak setelah promosi.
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

# Promosi memutus sesi karena server restart, jadi berhasil atau tidaknya dibaca dari peran server sesudahnya.
function Confirm-Promotion([string]$VMName, [string]$Message) {
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Seconds 60
        if (Test-VMIsDC $VMName) { return }
    }
    throw "$VMName belum menjadi domain controller. $Message"
}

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

# Kedua node Up dan CSV Online. Dipakai saat melanjutkan setelah VM dinyalakan lagi.
function Wait-ClusterUp([int]$Minutes = 15) {
    Write-Step 'menunggu cluster (kedua node Up, CSV Online)...'
    $deadline = (Get-Date).AddMinutes($Minutes); $last = ''
    while ($true) {
        try {
            $last = Invoke-VM 'HV-NODE-01' $DomainCred {
                $up  = @(Get-ClusterNode | Where-Object { "$($_.State)" -eq 'Up' }).Count
                $csv = @(Get-ClusterSharedVolume | Where-Object { "$($_.State)" -eq 'Online' }).Count
                "UP=$up CSV=$csv"
            }
            if ($last -eq 'UP=2 CSV=1') { return }
        } catch { $last = $_.Exception.Message }
        if ((Get-Date) -gt $deadline) { throw "cluster belum siap setelah $Minutes menit ($last). Buka Failover Cluster Manager di HV-NODE-01." }
        Start-Sleep 15
    }
}
function Restart-ClusterNode([string]$Name) {
    Restart-VMGuest -VMName $Name -WaitCred $DomainCred
    $other = @($Nodes | Where-Object { $_ -ne $Name })[0]
    $deadline = (Get-Date).AddMinutes(10); $ok = $false
    while (-not $ok -and (Get-Date) -lt $deadline) {
        Start-Sleep 15
        try { $ok = Invoke-VM $other $DomainCred { param($x) "$((Get-ClusterNode -Name $x).State)" -eq 'Up' -and -not @(Get-ClusterSharedVolumeState | Where-Object { "$($_.StateInfo)" -ne 'Direct' }).Count } -ArgumentList $Name } catch {}
    }
    if (-not $ok) { throw "$Name belum Up dengan CSV Direct 10 menit setelah restart." }
}
# Disk cluster bisa tampil Online tetapi menolak tulisan ("Online (No Access)"); hanya uji tulis yang memastikan.
function Confirm-CsvWritable {
    $test = {
        param($csv)
        try { Set-Content -Path "$csv\_uji-tulis.tmp" -Value 'x' -ErrorAction Stop; 'OK' } catch { [string]$_.Exception.Message }
        Remove-Item "$csv\_uji-tulis.tmp" -Force -ErrorAction SilentlyContinue
    }
    $r = Invoke-VM 'HV-NODE-01' $DomainCred $test -ArgumentList $Csv
    if ($r -eq 'OK') { return }
    Write-Warning "disk cluster menolak tulisan ($r); kedua node di-restart bergantian."
    foreach ($n in 'HV-NODE-02', 'HV-NODE-01') { Restart-ClusterNode $n }
    $r = Invoke-VM 'HV-NODE-01' $DomainCred $test -ArgumentList $Csv
    if ($r -ne 'OK') { throw "disk cluster masih menolak tulisan: $r" }
}

# ---------------------------------------------------------------- blok yang berjalan di dalam VM
# Menunggu Windows selesai OOBE, lalu menghapus unattend.xml (berisi password teks biasa).
$FinishSetupBlock = {
    $state = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State'
    $done = $false
    for ($i = 0; $i -lt 60 -and -not $done; $i++) {
        $done = (Get-ItemProperty $state -ErrorAction SilentlyContinue).ImageState -eq 'IMAGE_STATE_COMPLETE'
        if (-not $done) { Start-Sleep 10 }
    }
    $file = "$env:SystemRoot\Panther\unattend.xml"
    if ($done -and (Test-Path $file)) { Remove-Item $file -Force }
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

# Admin lokal untuk akun SCVMM, dan firewall yang dipakai SCVMM ke host.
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

# ---------------------------------------------------------------- unduhan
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

# ---------------------------------------------------------------- internet dan server file untuk Alpine
# Lab berjalan offline. Selama dibangun, RTR-01 dan VM-APP-01 mengunduh paket lewat NAT laptop.
function Enable-LabInternet {
    $ifA = 'vEthernet (vSW-SiteA)'
    if (-not (Get-NetIPAddress -InterfaceAlias $ifA -IPAddress $LaptopIP -ErrorAction SilentlyContinue)) {
        New-NetIPAddress -InterfaceAlias $ifA -IPAddress $LaptopIP -PrefixLength 24 | Out-Null
    }
    if (-not (Get-NetNat -Name $NatName -ErrorAction SilentlyContinue)) {
        New-NetNat -Name $NatName -InternalIPInterfaceAddressPrefix '10.10.10.0/24' | Out-Null
    }
    Write-Step "laptop: $LaptopIP di $ifA + NAT $NatName"
}
# Server file kecil: Alpine mengambil script instalasinya dari laptop (akhir baris LF).
$script:FileServer = $null
function Start-LabFileServer {
    if (-not (Get-NetFirewallRule -DisplayName $FwRule -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $FwRule -Direction Inbound -Protocol TCP -LocalPort $FilePort -Action Allow -Profile Any | Out-Null
    }
    Write-WebFile
    $script:FileServer = Start-Job -ArgumentList $WebDir, $FilePort -ScriptBlock {
        param($root, $port)
        $l = [System.Net.HttpListener]::new(); $l.Prefixes.Add("http://+:$port/"); $l.Start()
        while ($l.IsListening) {
            $t = $l.GetContextAsync()
            while (-not $t.Wait(500)) { }   # menunggu bertahap agar Stop-Job tidak macet
            $c = $t.Result
            $p = Join-Path $root $c.Request.Url.AbsolutePath.TrimStart('/')
            if (Test-Path $p -PathType Leaf) {
                $b = [Text.Encoding]::UTF8.GetBytes(([IO.File]::ReadAllText($p) -replace "`r`n", "`n"))
                $c.Response.OutputStream.Write($b, 0, $b.Length)
                [IO.File]::WriteAllText("$p.diambil", 'ya')   # tanda bagi script: file ini sudah diambil VM
            } else { $c.Response.StatusCode = 404 }
            $c.Response.Close()
        }
    }
    # Pastikan benar-benar melayani sebelum perintah wget ditampilkan (mis. port 8080 dipakai program lain).
    for ($i = 0; $i -lt 15; $i++) {
        try {
            $wc = [Net.WebClient]::new(); $wc.Proxy = $null   # jangan lewat proxy Windows
            [void]$wc.DownloadString("http://${LaptopIP}:$FilePort/cek.txt"); return
        } catch { Start-Sleep 2 }
    }
    $why = (Receive-Job $script:FileServer -ErrorAction SilentlyContinue -ErrorVariable jobErr 2>&1 | Out-String) + ($jobErr | Out-String)
    throw "server file di port $FilePort tidak menjawab. Program lain memakai port itu? (Get-NetTCPConnection -LocalPort $FilePort) $why"
}
function Stop-LabFileServer {
    if ($script:FileServer) {
        Stop-Job $script:FileServer -ErrorAction SilentlyContinue
        Remove-Job $script:FileServer -Force -ErrorAction SilentlyContinue
        $script:FileServer = $null
    }
    Get-NetFirewallRule -DisplayName $FwRule -ErrorAction SilentlyContinue | Remove-NetFirewallRule
}

# ---------------------------------------------------------------- mengetik di konsol Alpine
# ISO Alpine tidak bisa dikendalikan lewat jaringan, jadi script mengetik di keyboard virtual VM
# (Msvm_Keyboard.TypeScancodes, learn.microsoft.com/windows/win32/hyperv_v2/msvm-keyboard).
function ConvertTo-Scancode([string]$Text) {
    $plain = @{ '1' = 2; '2' = 3; '3' = 4; '4' = 5; '5' = 6; '6' = 7; '7' = 8; '8' = 9; '9' = 10; '0' = 11; '-' = 12; '=' = 13
        'q' = 16; 'w' = 17; 'e' = 18; 'r' = 19; 't' = 20; 'y' = 21; 'u' = 22; 'i' = 23; 'o' = 24; 'p' = 25; "`n" = 28
        'a' = 30; 's' = 31; 'd' = 32; 'f' = 33; 'g' = 34; 'h' = 35; 'j' = 36; 'k' = 37; 'l' = 38; ';' = 39; "'" = 40
        'z' = 44; 'x' = 45; 'c' = 46; 'v' = 47; 'b' = 48; 'n' = 49; 'm' = 50; ',' = 51; '.' = 52; '/' = 53; ' ' = 57 }
    $shift = @{ '$' = 5; '&' = 8; '(' = 10; ')' = 11; '_' = 12; '|' = 43; ':' = 39; '>' = 52; '*' = 9 }
    foreach ($ch in $Text.ToCharArray()) {
        $c = [string]$ch
        if ($shift.ContainsKey($c)) { $k = $shift[$c]; , [byte[]](42, $k, ($k + 128), 170) }
        elseif ($plain.ContainsKey($c.ToLower())) {
            $k = $plain[$c.ToLower()]
            if ($c -cmatch '[A-Z]') { , [byte[]](42, $k, ($k + 128), 170) } else { , [byte[]]($k, ($k + 128)) }
        } else { throw "Karakter '$c' tidak ada di tabel keyboard." }
    }
}
$TypeBlock = {
    param([string]$vm, [string[]]$keys)
    $ErrorActionPreference = 'Stop'
    $cs = Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ComputerSystem -Filter "ElementName='$vm'"
    $kb = @(Get-CimAssociatedInstance -InputObject $cs -ResultClassName Msvm_Keyboard)[0]
    if (-not $kb) { throw "keyboard $vm tidak ditemukan." }
    foreach ($k in $keys) {
        $bytes = [byte[]]($k -split ',')
        $r = Invoke-CimMethod -InputObject $kb -MethodName TypeScancodes -Arguments @{ Scancodes = $bytes }
        if ($r.ReturnValue -ne 0) { throw "keyboard $vm menolak (kode $($r.ReturnValue))." }
        Start-Sleep -Milliseconds 20
    }
}
function Send-VMText([string]$VMName, [string]$HostVM, [string]$Text) {
    $keys = @(ConvertTo-Scancode $Text | ForEach-Object { $_ -join ',' })
    if ($HostVM) { Invoke-VM $HostVM $DomainCred $TypeBlock -ArgumentList $VMName, $keys }   # VM nested: dari host-nya
    else { & $TypeBlock $VMName $keys }
}
# Mengetik tiga baris di live ISO sampai VM mengambil script instalasinya. Gagal: tampilkan barisnya untuk diketik sendiri.
function Start-AlpineInstall([string]$VMName, [string]$HostVM, [string[]]$Lines, [string]$InstallScript) {
    $mark = Join-Path $WebDir "$InstallScript.diambil"
    Remove-Item $mark -Force -ErrorAction SilentlyContinue
    Write-Step "$VMName booting dari ISO; script mengetik sendiri di konsolnya..."
    for ($try = 1; $try -le 4; $try++) {
        Start-Sleep 40
        try {
            Send-VMText $VMName $HostVM "`n"; Start-Sleep 5
            Send-VMText $VMName $HostVM "root`n"; Start-Sleep 5
            foreach ($l in $Lines) { Send-VMText $VMName $HostVM "$l`n"; Start-Sleep 3 }
        } catch { Write-Step "percobaan ${try}: $($_.Exception.Message)" }
        for ($i = 0; $i -lt 20; $i++) { if (Test-Path $mark) { Write-Step "$VMName sedang diinstal."; return }; Start-Sleep 2 }
    }
    $where = if ($HostVM) { "Hyper-V Manager > $HostVM > Connect, login VDC\Administrator, lalu Hyper-V Manager di dalamnya > $VMName > Connect" }
             else { "Hyper-V Manager > $VMName > Connect" }
    Write-Host "`n  Mengetik otomatis tidak berhasil. Ketik sendiri tiga baris ini (script menunggu):" -ForegroundColor Yellow
    Write-Host "  $where. Login: root (tanpa password).`n" -ForegroundColor Yellow
    $Lines | ForEach-Object { Write-Host "    $_" -ForegroundColor Yellow }
    Write-Host ''
}

# ---------------------------------------------------------------- VM-APP-01
# VM-APP-01 di kedua node. $null = belum dibuat.
function Get-AppVm {
    foreach ($n in $Nodes) {
        $r = Invoke-VM $n $DomainCred {
            param($name)
            $v = Get-VM -Name $name -ErrorAction SilentlyContinue
            if (-not $v) { return }
            $d = @(Get-VMHardDiskDrive -VMName $name)[0]
            [pscustomobject]@{
                State      = "$($v.State)"
                Generation = $v.Generation
                RamMB      = [int]($v.MemoryStartup / 1MB)
                Dynamic    = [bool]$v.DynamicMemoryEnabled
                Path       = [string]$v.Path
                Disk       = [string]$d.Path
                DiskMB     = $(if ($d) { [int]((Get-VHD -Path $d.Path).FileSize / 1MB) } else { 0 })
                Switch     = [string]@(Get-VMNetworkAdapter -VMName $name)[0].SwitchName
                SecureBoot = $(if ($v.Generation -eq 2) { "$((Get-VMFirmware -VMName $name).SecureBoot)" } else { 'Off' })
                Iso        = [string]@(Get-VMDvdDrive -VMName $name | Where-Object Path)[0].Path
                Role       = [bool](Get-ClusterGroup -Name $name -ErrorAction SilentlyContinue)
            }
        } -ArgumentList $AppVM
        if ($r) { return ($r | Add-Member -NotePropertyName Node -NotePropertyValue $n -PassThru) }
    }
}
# Alpine sudah ada di disk: ISO dilepas (oleh script ini) dan disknya berisi.
function Test-Installed($v) { $v -and -not $v.Iso -and $v.DiskMB -gt 64 }
function Test-AppWeb { try { (Invoke-WebRequest $AppUrl -UseBasicParsing -TimeoutSec 5).Content -match 'masih hidup' } catch { $false } }

# ================================================================= SCRIPT ALPINE
# Dijalankan di dalam RTR-01 dan VM-APP-01; diambil dari laptop lewat server file di atas.
$RtrInstall = @'
#!/bin/sh
# Instal Alpine ke disk RTR-01 tanpa tanya-jawab, sebagai router antar-site.
# Dipanggil dari konsol RTR-01 (live ISO) oleh Build-Lab.ps1 fase 2, SETELAH NIC Site A diberi 10.10.10.1/24.
# Butuh internet lewat NAT sementara di laptop (10.10.10.254).
#
# NIC Site A dikenali dari alamat 10.10.10.1 yang baru diketik; NIC lain menjadi Site B.
# Gateway ke laptop dipakai selama build (VM-APP-01 mengunduh paket lewat RTR-01). Setelah
# Build-Lab menghapus NAT, rute itu tidak membawa ke mana pun dan tidak mengganggu lab.
set -eu
DISK="${DISK:-/dev/sda}"
LAPTOP="${LAPTOP:-10.10.10.254}"

A=""; B=""
for n in /sys/class/net/eth*; do
    n="${n##*/}"
    if [ -z "$A" ] && ip -4 addr show dev "$n" | grep -q 'inet 10\.10\.10\.1/24'; then A="$n"
    elif [ -z "$B" ]; then B="$n"; fi
done
[ -n "$A" ] || { echo "Tidak ada NIC dengan 10.10.10.1/24. Ketik ulang baris pertama." >&2; exit 1; }
[ -n "$B" ] || { echo "NIC kedua (Site B) tidak ditemukan." >&2; exit 1; }
echo "Site A = $A (10.10.10.1), Site B = $B (10.20.20.1)"

cat > /tmp/answers <<EOF
KEYMAPOPTS=none
HOSTNAMEOPTS=RTR-01
INTERFACESOPTS="auto lo
iface lo inet loopback

# Site A (vSW-SiteA)
auto $A
iface $A inet static
    address 10.10.10.1
    netmask 255.255.255.0
    gateway $LAPTOP

# Site B (vSW-SiteB)
auto $B
iface $B inet static
    address 10.20.20.1
    netmask 255.255.255.0
"
DNSOPTS="-d vdc.lab -n 1.1.1.1"
TIMEZONEOPTS=UTC
PROXYOPTS=none
APKREPOSOPTS="-1 -c"
USEROPTS=none
SSHDOPTS=none
NTPOPTS=none
DISKOPTS="-m sys $DISK"
LBUOPTS=none
APKCACHEOPTS=none
EOF

export ERASE_DISKS="$DISK"
setup-alpine -e -f /tmp/answers

# Cari partisi root (ext4) yang baru dibuat di disk.
ROOT="$(blkid | grep "^$DISK" | grep 'TYPE="ext4"' | head -n 1 | cut -d: -f1)"
[ -n "$ROOT" ] || { echo "Partisi root di $DISK tidak ditemukan." >&2; exit 1; }
mount "$ROOT" /mnt

# IP forwarding permanen (tanpa firewall antara Site A dan Site B, sesuai blueprint).
mkdir -p /mnt/etc/sysctl.d
echo 'net.ipv4.ip_forward=1' > /mnt/etc/sysctl.d/90-ip-forward.conf
ln -sf /etc/init.d/sysctl /mnt/etc/runlevels/boot/sysctl

umount /mnt
echo "Instalasi selesai. RTR-01 dimatikan; Build-Lab.ps1 melanjutkan."
sleep 3
poweroff
'@

$AppInstall = @'
#!/bin/sh
# Instal Alpine ke disk VM-APP-01 tanpa tanya-jawab, lalu siapkan first-boot
# yang menjalankan vm-app-01-setup.sh. Dipanggil dari konsol VM-APP-01
# (live ISO) oleh Build-Lab.ps1 fase 11. Butuh internet lewat RTR-01 -> NAT laptop.
set -eu
BASE="${BASE:-http://10.10.10.254:8080}"
DISK="${DISK:-/dev/sda}"

cat > /tmp/answers <<'EOF'
KEYMAPOPTS=none
HOSTNAMEOPTS=VM-APP-01
INTERFACESOPTS="auto lo
iface lo inet loopback

auto eth0
iface eth0 inet static
    address 10.10.10.100
    netmask 255.255.255.0
    gateway 10.10.10.1
"
DNSOPTS="-d vdc.lab -n 1.1.1.1"
TIMEZONEOPTS=UTC
PROXYOPTS=none
APKREPOSOPTS="-1 -c"
USEROPTS=none
SSHDOPTS=none
NTPOPTS=none
DISKOPTS="-m sys $DISK"
LBUOPTS=none
APKCACHEOPTS=none
EOF
sed -i "s|\$DISK|$DISK|" /tmp/answers

export ERASE_DISKS="$DISK"
setup-alpine -e -f /tmp/answers

# Cari partisi root (ext4) yang baru dibuat di disk.
ROOT="$(blkid | grep "^$DISK" | grep 'TYPE="ext4"' | head -n 1 | cut -d: -f1)"
[ -n "$ROOT" ] || { echo "Partisi root di $DISK tidak ditemukan." >&2; exit 1; }
mount "$ROOT" /mnt

mkdir -p /mnt/root/lab
wget -qO /mnt/root/lab/vm-app-01-setup.sh "$BASE/vm-app-01-setup.sh"
wget -qO /mnt/root/lab/hv_set_ifconfig    "$BASE/hv_set_ifconfig"

mkdir -p /mnt/etc/local.d
cat > /mnt/etc/local.d/00-firstboot.start <<'EOF'
#!/bin/sh
if [ -f /root/lab/vm-app-01-setup.sh ] && [ ! -f /root/lab/.done ]; then
    sh /root/lab/vm-app-01-setup.sh > /var/log/firstboot.log 2>&1 && touch /root/lab/.done
fi
EOF
chmod +x /mnt/etc/local.d/00-firstboot.start
ln -sf /etc/init.d/local /mnt/etc/runlevels/default/local

umount /mnt
echo "Instalasi selesai. VM-APP-01 dimatikan; Build-Lab.ps1 melanjutkan."
sleep 3
poweroff
'@

$AppSetup = @'
#!/bin/sh
# ============================================================================================
# VM-APP-01: beban uji (Alpine, nested di cluster CLU-SITEA)
#
# Hasil:
#   - eth0 10.10.10.100/24, gateway 10.10.10.1, DNS 10.10.10.10, hostname VM-APP-01
#   - Hyper-V guest tools: hv_kvp_daemon, hv_vss_daemon, hv_fcopy_daemon
#   - web server kecil (busybox httpd, port 80) yang menampilkan hostname + IP saat ini;
#     halaman inilah yang dipantau sepanjang uji chaos
#   - hv_set_ifconfig: menerapkan IP failover 10.20.20.100 di Site B (lihat file itu)
#
# Langkah kecil yang mudah terlewat: Hyper-V mengirim IP failover ke dalam VM lewat KVP, tetapi Alpine
# tidak punya penerimanya. hv_kvp_daemon memanggil skrip bernama hv_set_ifconfig dari folder yang
# ditanam saat build; skrip ini mencari folder itu di dalam binary dan memasang hv_set_ifconfig di sana.
# WAJIB diuji sebelum Uji 4: Test-Replica.ps1 (Test Failover) harus melaporkan IP 10.20.20.100.
#
# Cara kerja:
#   0. PEMERIKSAAN dulu: root, Alpine terinstal ke disk, eth0 ada, hv_set_ifconfig ada di folder yang
#      sama, dan alamat eth0 yang mungkin sudah diketik saat setup-alpine:
#        belum ada/DHCP -> ditulis; sesuai -> dipakai; beda -> berhenti dengan cara memperbaikinya.
#   1. Jaringan dan hostname (hanya yang belum sesuai).
#   2. Paket (hanya jika belum terpasang; butuh internet sementara lewat RTR-01).
#   3. hv_set_ifconfig, halaman web, layanan saat boot.
#   Aman dijalankan ulang: yang sudah sesuai dilewati. Tidak ada pertanyaan interaktif (skrip ini
#   dijalankan otomatis saat boot pertama oleh vm-app-01-install.sh).
#
# Jalankan di : VM-APP-01 sebagai root, setelah setup-alpine (disk sda mode sys) dan reboot
# Sebelumnya  : vm-app-01-install.sh
# Sesudahnya  : uji dari DC-01: http://10.10.10.100
# Pemulihan   : salinan lama ada di /etc/network/interfaces.sebelum-vm-app-01-setup (jika file ditulis ulang)
# ============================================================================================
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
IFACES="${IFACES:-/etc/network/interfaces}"
APP_IP=10.10.10.100; APP_GW=10.10.10.1; APP_DNS=10.10.10.10
PACKAGES="hvtools hvtools-openrc busybox-extras"

STEP=pemeriksaan
PROBLEMS=0
CHECK_STOP=0
on_exit() {
    rc=$?
    if [ "$rc" -ne 0 ] && [ "$CHECK_STOP" -eq 0 ]; then
        echo "[ERROR] Langkah \"$STEP\" gagal (kode $rc). Lihat pesan di atas." >&2
        echo "        Setelah penyebabnya diperbaiki, jalankan skrip ini lagi; yang sudah sesuai dilewati." >&2
    fi
}
trap on_exit EXIT
set -e

problem() {   # problem <apa> <ditemukan> <seharusnya> <perbaiki>
    PROBLEMS=$((PROBLEMS + 1))
    printf "[GAGAL] %s: ditemukan '%s', seharusnya '%s'.\n        Perbaiki: %s\n" "$1" "$2" "$3" "$4"
}
stop_if_problems() {
    if [ "$PROBLEMS" -gt 0 ]; then
        echo
        echo "$1 Perbaiki $PROBLEMS masalah di atas, lalu jalankan skrip ini lagi."
        CHECK_STOP=1
        exit 1
    fi
}
iface_field() {   # iface_field <nic> <address|mask|gateway|mode>
    [ -f "$IFACES" ] || return 0
    awk -v ifc="$1" -v want="$2" '
        $1 == "iface" { cur = $2; if (cur == ifc) mode = $4; next }
        cur == ifc && $1 == "address" { split($2, p, "/"); addr = p[1]; if (p[2] != "") mask = p[2] }
        cur == ifc && $1 == "netmask" { mask = $2 }
        cur == ifc && $1 == "gateway" { gw = $2 }
        END {
            if (want == "address") print addr
            else if (want == "mask") print mask
            else if (want == "gateway") print gw
            else if (want == "mode") print mode
        }' "$IFACES"
}

# ================================================================= 0. PEMERIKSAAN
echo "Pemeriksaan awal..."
if [ "$(id -u)" -ne 0 ]; then
    problem "Pengguna" "$(id -un)" "root" "login sebagai root, lalu jalankan skrip ini lagi"
fi
if [ ! -f /etc/alpine-release ]; then
    problem "Sistem operasi" "bukan Alpine" "Alpine Linux" "jalankan skrip ini di VM-APP-01"
fi
if [ "$(awk '$2 == "/" { print $3 }' /proc/mounts | tail -n 1)" = "tmpfs" ]; then
    problem "Alpine" "masih berjalan dari ISO (live)" "terinstal ke disk" \
        "jalankan setup-alpine, pilih disk sda mode sys, reboot, lalu jalankan skrip ini lagi"
fi
if [ ! -e /sys/class/net/eth0 ]; then
    problem "NIC eth0" "tidak ada" "ada (terhubung ke SET-vSwitch)" "di node cluster: Get-VMNetworkAdapter -VMName VM-APP-01 harus terhubung ke SET-vSwitch"
fi
if [ ! -f "$HERE/hv_set_ifconfig" ]; then
    problem "File hv_set_ifconfig" "tidak ada di $HERE" "di folder yang sama dengan skrip ini" \
        "salin juga hv_set_ifconfig dari folder scripts di repo ke $HERE"
fi

net_plan="write"
addr=$(iface_field eth0 address)
if [ -n "$addr" ]; then
    mask=$(iface_field eth0 mask); gw=$(iface_field eth0 gateway); mode=$(iface_field eth0 mode)
    fix="setup-interfaces, pilih eth0, ketik $APP_IP, netmask 255.255.255.0, gateway $APP_GW; lalu jalankan skrip ini lagi"
    if [ "$addr" = "10.20.20.100" ]; then
        problem "Alamat eth0" "$addr (IP failover Site B)" "$APP_IP" \
            "VM ini sedang berjalan sebagai replika di Site B; skrip ini untuk VM-APP-01 di Site A"
    elif [ "$addr" != "$APP_IP" ]; then
        problem "Alamat eth0" "$addr" "$APP_IP" "$fix"
    elif [ "$mode" != "static" ]; then
        problem "Mode eth0" "$mode" "static" "$fix"
    elif [ "$mask" != "24" ] && [ "$mask" != "255.255.255.0" ]; then
        problem "Netmask eth0" "${mask:-(tidak ada)}" "255.255.255.0 (/24)" "$fix"
    elif [ -n "$gw" ] && [ "$gw" != "$APP_GW" ]; then
        problem "Gateway eth0" "$gw" "$APP_GW" "$fix"
    elif [ -z "$gw" ]; then
        net_plan="write"
    else
        net_plan="keep"
    fi
fi
stop_if_problems "Tidak ada yang diubah."
echo "  Semua pemeriksaan lulus."

# ================================================================= 1. JARINGAN & HOSTNAME
STEP="jaringan"
echo
echo "[1/3] Jaringan dan hostname"
if [ "$net_plan" = keep ]; then
    echo "  > eth0 $APP_IP/24 gateway $APP_GW sudah ada dan sesuai."
else
    [ -f "$IFACES" ] && cp "$IFACES" "$IFACES.sebelum-vm-app-01-setup"
    cat > "$IFACES" <<EOF
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet static
    address $APP_IP
    netmask 255.255.255.0
    gateway $APP_GW
EOF
    rc-service networking restart
    echo "  > $IFACES ditulis (eth0 $APP_IP/24, gateway $APP_GW)."
fi
if [ "$(cat /etc/hostname 2>/dev/null)" = "VM-APP-01" ]; then
    echo "  > hostname sudah VM-APP-01."
else
    echo 'VM-APP-01' > /etc/hostname
    hostname VM-APP-01
    echo "  > hostname diubah ke VM-APP-01."
fi

# ================================================================= 2. PAKET
STEP="paket"
echo
echo "[2/3] Paket"
# shellcheck disable=SC2086  # daftar paket sengaja dipecah per kata
if apk info -e $PACKAGES >/dev/null 2>&1; then
    echo "  > $PACKAGES sudah terpasang."
else
    # Saat NAT sementara aktif, pakai DNS publik dulu; dikembalikan ke DC di akhir.
    echo 'nameserver 1.1.1.1' > /etc/resolv.conf
    if ! ping -c 1 -W 3 1.1.1.1 >/dev/null 2>&1; then
        echo "nameserver $APP_DNS" > /etc/resolv.conf
        problem "Internet sementara" "tidak ada (ping 1.1.1.1 gagal)" "aktif lewat RTR-01" \
            "internet lewat RTR-01 dan NAT laptop (Build-Lab.ps1 fase 2) harus jalan, lalu jalankan skrip ini lagi"
        stop_if_problems "Jaringan dan hostname sudah diatur; paket belum dipasang."
    fi
    # hvtools ada di repo main; init script-nya di hvtools-openrc. busybox-extras (httpd) di community.
    sed -i 's|^#\(.*/community\)$|\1|' /etc/apk/repositories
    apk update
    # shellcheck disable=SC2086
    apk add $PACKAGES
fi
for svc in hv_kvp_daemon hv_vss_daemon hv_fcopy_daemon; do
    if rc-update show default | grep -q "^ *$svc "; then :; else rc-update add "$svc" default; fi
done

# ================================================================= 3. KVP, HALAMAN WEB, BOOT
STEP="hv_set_ifconfig"
echo
echo "[3/3] hv_set_ifconfig, halaman web, layanan saat boot"
# hv_kvp_daemon memanggil hv_set_ifconfig dari folder yang ditanam saat build (KVP_SCRIPTS_PATH).
# Folder itu bisa tersimpan di binary sebagai path lengkap (".../hv_set_ifconfig") atau sebagai
# format string (mis. "/usr/libexec/hypervkvpd/%s %s"), jadi keduanya dicari.
# `strings` ada di binutils (tidak terpasang di Alpine dasar): dipasang sementara lalu dihapus.
# Override manual: KVP_DIR=/path/folder sh vm-app-01-setup.sh
if [ -z "${KVP_DIR:-}" ]; then
    if apk add --no-cache --virtual .kvp-detect binutils >/dev/null 2>&1; then
        BIN="$(command -v hv_kvp_daemon)"
        KVP_DIR="$(strings "$BIN" | grep -o '/[^ %"]*/hv_set_ifconfig' | head -n1 | xargs -r dirname || true)"
        if [ -z "$KVP_DIR" ]; then
            KVP_DIR="$(strings "$BIN" | grep -io '/[^ %"]*hyperv[^ %"]*/' | head -n1 | sed 's|/$||' || true)"
        fi
        apk del .kvp-detect >/dev/null || true
    fi
fi
if [ -z "${KVP_DIR:-}" ]; then
    KVP_DIR=/usr/libexec/hypervkvpd
    echo "  PERINGATAN: folder skrip KVP tidak terdeteksi (butuh internet untuk binutils), memakai default $KVP_DIR." >&2
    echo "  Pastikan lewat Test Failover: /var/log/hv_set_ifconfig.log harus terisi." >&2
fi
mkdir -p "$KVP_DIR"
if cmp -s "$HERE/hv_set_ifconfig" "$KVP_DIR/hv_set_ifconfig"; then
    echo "  > hv_set_ifconfig sudah terpasang di $KVP_DIR."
else
    install -m 0755 "$HERE/hv_set_ifconfig" "$KVP_DIR/hv_set_ifconfig"
    echo "  > hv_set_ifconfig dipasang di $KVP_DIR."
fi

STEP="halaman web"
mkdir -p /var/www/app
cat > /usr/local/bin/webapp-page <<'EOF'
#!/bin/sh
IP="$(ip -4 -o addr show eth0 | awk '{print $4}')"
cat > /var/www/app/index.html <<HTML
<!doctype html>
<html><head><meta charset="utf-8"><title>VM-APP-01</title></head>
<body style="font-family:sans-serif;text-align:center;margin-top:15%">
<h1>VM-APP-01 masih hidup</h1>
<p>Hostname: $(hostname)</p>
<p>IP: <b>$IP</b></p>
<p>Diperbarui: $(date '+%F %T')</p>
</body></html>
HTML
EOF
chmod +x /usr/local/bin/webapp-page

cat > /etc/local.d/webapp.start <<'EOF'
#!/bin/sh
/usr/local/bin/webapp-page
pgrep -f 'httpd -p 80' >/dev/null || busybox-extras httpd -p 80 -h /var/www/app
EOF
chmod +x /etc/local.d/webapp.start
if rc-update show default | grep -q '^ *local '; then :; else rc-update add local default; fi

STEP="selesai"
# DNS kembali ke DC Site A.
echo "nameserver $APP_DNS" > /etc/resolv.conf
rc-service hv_kvp_daemon start >/dev/null 2>&1 || true
/etc/local.d/webapp.start

echo
echo "VM-APP-01 siap. Buka http://$APP_IP dari VM lain di lab (mis. browser di DC-01)."
'@

$AppIfconfig = @'
#!/bin/sh
# hv_set_ifconfig untuk Alpine (VM-APP-01).
#
# Dipanggil oleh hv_kvp_daemon saat Hyper-V mengirim pengaturan IP (mis. IP failover
# 10.20.20.100 saat Unplanned Failover di HV-DRC-01). Argumen pertama: path file ifcfg
# yang ditulis daemon (berisi DEVICE=, IPADDR=, NETMASK= atau PREFIX=, GATEWAY=, DNS1=).
# Alpine tidak punya skrip bawaan untuk ini, jadi kita menulis /etc/network/interfaces sendiri.
#
# Pasang dengan vm-app-01-setup.sh. WAJIB diuji sebelum Uji 4: Test-Replica.ps1
# (Test Failover di HV-DRC-01) harus melaporkan IP 10.20.20.100. Jika gagal, lihat /var/log/hv_set_ifconfig.log.

LOG=/var/log/hv_set_ifconfig.log
CFG="${1:-}"

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

if [ -z "$CFG" ] || [ ! -f "$CFG" ]; then
    log "file konfigurasi tidak ada: '$CFG'"
    exit 1
fi
log "dipanggil dengan $CFG"
cat "$CFG" >> "$LOG"

get() { sed -n "s/^$1=\"\{0,1\}\([^\"]*\)\"\{0,1\}$/\1/p" "$CFG" | head -n 1; }

DEV="$(get DEVICE)";   DEV="${DEV:-eth0}"
IP="$(get IPADDR)";    [ -n "$IP" ] || IP="$(get IPADDR0)"
MASK="$(get NETMASK)"; [ -n "$MASK" ] || MASK="$(get NETMASK0)"
PREFIX="$(get PREFIX)"; [ -n "$PREFIX" ] || PREFIX="$(get PREFIX0)"
GW="$(get GATEWAY)";   [ -n "$GW" ] || GW="$(get GATEWAY0)"
DNS="$(get DNS1)"
BOOTPROTO="$(get BOOTPROTO)"

# PREFIX -> NETMASK jika hanya PREFIX yang diberikan
if [ -z "$MASK" ] && [ -n "$PREFIX" ]; then
    bits="$PREFIX"; MASK=""
    for _ in 1 2 3 4; do
        if [ "$bits" -ge 8 ]; then oct=255; bits=$((bits - 8))
        else oct=$((256 - (1 << (8 - bits)))); [ "$bits" -eq 0 ] && oct=0; bits=0; fi
        MASK="${MASK:+$MASK.}$oct"
    done
fi

if [ "$BOOTPROTO" = "dhcp" ] || [ -z "$IP" ]; then
    log "BOOTPROTO=$BOOTPROTO / IP kosong -> pakai DHCP di $DEV"
    IFACE_BLOCK="auto $DEV
iface $DEV inet dhcp"
else
    IFACE_BLOCK="auto $DEV
iface $DEV inet static
    address $IP
    netmask ${MASK:-255.255.255.0}${GW:+
    gateway $GW}"
fi

cat > /etc/network/interfaces <<EOF
auto lo
iface lo inet loopback

$IFACE_BLOCK
EOF

[ -n "$DNS" ] && echo "nameserver $DNS" > /etc/resolv.conf

rc-service networking restart >> "$LOG" 2>&1
log "selesai: $DEV $IP/$MASK gw $GW dns $DNS"

# Perbarui halaman web agar penonton melihat IP baru.
[ -x /usr/local/bin/webapp-page ] && /usr/local/bin/webapp-page
exit 0
'@

function Write-WebFile {
    New-Item $WebDir -ItemType Directory -Force | Out-Null
    $files = @{ 'rtr-01-install.sh' = $RtrInstall; 'vm-app-01-install.sh' = $AppInstall; 'vm-app-01-setup.sh' = $AppSetup; 'hv_set_ifconfig' = $AppIfconfig; 'cek.txt' = 'ok' }
    foreach ($f in $files.Keys) { [IO.File]::WriteAllText((Join-Path $WebDir $f), ($files[$f] -replace "`r`n", "`n").TrimEnd("`n") + "`n") }
}

# ================================================================= -Remove: MENGHAPUS LAB
function Remove-Lab {
    $script:Step = 'menghapus lab'
    $LabPath = [IO.Path]::GetFullPath($LabPath).TrimEnd('\')
    if ($LabPath.Length -le 3 -or $LabPath -eq $env:SystemRoot -or $LabPath -eq $env:USERPROFILE) {
        throw "LabPath '$LabPath' terlalu berbahaya untuk dihapus. Beri folder lab yang sebenarnya."
    }

    $VmNames  = 'RTR-01', 'DC-01', 'HV-NODE-01', 'HV-NODE-02', 'DC-02', 'HV-DRC-01', 'SCVMM-01'
    $Switches = 'vSW-SiteA', 'vSW-SiteB'

    # Pengaman kedua: folder hanya dihapus jika memang berisi folder lab (Golden atau folder VM lab).
    if ((Test-Path $LabPath) -and -not (@('Golden') + $VmNames | Where-Object { Test-Path (Join-Path $LabPath $_) })) {
        throw "$LabPath tidak terlihat seperti folder lab (tidak ada Golden\ atau folder VM lab di dalamnya). Tidak ada yang dihapus."
    }

    function Test-UnderLab([string]$p) { $p -and ([IO.Path]::GetFullPath($p)).StartsWith("$LabPath\", [StringComparison]::OrdinalIgnoreCase) }

    # ---------------------------------------------------------------- daftar yang akan dihapus
    $vms = foreach ($n in $VmNames) {
        $vm = Get-VM -Name $n -ErrorAction SilentlyContinue
        if (-not $vm) { continue }
        $disks = @((Get-VMHardDiskDrive -VMName $n).Path)
        if ($disks.Count -and -not ($disks | Where-Object { -not (Test-UnderLab $_) })) { $vm }
        else { Write-Warning "$n dilewati: disknya tidak berada di dalam $LabPath ($($disks -join ', '))." }
    }
    $sws = foreach ($s in $Switches) { Get-VMSwitch -Name $s -ErrorAction SilentlyContinue }

    Write-Host "`nAkan DIHAPUS PERMANEN:" -ForegroundColor Red
    Write-Host "  VM      : $(if ($vms) { ($vms.Name) -join ', ' } else { '(tidak ada)' })"
    Write-Host "  Switch  : $(if ($sws) { ($sws.Name) -join ', ' } else { '(tidak ada)' })"
    Write-Host "  Folder  : $LabPath $(if (-not (Test-Path $LabPath)) { ' (tidak ada)' })"
    Write-Host "  Lainnya : NAT LabTempNat, firewall 'Lab temp HTTP 8080', IP laptop 10.10.10.254 (jika ada)"
    if ((Read-Host "`nKetik HAPUS untuk melanjutkan") -cne 'HAPUS') { Write-Host 'Dibatalkan. Tidak ada yang diubah.'; return }

    # ---------------------------------------------------------------- VM
    foreach ($vm in $vms) {
        if ($vm.State -ne 'Off') { Stop-VM -Name $vm.Name -TurnOff -Force }
        Remove-VM -Name $vm.Name -Force
        Write-Host "VM $($vm.Name) dihapus." -ForegroundColor Green
    }

    # ---------------------------------------------------------------- jaringan laptop
    Get-NetNat -Name 'LabTempNat' -ErrorAction SilentlyContinue | Remove-NetNat -Confirm:$false
    Get-NetFirewallRule -DisplayName 'Lab temp HTTP 8080' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    Get-NetIPAddress -IPAddress 10.10.10.254 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false
    foreach ($s in $sws) {
        Remove-VMSwitch -Name $s.Name -Force
        Write-Host "Switch $($s.Name) dihapus." -ForegroundColor Green
    }

    # ---------------------------------------------------------------- folder lab
    if (Test-Path $LabPath) {
        # Lepas VHD yang mungkin masih ter-mount dari folder lab.
        Get-ChildItem $LabPath -Recurse -Include *.vhdx -ErrorAction SilentlyContinue | ForEach-Object {
            $v = Get-VHD -Path $_.FullName -ErrorAction SilentlyContinue
            if ($v -and $v.Attached) { Dismount-VHD -Path $_.FullName }
        }
        Get-ChildItem $LabPath -Force | ForEach-Object {
            Get-ChildItem $_.FullName -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object { $_.IsReadOnly = $false }
            if (-not $_.PSIsContainer) { $_.IsReadOnly = $false }
            Remove-Item $_.FullName -Recurse -Force
        }
        Remove-Item $LabPath -Force -Recurse -ErrorAction SilentlyContinue
        Write-Host "Folder $LabPath dihapus." -ForegroundColor Green
    }

    # ---------------------------------------------------------------- cek akhir
    Write-Host "`nSisa yang masih ada (seharusnya kosong):" -ForegroundColor Cyan
    $left = @()
    $left += @($VmNames | ForEach-Object { Get-VM -Name $_ -ErrorAction SilentlyContinue } | ForEach-Object { "VM $($_.Name)" })
    $left += @($Switches | ForEach-Object { Get-VMSwitch -Name $_ -ErrorAction SilentlyContinue } | ForEach-Object { "Switch $($_.Name)" })
    if (Test-Path $LabPath) { $left += "Folder $LabPath" }
    if ($left) { $left | ForEach-Object { Write-Host "  $_" -ForegroundColor Yellow } } else { Write-Host '  (kosong) Lab sudah bersih.' -ForegroundColor Green }
}

# ================================================================= -Check: MEMERIKSA REPLIKA
function Add-CheckResult([string]$What, [string[]]$Bad, [string]$Good, [string]$Fix) {
    if ($Bad) {
        $script:Failed += $What
        Write-Host "  GAGAL: ${What}: $($Bad -join '; ')" -ForegroundColor Red
        Write-Host "         Perbaiki: $Fix" -ForegroundColor Yellow
    } else { Write-Host "  LULUS: $What -> $Good" -ForegroundColor Green }
}
function Test-LabReplica {
    $script:Step = 'memeriksa replika'; $script:Failed = @()
    $HvHosts = $Nodes + $Drc
    $FwName  = 'Hyper-V Replica HTTP Listener (TCP-In)'
    Write-Host 'Menghubungi server...' -ForegroundColor Cyan
    foreach ($n in @('RTR-01', 'DC-01', 'DC-02') + $HvHosts) {
        $vm = Get-VM -Name $n -ErrorAction SilentlyContinue
        if (-not $vm) { Add-Problem "VM $n" 'tidak ada' 'ada' 'pilih menu 1' }
        elseif ("$($vm.State)" -ne 'Running') { Add-Problem "VM $n" "$($vm.State)" 'Running' 'pilih menu 1: semua VM dinyalakan' }
    }
    Stop-IfProblems

    # --- semua server bisa dihubungi (yang masih boot dicoba lagi, total +-2 menit)
    Write-Step 'menghubungi ketiga host Hyper-V...'
    $left = $HvHosts
    for ($i = 0; $i -lt 8; $i++) {
        # Keanggotaan domain dibaca dari Windows: login VDC\Administrator bisa diterima server yang belum bergabung.
        $left = @($left | Where-Object {
            $n = $_
            try {
                $d = Invoke-Command -VMName $n -Credential $DomainCred -ErrorAction Stop -ScriptBlock { $cs = Get-CimInstance Win32_ComputerSystem; if ($cs.PartOfDomain) { [string]$cs.Domain } else { 'belum bergabung' } }
                if ($d -ne $Domain) { Add-Problem "Domain $n" $d $Domain 'jalankan Build-Lab.ps1 dengan -StartPhase 5' }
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

    # ================================================================= 1. PENERIMA
    Write-Host "`n[1/5] Penerima replika di kedua sisi" -ForegroundColor Cyan
    foreach ($n in $HvHosts) {
        $script:Step = "penerima $n"
        $store = if ($n -eq $Drc) { 'R:\Replica' } else { 'C:\ClusterStorage\Volume1\Replica' }
        $r = Invoke-VM $n $DomainCred {
            param($fw)
            $s = Get-VMReplicationServer
            [pscustomobject]@{
                Enabled = [bool]$s.ReplicationEnabled; Auth = "$($s.AllowedAuthenticationType)"; Port = [int]$s.KerberosAuthenticationPort
                Any = [bool]$s.ReplicationAllowedFromAnyServer; Store = "$($s.DefaultStorageLocation)".TrimEnd('\')
                Firewall = [bool](Get-NetFirewallRule -DisplayName $fw -ErrorAction SilentlyContinue | Where-Object { "$($_.Enabled)" -eq 'True' })
            }
        } -ArgumentList $FwName
        $bad = @()
        if (-not $r.Enabled) { $bad += 'belum aktif sebagai Replica server' }
        else {
            if ($r.Auth -notin 'Kerberos', 'CertificateAndKerberos') { $bad += "autentikasi $($r.Auth)" }
            if ($r.Port -ne 80) { $bad += "port $($r.Port)" }
            if (-not $r.Any)    { $bad += 'hanya server tertentu yang diizinkan' }
            if ($r.Store -ne $store) { $bad += "folder $($r.Store)" }
        }
        if ($bad) {
            $where = if ($n -eq $Drc) { "Hyper-V Manager di $n > Hyper-V Settings > Replication Configuration" } else { "Failover Cluster Manager > Roles > $Broker > Replication Settings" }
            Add-CheckResult "Penerima $n" $bad '' ("${where}: Enable this computer as a Replica server, Use Kerberos (HTTP) port 80, Allow replication from any authenticated server, $store" +
                $(if ($n -ne $Drc) { ". Sudah diisi di broker? Terapkan langsung di ${n}: Set-VMReplicationServer -ReplicationEnabled `$true -AllowedAuthenticationType Kerberos -KerberosAuthenticationPort 80 -ReplicationAllowedFromAnyServer `$true -DefaultStorageLocation $store" }))
        } else { Add-CheckResult "Penerima $n" @() "Kerberos port 80, $store" '' }
        Add-CheckResult "Firewall $n" $(if (-not $r.Firewall) { 'aturan masih mati' }) $FwName "di ${n}: Enable-NetFirewallRule -DisplayName '$FwName'"
    }

    # ================================================================= 2. BROKER
    Write-Host "`n[2/5] Broker" -ForegroundColor Cyan
    $script:Step = 'broker'
    $b = Invoke-VM 'HV-NODE-01' $DomainCred {
        param($name)
        $g = Get-ClusterGroup -Name $name -ErrorAction SilentlyContinue
        $res = @(if ($g) { Get-ClusterResource | Where-Object { "$($_.OwnerGroup)" -eq $name } })
        $ip  = @($res | Where-Object { "$($_.ResourceType)" -eq 'IP Address' })[0]
        $app = Get-ClusterGroup -Name 'VM-APP-01' -ErrorAction SilentlyContinue
        [pscustomobject]@{
            State = "$($g.State)"
            Role  = [bool]($res | Where-Object { "$($_.ResourceType)" -eq 'Virtual Machine Replication Broker' })
            IP    = $(if ($ip) { [string]($ip | Get-ClusterParameter -Name Address).Value } else { '' })
            Owner = [string]$app.OwnerNode.Name
        }
    } -ArgumentList $Broker
    $bad = @()
    if (-not $b.Role) { $bad += 'belum dibuat' }
    else {
        if ($b.State -ne 'Online') { $bad += "state $($b.State)" }
        if ($b.IP -ne $BrokerIp)   { $bad += "IP $($b.IP)" }
    }
    Add-CheckResult $Broker $bad "Online, $BrokerIp" "Failover Cluster Manager > Roles > Configure Role > Hyper-V Replica Broker: $Broker, $BrokerIp"

    # ================================================================= 3. KONEKSI DUA ARAH
    Write-Host "`n[3/5] Koneksi dua arah" -ForegroundColor Cyan
    foreach ($p in @(@{ From = 'HV-NODE-01'; To = "$Drc.$Domain"; Wait = 1 }, @{ From = $Drc; To = "$Broker.$Domain"; Wait = 10 })) {
        $script:Step = "koneksi $($p.From) ke $($p.To)"
        if ($p.Wait -gt 1) { Write-Step "menguji $($p.From) -> $($p.To) (bisa sampai $($p.Wait) menit jika broker baru dibuat)..." }
        $o = @(Invoke-VMAsDomainAdmin -VMName $p.From -TimeoutMin 15 -Body (@'
$deadline = (Get-Date).AddMinutes(__MIN__); $ok = $false; $last = ''
do {
    Clear-DnsClientCache
    try { Test-VMReplicationConnection -ReplicaServerName '__TO__' -ReplicaServerPort 80 -AuthenticationType Kerberos -ErrorAction Stop | Out-Null; $ok = $true }
    catch { $last = $_.Exception.Message; Start-Sleep -Seconds 20 }
} until ($ok -or (Get-Date) -gt $deadline)
if ($ok) { 'KONEKSI-OK' } else { $last }
'@).Replace('__MIN__', "$($p.Wait)").Replace('__TO__', $p.To)) -join ' '
        Add-CheckResult "$($p.From) -> $($p.To)" $(if ($o -notmatch 'KONEKSI-OK') { if ($o.Trim()) { $o.Trim() } else { 'tidak ada jawaban' } }) 'terhubung' 'selesaikan dulu baris GAGAL di atas; lalu cek ping antar-site dan nama itu dengan nslookup'
    }

    # ================================================================= 4. REPLIKASI
    Write-Host "`n[4/5] Replikasi $AppVM" -ForegroundColor Cyan
    $script:Step = 'replikasi'
    $bad = @(); $fix = "Failover Cluster Manager > Roles > $AppVM > Replication > Enable Replication: $Drc.$Domain, Kerberos port 80, 30 detik"
    if (-not $b.Owner) { $bad += "$AppVM bukan peran cluster"; $fix = 'jalankan Build-Lab.ps1 dengan -StartPhase 11' }
    else {
        $r = Invoke-VM $b.Owner $DomainCred {
            param($vm)
            $x = Get-VMReplication -VMName $vm -ErrorAction SilentlyContinue
            if ($x) { [pscustomobject]@{ State = "$($x.State)"; Health = "$($x.Health)"; Freq = [int]$x.FrequencySec; To = "$($x.ReplicaServer)" } }
        } -ArgumentList $AppVM
        if (-not $r) { $bad += 'belum diaktifkan' }
        else {
            if ($r.To -notlike "$Drc*") { $bad += "tujuan $($r.To)" }
            if ($r.Freq -ne 30) { $bad += "tiap $($r.Freq) detik"; $fix = "di $($b.Owner): Set-VMReplication -VMName $AppVM -ReplicationFrequencySec 30" }
            if ($r.State -ne 'Replicating' -or $r.Health -ne 'Normal') {
                $bad += "State $($r.State), Health $($r.Health)"
                $fix = $(if ($r.Freq -ne 30) { "$fix; lalu " }) + "salinan awal masih berjalan? Tunggu sampai Replicating. Jika Error atau Suspended, di $($b.Owner): Resume-VMReplication -VMName $AppVM (tambahkan -Resynchronize jika WaitingForStartResynchronize)"
            }
        }
    }
    Add-CheckResult "$AppVM ke $Drc" $bad 'Replicating, Normal, tiap 30 detik' $fix
    $replOk = -not $bad

    $n = Invoke-VM $Drc $DomainCred {
        param($vm)
        if (-not (Get-VM -Name $vm -ErrorAction SilentlyContinue)) { return }
        $f = @(Get-VMNetworkAdapterFailoverConfiguration -VMName $vm)[0]
        [pscustomobject]@{ Switch = [string]@(Get-VMNetworkAdapter -VMName $vm)[0].SwitchName; IP = "$($f.IPv4Address)"; Mask = "$($f.IPv4SubnetMask)"; GW = "$($f.IPv4DefaultGateway)"; DNS = "$($f.IPv4PreferredDNSServer)" }
    } -ArgumentList $AppVM
    $bad = @()
    if (-not $n) { $bad += 'replika belum ada' }
    else {
        if ($n.Switch -ne 'SET-vSwitch')  { $bad += "Virtual switch '$($n.Switch)'" }
        if ($n.IP   -ne '10.20.20.100')   { $bad += "IP '$($n.IP)'" }
        if ($n.Mask -ne '255.255.255.0')  { $bad += "mask '$($n.Mask)'" }
        if ($n.GW   -ne '10.20.20.1')     { $bad += "gateway '$($n.GW)'" }
        if ($n.DNS  -ne '10.20.20.10')    { $bad += "DNS '$($n.DNS)'" }
    }
    Add-CheckResult 'IP failover di replika' $bad '10.20.20.100, SET-vSwitch' `
        "Hyper-V Manager di $Drc > $AppVM > Settings > Network Adapter: SET-vSwitch; lalu Failover TCP/IP: 10.20.20.100, 255.255.255.0, gateway 10.20.20.1, DNS 10.20.20.10"
    $replOk = $replOk -and -not $bad

    # ================================================================= 5. TEST FAILOVER
    Write-Host "`n[5/5] Test Failover" -ForegroundColor Cyan
    if (-not $replOk) { Write-Step 'dilewati: perbaiki dulu langkah 4.' }
    else {
        $script:Step = 'Test Failover'
        Write-Step 'menyalakan salinan uji dan menunggu IP-nya (maks. 5 menit)...'
        $t = Invoke-VM $Drc $DomainCred {
            param($vm)
            $ErrorActionPreference = 'Stop'
            Get-VMNetworkAdapter -VMName $vm | Set-VMNetworkAdapter -TestReplicaSwitchName 'SET-vSwitch'
            $before = @((Get-VM).Name)
            Start-VMFailover -VMName $vm -AsTest -Confirm:$false | Out-Null
            $test = @(Get-VM | Where-Object { $_.Name -notin $before })[0]
            if (-not $test) { throw 'salinan uji tidak ditemukan setelah Start-VMFailover -AsTest.' }
            Get-VMNetworkAdapter -VMName $test.Name | Where-Object { -not $_.SwitchName } | Connect-VMNetworkAdapter -SwitchName 'SET-vSwitch'
            Start-VM -Name $test.Name
            $deadline = (Get-Date).AddMinutes(5); $ips = @()
            while ((Get-Date) -lt $deadline) {
                $ips = @((Get-VMNetworkAdapter -VMName $test.Name).IPAddresses | Where-Object { $_ -match '^\d+(\.\d+){3}$' })
                if ($ips -contains '10.20.20.100') { break }
                Start-Sleep 10
            }
            $ok = $ips -contains '10.20.20.100'
            if ($ok) { Stop-VMFailover -VMName $vm -Confirm:$false | Out-Null }
            [pscustomobject]@{ Ok = $ok; Name = [string]$test.Name; IPs = ($ips -join ', ') }
        } -ArgumentList $AppVM
        Add-CheckResult 'Test Failover' $(if (-not $t.Ok) { "IP yang dilaporkan: $(if ($t.IPs) { $t.IPs } else { 'belum ada' })" }) '10.20.20.100 diterapkan di dalam Alpine; salinan uji dihapus' `
            "buka konsol '$($t.Name)' di $Drc, login root: cat /var/log/hv_set_ifconfig.log. Setelah itu: Stop-VMFailover -VMName $AppVM"
    }

    if ($script:Failed) {
        Write-Host "`n$($script:Failed.Count) pemeriksaan GAGAL: $($script:Failed -join ', '). Perbaiki, lalu ulangi dari menu." -ForegroundColor Red
        exit 1
    }
    Write-Host "`nReplika siap: Site A -> Site B berjalan, dan arah baliknya terhubung." -ForegroundColor Green
}

# ================================================================= LAB SUDAH JADI: MENYALAKAN DAN MEMULIHKAN
function Wait-VMTest([string]$VMName, [scriptblock]$Test = { $true }, [int]$Minutes = 25) {
    $deadline = (Get-Date).AddMinutes($Minutes); $said = $false; $last = ''
    while ($true) {
        try { if (Invoke-Command -VMName $VMName -Credential $DomainCred -ErrorAction Stop -ScriptBlock $Test) { return }; $last = 'layanannya belum siap' } catch { $last = $_.Exception.Message }
        if ((Get-Date) -gt $deadline) { throw "$VMName belum siap setelah $Minutes menit: $last" }
        if (-not $said) { Write-Step "menunggu $VMName siap..."; $said = $true }
        Start-Sleep 10
    }
}
function Repair-Lab {
    $script:Step = 'menyalakan VM lab'; $TimeoutMin = 25
    $SwitchA = 'vSW-SiteA'
    foreach ($n in @('RTR-01') + $WindowsVMs) {
        if (-not (Get-VM -Name $n -ErrorAction SilentlyContinue)) { Add-Problem "VM $n" 'tidak ada' 'ada' 'lab tidak lengkap: hapus lewat menu 5, lalu bangun lagi' }
    }
    Stop-IfProblems
    # Site A dinyalakan belakangan: failover yang belum dikunci harus dibatalkan dulu, supaya tidak ada dua VM-APP-01.
    foreach ($n in 'RTR-01', 'DC-02', $Drc, $VmmVM) {
        if ("$((Get-VM -Name $n).State)" -ne 'Running') { Start-VM -Name $n; Write-Host "  $n dinyalakan." -ForegroundColor Green }
    }
    try { Wait-VMTest $Drc -Minutes 15 }
    catch {
        Add-Problem $Drc 'tidak bisa login lewat PowerShell Direct' "$NetBios\Administrator dengan password lab" `
            'tunggu sampai VM selesai boot, lalu ulangi dari menu'
    }
    Stop-IfProblems

    # ================================================================= 1. VM-APP-01 DI SITE B
    Write-Host "`n[1/4] $AppVM di $Drc" -ForegroundColor Cyan
    $script:Step = "status $AppVM di $Drc"
    $d = Invoke-VM $Drc $DomainCred {
        param($vm)
        $v = Get-VM -Name $vm -ErrorAction SilentlyContinue
        $r = Get-VMReplication -VMName $vm -ErrorAction SilentlyContinue
        if ($v -and $r) { [pscustomobject]@{ Vm = "$($v.State)"; State = "$($r.State)"; Mode = "$($r.Mode)" } }
    } -ArgumentList $AppVM
    if (-not $d) {
        Add-Problem "Replika $AppVM di $Drc" 'tidak ada' 'ada' "aktifkan replikasi $AppVM lagi (Failover Cluster Manager > Roles > $AppVM > Replication > Enable Replication)"
        Stop-IfProblems
    }
    if ($d.State -match '^Fail(ed)?OverWaitingCompletion$') {
        $script:Step = 'membatalkan failover'
        Invoke-VM $Drc $DomainCred {
            param($vm)
            $ErrorActionPreference = 'Stop'
            if ("$((Get-VM -Name $vm).State)" -ne 'Off') { Stop-VM -Name $vm -TurnOff -Force }
            Stop-VMFailover -VMName $vm -Confirm:$false
        } -ArgumentList $AppVM
        Write-Host '  Failover yang belum dikunci dibatalkan; replika kembali menunggu.' -ForegroundColor Green
    } elseif ($d.State -eq 'FailedOver' -or $d.Mode -eq 'Primary' -or $d.Vm -eq 'Running') {
        Add-Problem "$AppVM di $Drc" "failover sudah dikunci (VM $($d.Vm), replikasi $($d.State))" 'replika yang menunggu' `
            "tidak bisa dibatalkan: $AppVM sekarang tinggal di Site B. Langkah kembali ke Site A: Get-Help Build-Lab.ps1 -Full"
        Stop-IfProblems
    } else { Write-Step 'tidak ada failover yang berjalan.' }

    # ================================================================= 2. SITE A
    Write-Host "`n[2/4] Site A" -ForegroundColor Cyan
    $script:Step = 'menyambung kabel virtual'
    foreach ($c in @(, @('RTR-01', 'SiteA')) + @(foreach ($n in $Nodes) { , @($n, 'Uplink-1'); , @($n, 'Uplink-2') })) {
        if ((Get-VMNetworkAdapter -VMName $c[0] -Name $c[1]).SwitchName -ne $SwitchA) {
            Connect-VMNetworkAdapter -VMName $c[0] -Name $c[1] -SwitchName $SwitchA
            Write-Host "  $($c[0]): $($c[1]) disambung ke $SwitchA." -ForegroundColor Green
        }
    }
    foreach ($n in @('DC-01') + $Nodes) {
        $script:Step = "menyalakan $n"
        if ("$((Get-VM -Name $n).State)" -ne 'Running') { Start-VM -Name $n; Write-Host "  $n dinyalakan." -ForegroundColor Green }
        # Kedua node membutuhkan disk dari DC-01, jadi iSCSI Target ditunggu sebelum node dinyalakan.
        if ($n -eq 'DC-01') { Wait-VMTest $n { "$((Get-Service WinTarget).Status)" -eq 'Running' } }
    }
    foreach ($n in $Nodes) { $script:Step = "menunggu $n"; Wait-VMTest $n }
    Write-Step 'DC-01 dan kedua node siap.'

    # ================================================================= 3. CLUSTER
    Write-Host "`n[3/4] Cluster" -ForegroundColor Cyan
    $script:Step = 'cluster'
    $body = @'
foreach ($n in Get-ClusterNode) {
    if ("$($n.State)" -ne 'Up' -and "$($n.State) $($n.StatusInformation)" -match 'Quarantine') {
        Start-ClusterNode -Name $n.Name -ClearQuarantine | Out-Null
        "KARANTINA=$($n.Name)"
    }
}
$up = @(Get-ClusterNode | Where-Object { "$($_.State)" -eq 'Up' }).Count
$g  = Get-ClusterGroup -Name 'VM-APP-01'
if ($up -eq 2 -and "$($g.State)" -in 'Offline', 'Failed', 'PartialOnline') {
    try { Start-ClusterGroup -Name 'VM-APP-01' | Out-Null } catch { "MULAI=$($_.Exception.Message)" }
    $g = Get-ClusterGroup -Name 'VM-APP-01'
}
"UP=$up APP=$($g.State) OWNER=$($g.OwnerNode.Name)"
'@
    $deadline = (Get-Date).AddMinutes($TimeoutMin); $owner = $null; $last = ''
    while (-not $owner) {
        $now = 'layanan cluster belum menjawab'
        foreach ($via in $Nodes) {   # node yang masih terpisah tidak bisa menjawab; coba node satunya
            try { $o = @(Invoke-VMAsDomainAdmin -VMName $via -Body $body -TimeoutMin 5) -join "`n" } catch { continue }
            foreach ($m in [regex]::Matches($o, 'KARANTINA=(\S+)')) { Write-Host "  Karantina $($m.Groups[1].Value) dihapus." -ForegroundColor Green }
            if ($o -match 'UP=(\d) APP=(\S*) OWNER=(\S*)') {
                $now = "$($Matches[1]) dari 2 node Up, $AppVM $($Matches[2])"
                if ($Matches[1] -eq '2' -and $Matches[2] -eq 'Online') { $owner = $Matches[3] }
                if ($o -match 'MULAI=(.+)') { $now += " ($($Matches[1].Trim()))" }
                break
            }
        }
        if ($owner) { break }
        if ($now -ne $last) { Write-Step "$now..."; $last = $now }
        if ((Get-Date) -gt $deadline) { throw "cluster belum pulih setelah $TimeoutMin menit: $now. Buka Failover Cluster Manager di HV-NODE-01: Nodes, Storage > Disks, Roles." }
        Start-Sleep 15
    }
    Write-Step "kedua node Up, $AppVM Online di $owner."

    # ================================================================= 4. REPLIKASI
    Write-Host "`n[4/4] Replikasi" -ForegroundColor Cyan
    $script:Step = 'replikasi'
    $deadline = (Get-Date).AddMinutes($TimeoutMin); $last = ''; $sick = 0
    while ($true) {
        $r = Invoke-VM $owner $DomainCred {
            param($vm)
            $x = Get-VMReplication -VMName $vm -ErrorAction SilentlyContinue
            if ($x) { [pscustomobject]@{ State = "$($x.State)"; Health = "$($x.Health)" } }
        } -ArgumentList $AppVM
        if (-not $r) { throw "$AppVM di $owner tidak direplikasi. Aktifkan lagi di Failover Cluster Manager (Enable Replication ke $Drc.vdc.lab)." }
        $now = "$($r.State), $($r.Health)"
        if ($now -ne $last) { Write-Step $now; $last = $now }
        if ($r.State -eq 'Replicating' -and $r.Health -eq 'Normal') { break }

        $do = ''
        switch ($r.State) {
            'WaitingForStartResynchronize' { $do = 'resync' }
            { $_ -in 'Error', 'Suspended', 'ResynchronizeSuspended' } { $do = 'resume' }
            # Sudah berjalan lagi, tetapi statistiknya masih menghitung siklus yang gagal selama Site A padam.
            'Replicating' { $sick++; if ($sick % 4 -eq 0) { $do = 'reset' } }
        }
        if ($do) {
            $err = Invoke-VM $owner $DomainCred {
                param($vm, $do)
                $ErrorActionPreference = 'Stop'
                try {
                    switch ($do) {
                        'resync' { Resume-VMReplication -VMName $vm -Resynchronize }
                        'resume' { Resume-VMReplication -VMName $vm }
                        'reset'  { Reset-VMReplicationStatistics -VMName $vm }
                    }
                } catch { $_.Exception.Message }
            } -ArgumentList $AppVM, $do
            if ($err) { Write-Step "belum berhasil, dicoba lagi: $err" }
            else {
                $text = @{ resync = 'sinkronisasi ulang dimulai'; resume = 'replikasi dilanjutkan'; reset = 'replikasi berjalan; statistik lama direset' }[$do]
                Write-Host "  $text." -ForegroundColor Green
            }
        }
        if ((Get-Date) -gt $deadline) {
            throw "belum Normal setelah $TimeoutMin menit ($now). Lihat Failover Cluster Manager > Roles > $AppVM > Replication > View Replication Health."
        }
        Start-Sleep 15
    }

    $script:Step = 'halaman web'
    Wait-VMTest 'DC-01' {
        try { (Invoke-WebRequest 'http://10.10.10.100' -UseBasicParsing -TimeoutSec 5).Content -match 'masih hidup' } catch { $false }
    } -Minutes 5
    Write-Host "`nLab siap: $AppVM berjalan di $owner, $AppUrl menjawab, replikasi Normal." -ForegroundColor Green
}

# ================================================================= -Test: EMPAT UJI
function Write-Title($t) { Write-Host "`n=== $t ===" -ForegroundColor Cyan }
function Add-TestResult($test, [bool]$pass, $detail) {
    $script:Results.Add([pscustomobject]@{ Uji = $test; Hasil = $(if ($pass) { 'LULUS' } else { 'GAGAL' }); Rincian = $detail })
    Write-Host "  $(if ($pass) { 'LULUS' } else { 'GAGAL' }): $detail" -ForegroundColor $(if ($pass) { 'Green' } else { 'Red' })
}
function Invoke-Cluster([string]$Node, [string]$Body) { @(Invoke-VMAsDomainAdmin -VMName $Node -Body $Body -TimeoutMin 20) -join "`n" }
function Get-RunningNode { $Nodes | Where-Object { (Get-VM -Name $_).State -eq 'Running' } | Select-Object -First 1 }
function Get-AppOwner([string]$ViaNode) {
    $out = Invoke-Cluster $ViaNode "'OWNER=' + (Get-ClusterGroup -Name 'VM-APP-01').OwnerNode.Name; 'STATE=' + (Get-ClusterGroup -Name 'VM-APP-01').State"
    [pscustomobject]@{
        Owner = ([regex]::Match($out, 'OWNER=(\S+)')).Groups[1].Value
        State = ([regex]::Match($out, 'STATE=(\S+)')).Groups[1].Value
    }
}

# Ping dari laptop di latar belakang: satu ping per detik, timeout 1 dtk.
function Start-Pinger([string]$Ip, [int]$Seconds) {
    Start-Job -ArgumentList $Ip, $Seconds -ScriptBlock {
        param($ip, $seconds)
        $p = [System.Net.NetworkInformation.Ping]::new()
        for ($i = 0; $i -lt $seconds; $i++) {
            $t = Get-Date
            $ok = try { $p.Send($ip, 1000).Status -eq 'Success' } catch { $false }
            [pscustomobject]@{ T = $t; Ok = $ok }
            $rest = 1000 - ((Get-Date) - $t).TotalMilliseconds
            if ($rest -gt 0) { Start-Sleep -Milliseconds $rest }
        }
    }
}

function Receive-Pinger($job) {
    $r = @(Receive-Job $job -Wait -AutoRemoveJob)
    [pscustomobject]@{ Sent = $r.Count; Lost = @($r | Where-Object { -not $_.Ok }).Count; LastOk = [bool]($r | Select-Object -Last 3 | Where-Object Ok) ; Samples = $r }
}

function Test-Web([string]$Url, [string]$Expect = 'masih hidup') {
    try { (Invoke-WebRequest $Url -UseBasicParsing -TimeoutSec 5).Content -match [regex]::Escape($Expect) } catch { $false }
}

function Start-LabTest([string]$List) {
    $Tests = @($List -split '[^0-9]+' | Where-Object { $_ } | ForEach-Object { [int]$_ })
    if (-not $Tests -or @($Tests | Where-Object { $_ -notin 1..4 })) { throw "-Test '$List' tidak dikenal. Contoh: -Test 1,2,3,4" }
    $script:Step = "uji $($Tests -join ', ')"
    $script:Results = [System.Collections.Generic.List[object]]::new()
    # ---------------------------------------------------------------- persiapan
    Write-Title 'Persiapan'
    $ifA = 'vEthernet (vSW-SiteA)'
    if (-not (Get-NetIPAddress -InterfaceAlias $ifA -IPAddress 10.10.10.254 -ErrorAction SilentlyContinue)) {
        New-NetIPAddress -InterfaceAlias $ifA -IPAddress 10.10.10.254 -PrefixLength 24 | Out-Null
        Write-Step 'IP laptop 10.10.10.254 ditambahkan (pengamat Uji 1-3).'
    }
    foreach ($v in 'RTR-01', 'DC-01', 'DC-02', 'SCVMM-01', 'HV-DRC-01' + $Nodes) {
        if ((Get-VM -Name $v).State -ne 'Running') { throw "$v mati. Pilih menu 1 dulu: semua VM dinyalakan." }
    }
    # Sisa Test Failover dari -Check (VM 'VM-APP-01 - Test') di HV-DRC-01: hentikan dulu.
    $leftover = Invoke-VM 'HV-DRC-01' $DomainCred { @(Get-VM | Where-Object Name -like 'VM-APP-01*Test*').Name }
    if ($leftover) {
        Write-Step "menghentikan Test Failover yang tersisa: $($leftover -join ', ')"
        Invoke-VM 'HV-DRC-01' $DomainCred { Stop-VMFailover -VMName 'VM-APP-01' }
    }
    if (-not (Test-Web 'http://10.10.10.100')) { throw 'Halaman http://10.10.10.100 tidak menjawab dari laptop. Lab belum sehat.' }
    $st = Get-AppOwner $Nodes[0]
    Write-Step "VM-APP-01: pemilik $($st.Owner), status $($st.State). Web menjawab."

    # ---------------------------------------------------------------- Uji 1
    if (1 -in $Tests) {
        Write-Title 'Uji 1 - SET Teaming HA'
        $job = Start-Pinger '10.10.10.21' 50
        Start-Sleep 8
        Write-Step 'putus Uplink-1 HV-NODE-01 (20 detik)...'
        Disconnect-VMNetworkAdapter -VMName 'HV-NODE-01' -Name 'Uplink-1'
        Start-Sleep 20
        Connect-VMNetworkAdapter -VMName 'HV-NODE-01' -Name 'Uplink-1' -SwitchName 'vSW-SiteA'
        Write-Step 'Uplink-1 disambung lagi.'
        $r = Receive-Pinger $job
        Add-TestResult 'Uji 1 SET' ($r.Lost -le 3 -and $r.LastOk) "ping 10.10.10.21: $($r.Lost) hilang dari $($r.Sent)"
    }

    # ---------------------------------------------------------------- Uji 2
    if (2 -in $Tests) {
        Write-Title 'Uji 2 - Live Migration'
        $before = (Get-AppOwner $Nodes[0]).Owner
        $target = $Nodes | Where-Object { $_ -ne $before } | Select-Object -First 1
        $job = Start-Pinger '10.10.10.100' 90
        Start-Sleep 5
        Write-Step "Live Migration VM-APP-01: $before -> $target"
        $t0 = Get-Date
        Invoke-Cluster $before "Move-ClusterVirtualMachineRole -Name 'VM-APP-01' -Node '$target' -MigrationType Live | Out-Null" | Out-Null
        $dur = [int]((Get-Date) - $t0).TotalSeconds
        $web = Test-Web 'http://10.10.10.100'
        $r = Receive-Pinger $job
        $after = (Get-AppOwner $target).Owner
        Add-TestResult 'Uji 2 Live Migration' ($after -eq $target -and $r.Lost -le 2 -and $web) "pemilik $before -> $after dalam $dur dtk; ping hilang $($r.Lost) dari $($r.Sent); web: $web"
    }

    # ---------------------------------------------------------------- Uji 3
    if (3 -in $Tests) {
        Write-Title 'Uji 3 - Node Hard Crash'
        $owner = (Get-AppOwner (Get-RunningNode)).Owner
        $survivor = $Nodes | Where-Object { $_ -ne $owner } | Select-Object -First 1
        Write-Step "Turn Off $owner (pemilik VM-APP-01)..."
        $t0 = Get-Date
        Stop-VM -Name $owner -TurnOff -Force
        $back = $false
        while (-not $back -and ((Get-Date) - $t0).TotalMinutes -lt 10) { Start-Sleep 5; $back = Test-Web 'http://10.10.10.100' }
        $down = [int]((Get-Date) - $t0).TotalSeconds
        $now = if ($back) { (Get-AppOwner $survivor).Owner } else { '?' }
        Add-TestResult 'Uji 3 Hard Crash' ($back -and $now -eq $survivor) "VM-APP-01 kembali di $now setelah $down dtk (web: $back)"

        Repair-Lab
    }

    # ---------------------------------------------------------------- Uji 4
    if (4 -in $Tests) {
        if (3 -notin $Tests) { Repair-Lab }   # replikasi harus Normal sebelum Site A dipadamkan
        Start-Sleep 45   # beri waktu satu siklus replikasi (30 detik)

        Write-Title 'Uji 4 - Site A padam (dibatalkan dan dipulihkan sesudahnya)'
        Write-Step 'putus NIC SiteA RTR-01; Turn Off DC-01, HV-NODE-01, HV-NODE-02...'
        Disconnect-VMNetworkAdapter -VMName 'RTR-01' -Name 'SiteA'
        foreach ($v in 'HV-NODE-01', 'HV-NODE-02', 'DC-01') { if ((Get-VM -Name $v).State -ne 'Off') { Stop-VM -Name $v -TurnOff -Force } }

        Write-Step 'Unplanned Failover di HV-DRC-01...'
        Invoke-VM 'HV-DRC-01' $DomainCred { Start-VMFailover -VMName 'VM-APP-01' -Confirm:$false; Start-VM -Name 'VM-APP-01' }
        $t0 = Get-Date; $ping = $false; $page = $false; $dc2 = $false
        while (-not ($ping -and $page) -and ((Get-Date) - $t0).TotalMinutes -lt 6) {
            Start-Sleep 10
            $o = Invoke-VM 'SCVMM-01' $DomainCred {
                $p = Test-Connection 10.20.20.100 -Count 1 -Quiet
                $w = try { (Invoke-WebRequest 'http://10.20.20.100' -UseBasicParsing -TimeoutSec 5).Content -match '10\.20\.20\.100' } catch { $false }
                $d = (Test-NetConnection 10.20.20.10 -Port 389 -WarningAction SilentlyContinue).TcpTestSucceeded
                [pscustomobject]@{ Ping = $p; Page = $w; Dc2 = $d }
            }
            $ping = $o.Ping; $page = $o.Page; $dc2 = $o.Dc2
        }
        $secs = [int]((Get-Date) - $t0).TotalSeconds
        Add-TestResult 'Uji 4 Site A padam' ($ping -and $page -and $dc2) "dari SCVMM-01 setelah $secs dtk: ping 10.20.20.100=$ping, web menampilkan IP baru=$page, DC-02 hidup=$dc2"

        Write-Title 'Pemulihan setelah Uji 4'
        Repair-Lab
    }

    Write-Title 'Ringkasan'
    $script:Results | Format-Table -AutoSize -Wrap | Out-Host
    if (@($script:Results | Where-Object Hasil -eq 'GAGAL').Count) { Write-Host 'Ada uji yang GAGAL. Penyebabnya ada di kolom Rincian.' -ForegroundColor Red }
    else { Write-Host 'Semua uji LULUS.' -ForegroundColor Green }
}

function Show-Next {
    $me = "powershell -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    Write-Host "`n  Halaman VM-APP-01        : $AppUrl (buka di browser laptop)"
    Write-Host "  Login di VM Windows      : $NetBios\Administrator, password lab"
    Write-Host "  Membuka menu ini lagi    : $me"
}

# ================================================================= MATIKAN LAB
# Urutan: VM di dalam server Hyper-V, cluster, server Hyper-V + SCVMM, domain controller, router.
# DC-01 menyimpan disk cluster, jadi baru dimatikan setelah kedua node mati. Tidak ada VM yang dimatikan paksa.
function Get-StillOn([string[]]$Names) {
    @($Names | Where-Object { $v = Get-VM -Name $_ -ErrorAction SilentlyContinue; $v -and "$($v.State)" -notin 'Off', 'Saved' })
}
function Stop-LabVM([string[]]$Names, [int]$Minutes, [string]$Hint) {
    foreach ($n in Get-StillOn $Names) { Write-Step "$n dimatikan..."; Stop-VM -Name $n -Force -AsJob | Out-Null }
    $deadline = (Get-Date).AddMinutes($Minutes)
    while ((Get-StillOn $Names) -and (Get-Date) -lt $deadline) { Start-Sleep 5 }
    $left = Get-StillOn $Names
    if ($left) { throw "masih menyala setelah $Minutes menit: $($left -join ', '). $Hint" }
}
# Login domain; server yang belum masuk domain (lab belum selesai) memakai Administrator lokal.
function Get-GuestLogin([string]$VMName) {
    foreach ($c in $DomainCred, [pscredential]::new('.\Administrator', $DomainCred.Password)) {
        try { $null = Invoke-Command -VMName $VMName -Credential $c -ErrorAction Stop -ScriptBlock { $true }; return $c }
        catch { $last = $_.Exception.Message }
    }
    throw "tidak bisa login ke $VMName ($last). $again"
}
function Stop-Lab {
    $again = 'VM lainnya dibiarkan menyala. Tunggu beberapa menit, lalu pilih menu 6 lagi (bukan menu 1).'
    $hosts = @($Nodes) + $Drc

    Write-Host "`n[1/3] VM di dalam server Hyper-V" -ForegroundColor Cyan
    foreach ($n in Get-StillOn $hosts) {
        $script:Step = "mematikan VM di dalam $n"
        Invoke-Command -VMName $n -Credential (Get-GuestLogin $n) -ErrorAction Stop -ScriptBlock {
            if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) { return }
            foreach ($vm in @(Get-VM | Where-Object State -eq 'Running')) {
                try { Stop-VM -Name $vm.Name -Force -ErrorAction Stop; "$($vm.Name) mati." }
                catch { Save-VM -Name $vm.Name -ErrorAction Stop; "$($vm.Name) disimpan (Saved)." }
            }
        } | ForEach-Object { Write-Step "${n}: $_" }
    }

    Write-Host "`n[2/3] Cluster" -ForegroundColor Cyan
    foreach ($n in Get-StillOn $Nodes[1], $Nodes[0]) {
        $script:Step = "menghentikan cluster di $n"
        Invoke-Command -VMName $n -Credential (Get-GuestLogin $n) -ErrorAction Stop -ScriptBlock {
            $s = Get-Service -Name ClusSvc -ErrorAction SilentlyContinue
            if ($s -and "$($s.Status)" -ne 'Stopped') { Stop-Service -Name ClusSvc -Force -ErrorAction Stop; 'layanan cluster berhenti.' }
        } | ForEach-Object { Write-Step "${n}: $_" }
    }

    Write-Host "`n[3/3] VM lab" -ForegroundColor Cyan
    $script:Step = 'mematikan VM lab'
    Stop-LabVM ($hosts + $VmmVM) 15 $again
    Stop-LabVM ('DC-01', 'DC-02') 10 $again
    Stop-LabVM 'RTR-01' 3 'Buka konsolnya di Hyper-V Manager, login sebagai root, lalu ketik: poweroff'
    Write-Host "`nLab sudah mati. Laptop boleh dimatikan. Menyalakannya lagi: menu 1." -ForegroundColor Green
}

# ================================================================= MENU
# Folder lab dari VM yang sudah ada; kosong jika belum ada lab.
function Find-LabPath {
    $d = Get-VM -Name 'DC-01' -ErrorAction SilentlyContinue | Get-VMHardDiskDrive | Select-Object -First 1 -ExpandProperty Path
    if ($d) { Split-Path (Split-Path $d -Parent) -Parent }
}
function Test-HyperVReady {
    $svc = Get-Service -Name vmms -ErrorAction SilentlyContinue
    [bool]((Get-Module -ListAvailable -Name Hyper-V) -and $svc -and $svc.Status -eq 'Running')
}
# Enam unduhan. Di sini hanya dicek ada atau tidak; isi dan versinya diperiksa saat lab dibangun.
function Get-DownloadList {
    $adk = 'https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install'
    $iso = @(Get-ChildItem -Path $PSScriptRoot -Filter '*.iso' -File | Where-Object { $_.Name -notlike 'alpine*' -and $_.Name -notlike 'SQLServer*' })
    $has = { param($f) [bool]@(Get-ChildItem -Path $PSScriptRoot -Filter $f -File).Count }
    [pscustomobject]@{ Name = 'Windows Server 2025';       Take = 'ISO, English';                       Ok = [bool]$iso.Count;               Url = 'https://www.microsoft.com/en-us/evalcenter/download-windows-server-2025' }
    [pscustomobject]@{ Name = 'Alpine Linux Virtual';      Take = 'ISO, langsung terunduh';             Ok = [bool](Find-AlpineIso $PSScriptRoot); Url = 'https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-virt-3.23.4-x86_64.iso' }
    [pscustomobject]@{ Name = 'SQL Server 2022';           Take = 'installer > Download Media > ISO';   Ok = (& $has 'SQLServer2022*.iso');  Url = 'https://www.microsoft.com/en-us/evalcenter/download-sql-server-2022' }
    [pscustomobject]@{ Name = 'SCVMM 2025';                Take = '.zip, jangan diekstrak';             Ok = (& $has 'SCVMM*.zip');          Url = 'https://www.microsoft.com/en-us/evalcenter/download-system-center-2025' }
    [pscustomobject]@{ Name = 'Windows ADK 10.1.26100';    Take = 'adksetup.exe, bukan 10.1.28000';     Ok = (& $has 'adksetup.exe');        Url = $adk }
    [pscustomobject]@{ Name = 'WinPE add-on 10.1.26100';   Take = 'adkwinpesetup.exe, halaman sama';    Ok = (& $has 'adkwinpesetup.exe');   Url = $adk }
}
function Write-MenuItem($Key, $Text, $Note, [bool]$On = $true) {
    Write-Host "   [$Key]  " -NoNewline -ForegroundColor $(if ($On) { 'Cyan' } else { 'DarkGray' })
    Write-Host ('{0,-28}' -f $Text) -NoNewline -ForegroundColor $(if ($On) { 'White' } else { 'DarkGray' })
    Write-Host $Note -ForegroundColor DarkGray
}
# Setiap menu berjalan sebagai proses sendiri di jendela yang sama: kalau berhenti karena masalah, menu tetap ada.
function Start-MenuAction([string[]]$Options) {
    $exe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    & $exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @Options
    # Tombol yang tertekan selama proses berjalan dibuang, supaya tidak dianggap pilihan menu.
    try { $Host.UI.RawUI.FlushInputBuffer() } catch { Write-Verbose 'Jendela ini tidak punya antrean tombol.' }
    $null = Read-Host "`nTekan Enter untuk kembali ke menu"
}
function Show-Downloads {
    while ($true) {
        $list = @(Get-DownloadList)
        Write-Host "`n  UNDUHAN" -ForegroundColor Cyan
        Write-Host "  Simpan semuanya di $PSScriptRoot. Jangan ganti nama filenya.`n"
        for ($i = 0; $i -lt $list.Count; $i++) {
            $d = $list[$i]
            Write-Host "   [$($i + 1)]  " -NoNewline -ForegroundColor Cyan
            Write-Host $(if ($d.Ok) { 'ada    ' } else { 'belum  ' }) -NoNewline -ForegroundColor $(if ($d.Ok) { 'Green' } else { 'Yellow' })
            Write-Host ('{0,-26}' -f $d.Name) -NoNewline
            Write-Host $d.Take -ForegroundColor DarkGray
        }
        Write-Host "`n  Tanpa SCVMM, cukup nomor 1 dan 2."
        $c = "$(Read-Host '  Ketik nomor untuk membuka halamannya, atau Enter untuk kembali')".Trim()
        if (-not $c) { return }
        if ($c -match '^[1-6]$') {
            $url = $list[[int]$c - 1].Url
            Write-Host "  $url"
            try { Start-Process $url } catch { Write-Host '  Browser tidak terbuka: salin alamat di atas.' -ForegroundColor Yellow }
        } else { Write-Host '  Ketik angka 1 sampai 6.' -ForegroundColor Yellow }
    }
}
function Read-LabFolder([string]$Default) {
    Write-Host "`n  Folder untuk semua VM. Drive-nya harus punya 80 GB kosong."
    while ($true) {
        $p = "$(Read-Host "  Ketik folder lain, atau Enter untuk $Default")".Trim().Trim('"').TrimEnd('\')
        if (-not $p) { return $Default }
        if ($p -match '^[A-Za-z]:$') { $p = "$p\HyperV-Lab" }
        if ($p -match '^[A-Za-z]:\\[^<>:"|?*]+$') {
            if (Test-Path $p.Substring(0, 3)) { return $p }
            Write-Host "  Drive $($p.Substring(0, 2)) tidak ada di laptop ini." -ForegroundColor Yellow; continue
        }
        Write-Host '  Tulis lengkap dengan drive-nya, misalnya D:\HyperV-Lab' -ForegroundColor Yellow
    }
}
function Show-TestMenu {
    Write-Host "`n  UJI" -ForegroundColor Cyan
    Write-Host "  Uji dijalankan otomatis, lalu hasilnya LULUS atau GAGAL. Lab dipulihkan sesudahnya.`n"
    Write-MenuItem 1 'Kabel jaringan putus'   'SET: koneksi pindah ke kabel kedua'
    Write-MenuItem 2 'Live Migration'         'VM pindah server tanpa mati'
    Write-MenuItem 3 'Server mati mendadak'   'cluster menyalakan VM di server lain'
    Write-MenuItem 4 'Site A padam'           'salinan VM dinyalakan di Site B'
    Write-MenuItem 5 'Semuanya, berurutan'    ''
    while ($true) {
        $c = "$(Read-Host "`n  Pilih 1-5, atau Enter untuk kembali")".Trim()
        if (-not $c) { return }
        if ($c -match '^[1-4]$') { Start-MenuAction '-Test', $c; return }
        if ($c -eq '5') { Start-MenuAction '-Test', '1,2,3,4'; return }
        Write-Host '  Ketik angka 1 sampai 5.' -ForegroundColor Yellow
    }
}
function Show-Menu {
    $chosen = 'C:\HyperV-Lab'
    # Folder lab yang dipilih dicatat di samping script. Sebelum ada VM, hanya catatan ini yang tahu tempatnya.
    $note = Join-Path $PSScriptRoot 'lab-folder.txt'
    $last = if (Test-Path $note) { "$(Get-Content $note -TotalCount 1)".Trim() }
    if ($last -and (Test-Path "$last\lab-state.json")) { $chosen = $last }
    while ($true) {
        $ready = Test-HyperVReady
        $found = if ($ready) { Find-LabPath }
        $lab   = if ($found) { $found } else { $chosen }
        $StateFile = Join-Path $lab 'lab-state.json'
        $done  = if ($found) { [int](Read-State).Done } else { 0 }
        $built = $done -ge 13
        $on    = if ($found) { @(Get-StillOn (@('RTR-01') + $WindowsVMs)).Count } else { 0 }
        $begun = -not $found -and (Test-Path $StateFile)
        $files = @(Get-DownloadList); $n = @($files | Where-Object Ok).Count

        $line = '  ' + '=' * 66
        Write-Host "`n$line" -ForegroundColor Cyan
        Write-Host '   HANDS-ON HYPER-V   Satu laptop, dua site, tujuh VM' -ForegroundColor Cyan
        Write-Host $line -ForegroundColor Cyan
        if (-not $ready) {
            Write-Host '   Hyper-V  : belum aktif. Turn Windows features on or off > Hyper-V > restart' -ForegroundColor Yellow
        } elseif ($built) {
            Write-Host "   Lab      : sudah jadi, $on dari 7 VM menyala" -ForegroundColor $(if ($on -eq 7) { 'Green' } else { 'Yellow' })
        } elseif ($found) {
            Write-Host "   Lab      : belum selesai, $done dari 13 fase sudah jadi" -ForegroundColor Yellow
        } elseif ($begun) { Write-Host '   Lab      : belum selesai, berhenti sebelum VM dibuat' -ForegroundColor Yellow
        } else { Write-Host '   Lab      : belum dibangun' -ForegroundColor Yellow }
        if ($found -or $begun) { Write-Host "   Folder   : $lab" }
        if (-not $built) { Write-Host "   Unduhan  : $n dari 6 ada di $PSScriptRoot" -ForegroundColor $(if ($n -eq 6) { 'Green' } else { 'Yellow' }) }
        Write-Host ''
        if ($built)     { Write-MenuItem 1 'Nyalakan lab'          'juga memulihkan lab setelah uji' }
        elseif ($found) { Write-MenuItem 1 'Lanjutkan pembangunan' "mulai dari fase $($done + 1)" }
        elseif ($begun) { Write-MenuItem 1 'Lanjutkan pembangunan' 'mulai dari fase 1' }
        else            { Write-MenuItem 1 'Bangun lab'            'laptop dan unduhan diperiksa dulu' }
        $later = if ($built) { '' } else { ' (setelah lab jadi)' }
        Write-MenuItem 2 'Unduhan'             'daftar file dan halaman unduhannya'
        Write-MenuItem 3 'Uji ketahanan lab'   "kabel putus, server mati, Site A padam$later" $built
        Write-MenuItem 4 'Periksa replika'     "salinan VM di Site B$later" $built
        Write-MenuItem 5 'Hapus lab'           'tidak bisa dibatalkan'
        Write-MenuItem 6 'Matikan lab'         "sebelum mematikan laptop$(if (-not $on) { ' (tidak ada VM yang menyala)' })" ([bool]$on)
        Write-MenuItem 0 'Keluar'              ''

        while ($true) {
            $pick = "$(Read-Host "`n  Pilih nomor, lalu Enter")".Trim()
            if ($pick -notin '0', '1', '2', '3', '4', '5', '6') { Write-Host '  Ketik salah satu angka di atas.' -ForegroundColor Yellow }
            elseif ($pick -in '3', '4' -and -not $built) { Write-Host '  Lab belum jadi. Pilih 1 dulu.' -ForegroundColor Yellow }
            elseif ($pick -eq '6' -and -not $on) { Write-Host '  Tidak ada VM lab yang menyala.' -ForegroundColor Yellow }
            else { break }
        }
        switch ($pick) {
            '1' {
                if (-not $found) {
                    $chosen = Read-LabFolder $chosen
                    try { Set-Content $note $chosen -Encoding UTF8 } catch { Write-Warning "Folder lab tidak tercatat: $($_.Exception.Message)" }
                }
                Start-MenuAction $(if ($found) { , '-Build' } else { '-Build', '-LabPath', $chosen })
            }
            '2' { Show-Downloads }
            '3' { Show-TestMenu }
            '4' { Start-MenuAction '-Check' }
            '5' { Start-MenuAction '-Remove', '-LabPath', $lab }
            '6' { Start-MenuAction '-Stop' }
            '0' { return }
        }
    }
}

# ================================================================= MULAI
if (-not $PSBoundParameters.Count) { $script:Step = 'menu'; Show-Menu; exit 0 }
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
Enable-LongRun

# Hyper-V harus aktif sebelum pemeriksaan lain bisa berjalan.
$vmms = Get-Service -Name vmms -ErrorAction SilentlyContinue
if (-not (Get-Module -ListAvailable -Name Hyper-V) -or -not $vmms -or $vmms.Status -ne 'Running') {
    Add-Problem 'Hyper-V di laptop' 'tidak aktif' 'aktif (layanan vmms berjalan)' `
        ("Turn Windows features on or off > centang Hyper-V > restart, atau (PowerShell Admin): " +
         "Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All")
    Stop-IfProblems
}

# Folder lab: dari -LabPath, dari VM lab yang sudah ada, atau default.
$dcDisk = Get-VM -Name 'DC-01' -ErrorAction SilentlyContinue | Get-VMHardDiskDrive | Select-Object -First 1 -ExpandProperty Path
$HaveLab = [bool]$dcDisk
if (-not $LabPath) { $LabPath = if ($HaveLab) { Split-Path (Split-Path $dcDisk -Parent) -Parent } else { 'C:\HyperV-Lab' } }
$LabPath = $LabPath.TrimEnd('\')
$StateFile     = Join-Path $LabPath 'lab-state.json'
$WebDir        = Join-Path $LabPath 'web'
$GoldenVhdPath = Join-Path $LabPath 'Golden\WS2025-Golden.vhdx'
$MediaVhd      = Join-Path $LabPath "$VmmVM\$VmmVM-Media.vhdx"

if ($Remove) { Remove-Lab; exit 0 }

$script:State = Read-State
if (-not $HaveLab) { $script:State.Done = 0 }
if ($Stop) {
    $script:Step = 'mematikan lab'
    if (-not (Get-StillOn (@('RTR-01') + $WindowsVMs))) { Write-Host 'Tidak ada VM lab yang menyala.'; exit 0 }
    $DomainCred = [pscredential]::new("$NetBios\Administrator", (Get-LabPassword))
    Stop-Lab
    exit 0
}
if ($SkipSCVMM) { $script:State.SkipSCVMM = $true }

if ($Check -or $Test) {
    if ($script:State.Done -lt 13) { throw 'lab belum selesai dibangun. Pilih menu 1 dulu.' }
    $sec = Get-LabPassword
    $Pw  = [Net.NetworkCredential]::new('', $sec).Password
    $DomainCred = [pscredential]::new("$NetBios\Administrator", $sec)
    if ($Check) { Test-LabReplica } else { Start-LabTest $Test }
    exit 0
}

$Phase = if ($StartPhase) { $StartPhase } else { $script:State.Done + 1 }
if ($Phase -gt 13) {
    Write-Step 'lab sudah selesai dibangun: menyalakan dan memeriksa.'
    $sec = Get-LabPassword
    $Pw  = [Net.NetworkCredential]::new('', $sec).Password
    $DomainCred = [pscredential]::new("$NetBios\Administrator", $sec)
    Repair-Lab
    Show-Next
    exit 0
}
if ($Phase -gt 1) { Write-Step "melanjutkan dari fase $Phase." }

# --- unduhan
if (-not $MediaPath) { $MediaPath = $PSScriptRoot }
if (-not (Test-Path $MediaPath -PathType Container)) {
    Add-Problem 'Folder unduhan' $MediaPath 'folder yang ada' 'simpan Build-Lab.ps1 di folder yang sama dengan unduhan'
    Stop-IfProblems
}
$MediaPath = (Resolve-Path $MediaPath).ProviderPath
Write-Step "folder unduhan: $MediaPath"

$AlpineIso = Find-AlpineIso $MediaPath
if ($AlpineIso) { Write-Step "Alpine : $(Split-Path $AlpineIso -Leaf)" }
elseif ($Phase -le 11) { Add-Problem "ISO Alpine di $MediaPath" 'tidak ada' 'alpine-virt-<versi>-x86_64.iso' 'unduh ke folder ini, jangan ganti namanya: https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-virt-3.23.4-x86_64.iso' }

$needGolden = $Phase -le 1 -and -not (Test-Path $GoldenVhdPath -PathType Leaf)

if ($needGolden) {
    $WindowsIso = $null; $rejected = @()
    foreach ($c in Get-ChildItem -Path $MediaPath -Filter '*.iso' -File | Where-Object { $_.Name -notlike 'alpine*' -and $_.Name -notlike 'SQLServer*' }) {
        $why = Test-WindowsIso $c.FullName
        if (-not $why) { $WindowsIso = $c.FullName; break }
        $rejected += "$($c.Name): $why"
    }
    if ($WindowsIso) { Write-Step "Windows: $(Split-Path $WindowsIso -Leaf)" }
    else {
        Add-Problem 'ISO Windows Server 2025' $(if ($rejected) { $rejected -join '; ' } else { 'tidak ada' }) `
            'ISO Windows Server 2025 Evaluation (berisi Standard Desktop Experience)' 'unduh ISO English ke folder ini: https://www.microsoft.com/en-us/evalcenter/download-windows-server-2025'
    }
}

# --- NAT: Windows hanya mendukung satu NetNat
$otherNat = @(if ($Phase -le 12) { Get-NetNat -ErrorAction SilentlyContinue | Where-Object Name -ne $NatName })
if ($otherNat) {
    Add-Problem 'NAT di laptop' ($otherNat.Name -join ', ') "tidak ada NAT lain (Windows hanya mendukung satu)" `
        ("catat dulu: Get-NetNat | Format-List Name, InternalIPInterfaceAddressPrefix; lalu hapus: " +
         (($otherNat | ForEach-Object { "Remove-NetNat -Name '$($_.Name)'" }) -join '; '))
}

# --- ruang disk: build baru butuh ~45-65 GB; minta 80 GB kosong.
$root = [System.IO.Path]::GetPathRoot($LabPath)
$psd  = if ($root) { Get-PSDrive -Name $root.TrimEnd(':\') -ErrorAction SilentlyContinue }
if (-not $psd) {
    Add-Problem 'Drive untuk folder lab' $LabPath 'drive yang ada di laptop (mis. C:\HyperV-Lab)' 'isi folder di drive yang ada'
} else {
    $freeGB = [math]::Round($psd.Free / 1GB)
    if ($needGolden -and $freeGB -lt 80) {
        Add-Problem "Ruang kosong di $root" "$freeGB GB" 'min. 80 GB' 'kosongkan drive ini, atau pilih menu 1 lagi dan isi folder di drive lain, mis. D:\HyperV-Lab'
    } elseif ($freeGB -lt 20) {
        Write-Warning "Ruang kosong di ${root}: hanya $freeGB GB. Differencing disk akan membesar saat VM dipakai."
    }
}

# --- rencana VM (satu baris = satu VM). RamMode: Static | Dynamic. Data disk & OsDiskSize dalam byte.
$vms = @(
    @{ Name='RTR-01';     Os='Alpine';  Cpu=1; Ram=256MB; RamMode='Static';  Nics=@(@{Name='SiteA';    Switch='vSW-SiteA'}, @{Name='SiteB';    Switch='vSW-SiteB'}) }
    @{ Name='DC-01';      Os='Windows'; Cpu=2; Ram=2GB;   RamMode='Dynamic'; Nics=@(@{Name='SiteA';    Switch='vSW-SiteA'}); DataDisks=@(@{Name='iSCSI'; Size=60GB}) }
    @{ Name='HV-NODE-01'; Os='Windows'; Cpu=4; Ram=3GB;   RamMode='Static';  Nics=@(@{Name='Uplink-1'; Switch='vSW-SiteA'}, @{Name='Uplink-2'; Switch='vSW-SiteA'}); Nested=$true }
    @{ Name='HV-NODE-02'; Os='Windows'; Cpu=4; Ram=3GB;   RamMode='Static';  Nics=@(@{Name='Uplink-1'; Switch='vSW-SiteA'}, @{Name='Uplink-2'; Switch='vSW-SiteA'}); Nested=$true }
    @{ Name='DC-02';      Os='Windows'; Cpu=1; Ram=2GB;   RamMode='Dynamic'; Nics=@(@{Name='SiteB';    Switch='vSW-SiteB'}) }
    @{ Name='HV-DRC-01';  Os='Windows'; Cpu=4; Ram=3GB;   RamMode='Static';  Nics=@(@{Name='Uplink-1'; Switch='vSW-SiteB'}, @{Name='Uplink-2'; Switch='vSW-SiteB'}); Nested=$true; DataDisks=@(@{Name='Replica'; Size=40GB}) }
    @{ Name='SCVMM-01';   Os='Windows'; Cpu=4; Ram=4GB;   RamMode='Dynamic'; MaxRam=8GB; Nics=@(@{Name='SiteB'; Switch='vSW-SiteB'}); OsDiskSize=60GB }
)
$switches = 'vSW-SiteA', 'vSW-SiteB'
if ($Phase -le 1) {
    # VM yang sedang dibuat script ini saat terputus
    $half = $script:State.Creating
    if ($half -and (Get-VM -Name $half -ErrorAction SilentlyContinue)) {
        Write-Step "$half baru dibuat sebagian; dihapus dan dibuat lagi."
        Remove-VM -Name $half -Force
    }

    # --- switch yang sudah ada harus Internal
    foreach ($name in $switches) {
        $s = Get-VMSwitch -Name $name -ErrorAction SilentlyContinue
        if ($s -and "$($s.SwitchType)" -ne 'Internal') {
            Add-Problem "Switch $name" "$($s.SwitchType)" 'Internal' "Hyper-V Manager > Virtual Switch Manager > $name > Connection type = Internal network"
        }
    }

    # --- VM lab yang sudah ada harus sesuai rencana (dibuat manual atau dari percobaan sebelumnya)
    foreach ($vm in $vms) {
        $n = $vm.Name
        $v = Get-VM -Name $n -ErrorAction SilentlyContinue
        if (-not $v) { continue }
        $set = "Hyper-V Manager > $n > Settings"

        if ($v.Generation -ne 2) {
            Add-Problem "$n generasi" "Generation $($v.Generation)" 'Generation 2' "generasi tidak bisa diubah: hapus VM $n (dan disknya) di Hyper-V Manager, lalu jalankan script ini lagi"
        }
        if ($v.ProcessorCount -ne $vm.Cpu) {
            Add-Problem "$n vCPU" $v.ProcessorCount $vm.Cpu "$set > Processor > Number of virtual processors = $($vm.Cpu) (VM harus mati)"
        }
        $static = $vm.RamMode -eq 'Static'
        $ramText = { param($b) if ($b -ge 1GB) { '{0} GB' -f ($b / 1GB) } else { '{0} MB' -f ($b / 1MB) } }
        if ($v.DynamicMemoryEnabled -eq $static) {
            $want = if ($static) { 'mati (RAM static)' } else { 'aktif' }
            Add-Problem "$n Dynamic Memory" $(if ($v.DynamicMemoryEnabled) { 'aktif' } else { 'mati' }) $want "$set > Memory > Enable Dynamic Memory (VM harus mati)"
        }
        if ($v.MemoryStartup -ne $vm.Ram) {
            Add-Problem "$n RAM" (& $ramText $v.MemoryStartup) (& $ramText $vm.Ram) "$set > Memory > Startup RAM = $(& $ramText $vm.Ram) (VM harus mati)"
        }
        if (-not $static -and $v.DynamicMemoryEnabled) {
            $max = if ($vm.MaxRam) { $vm.MaxRam } else { $vm.Ram }
            if ($v.MemoryMaximum -ne $max) {
                Add-Problem "$n RAM maksimum" (& $ramText $v.MemoryMaximum) (& $ramText $max) "$set > Memory > Maximum RAM = $(& $ramText $max)"
            }
        }

        # Adapter jaringan: nama hanya bisa diubah lewat PowerShell (tidak ada di GUI).
        $nics = @(Get-VMNetworkAdapter -VMName $n)
        $wantNames = @($vm.Nics | ForEach-Object { $_.Name })
        $haveNames = @($nics | ForEach-Object { $_.Name })
        $missing = @($wantNames | Where-Object { $_ -notin $haveNames })
        $extra   = @($haveNames | Where-Object { $_ -notin $wantNames })
        if ($missing -or $extra) {
            # Nama adapter hanya bisa diubah lewat PowerShell (tidak ada di GUI). Pasangkan yang salah nama dengan yang kurang.
            $fix = @()
            $pairs = [math]::Min($missing.Count, $extra.Count)
            for ($i = 0; $i -lt $pairs; $i++) {
                $fix += "Rename-VMNetworkAdapter -VMName $n -Name '$($extra[$i])' -NewName '$($missing[$i])'"
            }
            foreach ($m in ($missing | Select-Object -Skip $pairs)) {
                $sw = ($vm.Nics | Where-Object Name -eq $m).Switch
                $fix += "Add-VMNetworkAdapter -VMName $n -Name '$m' -SwitchName '$sw'"
            }
            foreach ($x in ($extra | Select-Object -Skip $pairs)) {
                $fix += "Remove-VMNetworkAdapter -VMName $n -Name '$x'"
            }
            Add-Problem "$n adapter jaringan" (($haveNames -join ', ') -replace '^$', '(tidak ada)') ($wantNames -join ', ') `
                ("(PowerShell di laptop) " + ($fix -join '; '))
        }
        foreach ($want in $vm.Nics) {
            $a = $nics | Where-Object Name -eq $want.Name | Select-Object -First 1
            if (-not $a) { continue }
            if ($a.SwitchName -ne $want.Switch) {
                Add-Problem "$n adapter $($want.Name) terhubung ke" $(if ($a.SwitchName) { $a.SwitchName } else { '(tidak terhubung)' }) $want.Switch "$set > $($want.Name) > Virtual switch = $($want.Switch)"
            }
            if ("$($a.DeviceNaming)" -ne 'On') {
                Add-Problem "$n adapter $($want.Name) device naming" "$($a.DeviceNaming)" 'On' "(PowerShell di laptop, VM mati) Set-VMNetworkAdapter -VMName $n -Name '$($want.Name)' -DeviceNaming On"
            }
            if ($vm.Nested -and "$($a.MacAddressSpoofing)" -ne 'On') {
                Add-Problem "$n adapter $($want.Name) MAC spoofing" "$($a.MacAddressSpoofing)" 'On' "$set > $($want.Name) > Advanced Features > centang Enable MAC address spoofing"
            }
        }

        if ($vm.Nested -and -not (Get-VMProcessor -VMName $n).ExposeVirtualizationExtensions) {
            Add-Problem "$n nested virtualization" 'mati' 'aktif' "(PowerShell di laptop, VM mati) Set-VMProcessor -VMName $n -ExposeVirtualizationExtensions `$true"
        }

        if ($vm.Os -eq 'Alpine') {
            if ("$((Get-VMFirmware -VMName $n).SecureBoot)" -ne 'Off') {
                Add-Problem "$n Secure Boot" 'aktif' 'mati (Alpine tidak bisa boot dengan Secure Boot)' "$set > Security > hapus centang Enable Secure Boot"
            }
        }

        foreach ($d in $vm.DataDisks) {
            $sizes = @(Get-VMHardDiskDrive -VMName $n | ForEach-Object { (Get-VHD -Path $_.Path -ErrorAction SilentlyContinue).Size })
            if ($sizes -notcontains $d.Size) {
                Add-Problem "$n disk data $($d.Name)" 'tidak ada' "disk $([int]($d.Size / 1GB)) GB" "$set > SCSI Controller > Hard Drive > Add > New > VHDX dynamic $([int]($d.Size / 1GB)) GB"
            }
        }

        Write-Step "$n sudah ada: diperiksa."
    }
}

# --- SCVMM (fase 8-10): empat unduhan, diperiksa di awal agar kesalahan tidak baru muncul di tengah
$Work = [ordered]@{}   # yang masih harus disiapkan dari unduhan
$scvmmFiles = @(foreach ($f in 'SQLServer2022*.iso', 'SCVMM*.zip', 'adksetup.exe', 'adkwinpesetup.exe') { Get-ChildItem -Path $MediaPath -Filter $f -File })
if (-not $script:State.SkipSCVMM -and $Phase -le 8 -and -not $scvmmFiles) {
    Write-Host "`nUnduhan untuk SCVMM tidak ada di folder ini (SQL Server, SCVMM, ADK, WinPE)." -ForegroundColor Yellow
    if ((Read-Host 'Bangun lab tanpa SCVMM? Ketik y, atau Enter untuk berhenti') -eq 'y') { $script:State.SkipSCVMM = $true }
}
$WithSCVMM = -not $script:State.SkipSCVMM
$needMedia = $WithSCVMM -and $Phase -le 8
if ($needMedia) {
    # --- ISO SQL Server 2022
    $sqlIsos = @(Get-ChildItem -Path $MediaPath -Filter 'SQLServer2022*.iso' -File)
    if (-not $sqlIsos) {
        Add-Problem 'ISO SQL Server 2022' 'tidak ada' 'SQLServer2022*.iso' 'jalankan installer dari https://www.microsoft.com/en-us/evalcenter/download-sql-server-2022, pilih Download Media > ISO, simpan ke folder ini'
    } else {
        $why = Test-SqlIso $sqlIsos[0].FullName
        if ($why) { Add-Problem "ISO SQL Server 2022 ($($sqlIsos[0].Name))" $why 'ISO SQL Server 2022 Evaluation' 'unduh ulang ISO (Download Media > ISO)' }
        else { Write-Step "SQL Server 2022     : $($sqlIsos[0].Name)" }
    }

    # --- ADK + WinPE: installer harus versi 10.1.26100.x; layout dibuat di samping installer
    $layouts = @(
        @{ Exe = Join-Path $MediaPath 'adksetup.exe';      Dir = Join-Path $MediaPath 'ADK-offline';   Name = 'Windows ADK' }
        @{ Exe = Join-Path $MediaPath 'adkwinpesetup.exe'; Dir = Join-Path $MediaPath 'WinPE-offline'; Name = 'WinPE add-on' }
    )
    foreach ($l in $layouts) {
        $leaf = Split-Path $l.Exe -Leaf
        if (-not (Test-Path $l.Exe -PathType Leaf)) {
            Add-Problem $l.Name 'tidak ada' $leaf "unduh $($l.Name) 10.1.26100.x ke folder ini: https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install"; continue
        }
        $v = (Get-Item $l.Exe).VersionInfo.ProductVersion
        # Hanya ADK 10.1.26100.x yang mendukung Windows Server 2025; 10.1.28000.x tidak.
        if (([version]($v -replace '[^0-9.].*$', '')).Build -ne 26100) {
            Add-Problem "$($l.Name) ($leaf)" "versi $v" '10.1.26100.x' "unduh $($l.Name) 10.1.26100.x (bukan 10.1.28000), ADK dan WinPE harus versi yang sama: https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install"; continue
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
        Add-Problem 'SCVMM 2025' 'tidak ada' 'SCVMM*.zip' 'unduh System Center 2025 Virtual Machine Manager (.zip) ke folder ini: https://www.microsoft.com/en-us/evalcenter/download-system-center-2025'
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
}

Stop-IfProblems
Write-Host '  Semua pemeriksaan lulus.' -ForegroundColor Green

# ---------------------------------------------------------------- password
$sec = Get-LabPassword -New:(-not $HaveLab)
$Pw  = [Net.NetworkCredential]::new('', $sec).Password
$LocalCred  = [pscredential]::new('.\Administrator', $sec)
$DomainCred = [pscredential]::new("$NetBios\Administrator", $sec)
$script:State.Password = ConvertFrom-SecureString $sec   # terenkripsi (DPAPI) untuk akun Windows ini
Save-State
Write-Host "`nPembangunan dimulai. Biarkan jendela ini terbuka. Jika berhenti, buka script lagi dan pilih menu 1." -ForegroundColor Green

# ================================================================= UNDUHAN SCVMM: EKSTRAK DAN UNDUH LENGKAP
# adksetup.exe dan adkwinpesetup.exe hanya pengunduh; isinya diunduh di laptop karena VM lab tidak punya internet.
if ($Work.Count) { Write-Host "`n=== Menyiapkan unduhan SCVMM ===" -ForegroundColor Cyan }
if ($Work.Contains('vmm')) {
    $script:Step = 'ekstrak SCVMM'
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
}

$todo = @($Work.Keys | Where-Object { $_ -like 'layout-*' })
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
if ($needMedia) {
    $VmmSetupDir = Find-VmmSetupDir $VmmDir
    $SqlIsoPath  = $sqlIsos[0].FullName
    $AdkLayoutDir = $layouts[0].Dir; $WinPELayoutDir = $layouts[1].Dir
}

# ---------------------------------------------------------------- melanjutkan dari tengah
# VM lab tidak menyala sendiri setelah laptop restart. Yang sudah disiapkan fase sebelumnya dinyalakan di sini;
# DC-01 lebih dulu, karena domain dan disk cluster ada di sana.
if ($Phase -gt 2) {
    $script:Step = 'menyalakan VM lab'
    $need = @('RTR-01')
    if ($Phase -gt 3) { $need += 'DC-01' }
    if ($Phase -gt 4) { $need += 'DC-02' }
    if ($Phase -gt 5) { $need += @($HvHosts | ForEach-Object { $_.Name }) + $VmmVM }
    foreach ($n in $need) {
        if ("$((Get-VM -Name $n).State)" -ne 'Running') { Write-Step "$n mati, dinyalakan..."; Start-VM -Name $n }
        if ($n -eq 'DC-01') { Wait-VMReady -VMName $n -Cred $DomainCred }
    }
    foreach ($n in $need | Where-Object { $_ -notin 'RTR-01', 'DC-01' }) { Wait-VMReady -VMName $n -Cred $DomainCred }
    if ($Phase -gt 7) { Wait-ClusterUp }
}

# ================================================================= FASE 1
if ($Phase -le 1) {
    Write-Phase 1 'image Windows, dua switch, tujuh VM'
    if ($needGolden) {
        Write-Step 'membuat Golden Image langsung dari ISO (Expand-WindowsImage)...'
        New-Item (Split-Path $GoldenVhdPath) -ItemType Directory -Force | Out-Null
        # Dibangun dengan nama sementara; baru diganti ke nama akhir jika semua langkah berhasil.
        # File .building.vhdx hanya pernah dibuat oleh script ini (sisa percobaan yang gagal).
        $buildVhd = "$GoldenVhdPath.building.vhdx"
        if (Test-Path $buildVhd) { Dismount-VHD -Path $buildVhd -ErrorAction SilentlyContinue; Remove-Item $buildVhd -Force }
        $iso = Mount-Iso $WindowsIso
        try {
            $wim = Get-ChildItem "$($iso.Letter):\sources\install.*" | Where-Object Extension -in '.wim', '.esd' | Select-Object -First 1
            $img = Get-WindowsImage -ImagePath $wim.FullName | Where-Object ImageName -like '*Standard*Desktop*' | Select-Object -First 1
            Write-Step "edisi: $($img.ImageName)"
            New-VHD -Path $buildVhd -SizeBytes 40GB -Dynamic | Out-Null
            $disk = Mount-VHD -Path $buildVhd -Passthru | Get-Disk
            Initialize-Disk -Number $disk.Number -PartitionStyle GPT
            # Dibuat sebagai partisi data dulu agar bisa diberi huruf drive; diubah jadi EFI setelah bcdboot.
            $efi = New-Partition -DiskNumber $disk.Number -Size 260MB -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' -AssignDriveLetter
            $efi | Format-Volume -FileSystem FAT32 -NewFileSystemLabel 'System' -Confirm:$false | Out-Null
            # Initialize-Disk bisa sudah membuat partisi MSR; buat hanya jika belum ada.
            $msr = '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'
            if (-not (Get-Partition -DiskNumber $disk.Number | Where-Object GptType -eq $msr)) {
                New-Partition -DiskNumber $disk.Number -Size 16MB -GptType $msr | Out-Null
            }
            $os = New-Partition -DiskNumber $disk.Number -UseMaximumSize -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' -AssignDriveLetter
            $os | Format-Volume -FileSystem NTFS -NewFileSystemLabel 'Windows' -Confirm:$false | Out-Null
            $efiL = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $efi.PartitionNumber).DriveLetter
            $osL  = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $os.PartitionNumber).DriveLetter
            Write-Step 'menyalin image Windows (beberapa menit)...'
            Expand-WindowsImage -ImagePath $wim.FullName -Index $img.ImageIndex -ApplyPath "${osL}:\" | Out-Null
            # bcdboot milik laptop (bcdboot.exe dari dalam image tidak bisa berjalan dari disk yang di-mount).
            $bcdOut = & "$env:SystemRoot\System32\bcdboot.exe" "${osL}:\Windows" /s "${efiL}:" /f UEFI 2>&1
            if ($LASTEXITCODE -ne 0) { throw "bcdboot gagal (kode $LASTEXITCODE, Windows=${osL}:, System=${efiL}:): $($bcdOut -join ' ')" }
            Remove-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $efi.PartitionNumber -AccessPath "${efiL}:\"
            Set-Partition -DiskNumber $disk.Number -PartitionNumber $efi.PartitionNumber -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
        } finally {
            Dismount-VHD -Path $buildVhd -ErrorAction SilentlyContinue
            if ($iso.MountedHere) { Dismount-DiskImage -ImagePath $WindowsIso | Out-Null }
        }
        Rename-Item -Path $buildVhd -NewName (Split-Path $GoldenVhdPath -Leaf)
        Write-Host '  Golden Image dibuat.' -ForegroundColor Green
    } else {
        Write-Step 'sudah ada, dilewati.'
    }
    # Disk induk dikunci: VM hanya menulis ke differencing disk masing-masing.
    # JANGAN pernah menyalakan VM langsung dari disk induk ini.
    $golden = Get-Item $GoldenVhdPath
    if (-not $golden.IsReadOnly) { $golden.IsReadOnly = $true; Write-Step 'ditandai read-only.' }

    foreach ($name in $switches) {
        if (Get-VMSwitch -Name $name -ErrorAction SilentlyContinue) { Write-Step "$name sudah ada dan sesuai, dilewati."; continue }
        New-VMSwitch -Name $name -SwitchType Internal | Out-Null
        Write-Host "  $name dibuat (Internal)." -ForegroundColor Green
    }

    foreach ($vm in $vms) {
        $name = $vm.Name
        if (Get-VM -Name $name -ErrorAction SilentlyContinue) { Write-Step "$name sudah ada dan sesuai, dilewati."; continue }

        $vmDir = Join-Path $LabPath $name
        New-Item -ItemType Directory -Path $vmDir -Force | Out-Null
        $osDisk = Join-Path $vmDir "$name-OS.vhdx"
        # Sisa percobaan yang gagal (disk ada, VM tidak): hanya file dengan nama buatan script ini yang dihapus.
        $ownFiles = @("$name-OS.vhdx") + @($vm.DataDisks | ForEach-Object { "$name-$($_.Name).vhdx" })
        foreach ($f in $ownFiles) { $p = Join-Path $vmDir $f; if (Test-Path $p) { Remove-Item $p -Force } }

        if ($vm.Os -eq 'Windows') {
            New-VHD -Path $osDisk -ParentPath $GoldenVhdPath -Differencing | Out-Null
            # Perbesar differencing disk (SCVMM-01: 60 GB) HANYA jika lebih besar dari Golden Image,
            # lalu perluas partisi Windows sebelum VM pertama kali menyala.
            if ($vm.OsDiskSize -and (Get-VHD -Path $osDisk).Size -lt $vm.OsDiskSize) {
                Resize-VHD -Path $osDisk -SizeBytes $vm.OsDiskSize
                $disk = Mount-VHD -Path $osDisk -Passthru | Get-Disk
                try {
                    $part = Get-Partition -DiskNumber $disk.Number | Where-Object Type -eq 'Basic' |
                        Sort-Object Size -Descending | Select-Object -First 1
                    $max = (Get-PartitionSupportedSize -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber).SizeMax
                    if ($part.Size -lt $max - 1MB) { Resize-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber -Size $max }
                } finally { Dismount-VHD -Path $osDisk }
            }
            # unattend.xml ditulis sebelum VM dibuat: VM yang sudah ada pasti sudah memilikinya.
            $disk = Mount-VHD -Path $osDisk -Passthru | Get-Disk
            try {
                $part = Get-Partition -DiskNumber $disk.Number | Where-Object { $_.Type -eq 'Basic' -and $_.Size -gt 10GB } | Select-Object -First 1
                if (-not $part.DriveLetter) { $part | Add-PartitionAccessPath -AssignDriveLetter; $part = Get-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber }
                $panther = "$($part.DriveLetter):\Windows\Panther"
                New-Item $panther -ItemType Directory -Force | Out-Null
                Set-Content -Path "$panther\unattend.xml" -Value (New-UnattendXml $name) -Encoding UTF8
            } finally { Dismount-VHD -Path $osDisk }
        } else {
            New-VHD -Path $osDisk -SizeBytes 4GB -Dynamic | Out-Null
        }

        $script:Step = "Fase 1, membuat $name"
        $script:State.Creating = $name; Save-State   # terputus di sini: VM setengah jadi ini dihapus dan dibuat lagi
        New-VM -Name $name -Generation 2 -MemoryStartupBytes $vm.Ram -VHDPath $osDisk -Path $LabPath | Out-Null
        # New-VM selalu membuat satu adapter jaringan; dihapus karena adapter bernama ditambahkan di bawah.
        Get-VMNetworkAdapter -VMName $name | Remove-VMNetworkAdapter
        Set-VMProcessor -VMName $name -Count $vm.Cpu
        # Laptop dimatikan: VM ikut di-shut down, bukan disimpan (saved state tidak dianjurkan untuk domain controller).
        # Laptop menyala lagi: VM tidak menyala sendiri, karena urutannya penting (lihat README).
        Set-VM -Name $name -AutomaticCheckpointsEnabled $false -AutomaticStopAction ShutDown -AutomaticStartAction Nothing

        if ($vm.RamMode -eq 'Static') {
            Set-VMMemory -VMName $name -DynamicMemoryEnabled $false
        } else {
            $max = if ($vm.MaxRam) { $vm.MaxRam } else { $vm.Ram }
            Set-VMMemory -VMName $name -DynamicMemoryEnabled $true -MinimumBytes 512MB -StartupBytes $vm.Ram -MaximumBytes $max
        }

        foreach ($nic in $vm.Nics) {
            Add-VMNetworkAdapter -VMName $name -Name $nic.Name -SwitchName $nic.Switch
            # Device naming: nama adapter (mis. Uplink-1) terlihat dari dalam guest.
            Set-VMNetworkAdapter -VMName $name -Name $nic.Name -DeviceNaming On
        }

        foreach ($d in $vm.DataDisks) {
            $dataPath = Join-Path $vmDir "$name-$($d.Name).vhdx"
            New-VHD -Path $dataPath -SizeBytes $d.Size -Dynamic | Out-Null
            Add-VMHardDiskDrive -VMName $name -Path $dataPath
        }

        if ($vm.Os -eq 'Alpine') {
            Set-VMFirmware -VMName $name -EnableSecureBoot Off
            Add-VMDvdDrive -VMName $name -Path $AlpineIso
            Set-VMFirmware -VMName $name -FirstBootDevice (Get-VMDvdDrive -VMName $name)
        }

        if ($vm.Nested) {
            # Wajib saat VM mati: nested virtualization + MAC spoofing (untuk VM nested & SET).
            Set-VMProcessor -VMName $name -ExposeVirtualizationExtensions $true
            Get-VMNetworkAdapter -VMName $name | Set-VMNetworkAdapter -MacAddressSpoofing On
        }

        Write-Host "  $name dibuat." -ForegroundColor Green
        $script:Step = 'Fase 1'; $script:State.Creating = ''; Save-State
    }
    Complete-Phase 1
}

# ================================================================= FASE 2
if ($Phase -le 2) {
    Write-Phase 2 'router RTR-01'
    Enable-LabInternet
    $rtrDvd = Get-VMDvdDrive -VMName 'RTR-01' | Where-Object Path | Select-Object -First 1
    if ($rtrDvd) {
        # ISO masih terpasang = instalasi belum selesai, jadi aman diulang dari awal (disk dihapus saat instalasi).
        if ("$((Get-VM -Name 'RTR-01').State)" -ne 'Off') { Stop-VM -Name 'RTR-01' -TurnOff -Force }
        try {
            Start-LabFileServer
            Start-VM -Name 'RTR-01'
            $mac = (Get-VMNetworkAdapter -VMName 'RTR-01' -Name 'SiteA').MacAddress -replace '(..)(?!$)', '$1:'
            # NIC Site A dikenali dari MAC-nya, karena urutan eth0/eth1 tidak dijamin.
            Start-AlpineInstall 'RTR-01' '' @(
                "N=`$(grep -l $($mac.ToLower()) /sys/class/net/*/address | cut -d/ -f5); ip link set `$N up; ip addr add 10.10.10.1/24 dev `$N; ip route add default via $LaptopIP"
                'echo nameserver 1.1.1.1 > /etc/resolv.conf'
                "wget -qO /tmp/i.sh http://${LaptopIP}:$FilePort/rtr-01-install.sh && sh /tmp/i.sh"
            ) 'rtr-01-install.sh'
            Write-Step 'menunggu RTR-01 mati setelah instalasi...'
            $deadline = (Get-Date).AddMinutes(30)
            while ("$((Get-VM -Name 'RTR-01').State)" -ne 'Off') {
                if ((Get-Date) -gt $deadline) { throw 'RTR-01 belum mati setelah 30 menit. Lihat pesan di konsol RTR-01.' }
                Start-Sleep 5
            }
        } finally { Stop-LabFileServer }
        Write-Step 'lepas ISO, boot dari disk...'
        $rtrDvd | Set-VMDvdDrive -Path $null
        Set-VMFirmware -VMName 'RTR-01' -FirstBootDevice (Get-VMHardDiskDrive -VMName 'RTR-01')
    } else { Write-Step 'sudah terinstal di disk, dilewati.' }
    if ("$((Get-VM -Name 'RTR-01').State)" -ne 'Running') { Start-VM -Name 'RTR-01' }
    $deadline = (Get-Date).AddMinutes(5)
    while (-not (Test-Connection 10.10.10.1 -Count 1 -Quiet)) {
        if ((Get-Date) -gt $deadline) { throw 'laptop tidak bisa ping 10.10.10.1 lima menit setelah RTR-01 menyala. Cek konsol RTR-01: ip addr.' }
        Start-Sleep 5
    }
    Write-Host '  RTR-01 aktif: 10.10.10.1 (Site A), 10.20.20.1 (Site B).' -ForegroundColor Green
    Complete-Phase 2
}

# ================================================================= FASE 3
if ($Phase -le 3) {
    Write-Phase 3 'DC-01, domain vdc.lab'
    Start-VM -Name 'DC-01'
    if (Test-VMIsDC 'DC-01') {
        Write-Step 'DC-01 sudah menjadi domain controller vdc.lab, promosi dilewati.'
    } else {
        Wait-VMReady -VMName 'DC-01' -Cred $LocalCred
        Invoke-VM 'DC-01' $LocalCred $FinishSetupBlock
        Invoke-VM 'DC-01' $LocalCred $SetIpBlock -ArgumentList '10.10.10.10', '10.10.10.1', @('127.0.0.1'), $null
        Write-Step 'instal AD DS + promosi forest (server restart otomatis)...'
        try {
            Invoke-VM 'DC-01' $LocalCred {
                param($pw)
                Install-WindowsFeature AD-Domain-Services, DNS -IncludeManagementTools | Out-Null
                Install-ADDSForest -DomainName 'vdc.lab' -DomainNetbiosName 'VDC' -InstallDns `
                    -SafeModeAdministratorPassword (ConvertTo-SecureString $pw -AsPlainText -Force) -Force -WarningAction SilentlyContinue | Out-Null
            } -ArgumentList $Pw
            $msg = ''
        } catch { $msg = $_.Exception.Message }   # sesi terputus karena restart: normal
        Confirm-Promotion 'DC-01' $msg
    }
    Wait-VMReady -VMName 'DC-01' -Cred $DomainCred
    Write-Step 'menunggu layanan AD siap...'
    Invoke-VM 'DC-01' $DomainCred { for ($i = 0; $i -lt 60; $i++) { try { Get-ADDomain | Out-Null; return } catch { Start-Sleep 10 } }; throw 'AD belum siap.' }
    Complete-Phase 3
}

# ================================================================= FASE 4
if ($Phase -le 4) {
    Write-Phase 4 'dua site dan DC-02'
    if ($Phase -eq 4) {   # DC-01 mungkin baru dinyalakan; layanan AD menjawab beberapa saat setelah login bisa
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
    if (Test-VMIsDC 'DC-02') {
        Write-Step 'DC-02 sudah menjadi domain controller vdc.lab, promosi dilewati.'
    } else {
        Wait-VMReady -VMName 'DC-02' -Cred $LocalCred
        Invoke-VM 'DC-02' $LocalCred $FinishSetupBlock
        Invoke-VM 'DC-02' $LocalCred $SetIpBlock -ArgumentList '10.20.20.10', '10.20.20.1', @('10.10.10.10'), $null
        $reach = Invoke-VM 'DC-02' $LocalCred { (Test-NetConnection 10.10.10.10 -Port 389 -WarningAction SilentlyContinue).TcpTestSucceeded }
        if (-not $reach) { throw 'DC-02 tidak bisa mencapai DC-01 (10.10.10.10:389). Cek konsol RTR-01.' }
        Write-Step 'promosi DC-02 (restart otomatis)...'
        try {
            Invoke-VM 'DC-02' $LocalCred {
                param($pw)
                $s = ConvertTo-SecureString $pw -AsPlainText -Force
                Install-WindowsFeature AD-Domain-Services, DNS -IncludeManagementTools | Out-Null
                Install-ADDSDomainController -DomainName 'vdc.lab' -SiteName 'Site-B-DRC' -InstallDns `
                    -Credential ([pscredential]::new('VDC\Administrator', $s)) -SafeModeAdministratorPassword $s -Force -WarningAction SilentlyContinue | Out-Null
            } -ArgumentList $Pw
            $msg = ''
        } catch { $msg = $_.Exception.Message }   # sesi terputus karena restart: normal
        Confirm-Promotion 'DC-02' $msg
    }
    Wait-VMReady -VMName 'DC-02' -Cred $DomainCred
    Invoke-VM 'DC-02' $DomainCred { $a = (Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1).Name; Set-DnsClientServerAddress -InterfaceAlias $a -ServerAddresses 10.20.20.10, 10.10.10.10 }
    Invoke-VM 'DC-01' $DomainCred { $a = (Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1).Name; Set-DnsClientServerAddress -InterfaceAlias $a -ServerAddresses 10.10.10.10, 10.20.20.10 }
    Complete-Phase 4
}

# ================================================================= FASE 5
if ($Phase -le 5) {
    Write-Phase 5 'Hyper-V dan SET di tiga server, masuk domain'
    foreach ($h in $HvHosts) {
        $n = $h.Name
        Start-VM -Name $n -ErrorAction SilentlyContinue
        if (Test-VMDomainJoined $n) { Write-Step "$n sudah join domain, dilewati."; Invoke-VM $n $DomainCred $AdminBlock -ArgumentList @('VDC\svc-vmm', 'VDC\svc-vmmhost'), $true; continue }

        Invoke-VM $n $LocalCred $FinishSetupBlock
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
        Invoke-VM $n $DomainCred $AdminBlock -ArgumentList @('VDC\svc-vmm', 'VDC\svc-vmmhost'), $true
    }

    $n = 'SCVMM-01'
    Start-VM -Name $n -ErrorAction SilentlyContinue
    if (-not (Test-VMDomainJoined $n)) {
        Invoke-VM $n $LocalCred $FinishSetupBlock
        Invoke-VM $n $LocalCred { $p = Get-Partition -DriveLetter C; $max = (Get-PartitionSupportedSize -DriveLetter C).SizeMax; if ($p.Size -lt $max - 1MB) { Resize-Partition -DriveLetter C -Size $max } }
        Invoke-VM $n $LocalCred $SetIpBlock -ArgumentList '10.20.20.40', '10.20.20.1', @('10.20.20.10', '10.10.10.10'), $null
        Invoke-VM $n $LocalCred $JoinBlock -ArgumentList $Pw
        Restart-VMGuest -VMName $n -WaitCred $DomainCred
    }
    # Akun layanan VMM harus admin lokal di server VMM.
    Invoke-VM $n $DomainCred $AdminBlock -ArgumentList @('VDC\svc-vmm'), $false
    Complete-Phase 5
}

if ($Phase -le 6) {
    foreach ($n in @($HvHosts.Name) + 'SCVMM-01') {
        if (-not (Test-VMDomainJoined $n)) { throw "$n belum join domain vdc.lab. Jalankan lagi dengan -StartPhase 5." }
    }
    Write-Step 'semua host + SCVMM-01 sudah join domain (dicek PartOfDomain).'
}

# ================================================================= FASE 6
if ($Phase -le 6) {
    Write-Phase 6 'disk bersama (iSCSI)'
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
    Complete-Phase 6
}

# ================================================================= FASE 7
if ($Phase -le 7) {
    Write-Phase 7 'Failover Cluster CLU-SITEA'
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
# Disk cluster yang sudah ada tetapi belum dipakai, dikenali dari ukurannya (DiskIdGuid = Guid disk GPT).
function Get-AvailableClusterDisk([scriptblock]$SizeTest) {
    Get-ClusterResource | Where-Object { $_.ResourceType -eq 'Physical Disk' -and $_.OwnerGroup -eq 'Available Storage' } | Where-Object {
        $g = ($_ | Get-ClusterParameter -Name DiskIdGuid -ErrorAction SilentlyContinue).Value
        $d = if ($g) { Get-Disk | Where-Object { $_.Guid -eq $g } | Select-Object -First 1 }
        $d -and (& $SizeTest $d.Size)
    } | Select-Object -First 1
}
$nodes = 'HV-NODE-01', 'HV-NODE-02'
# Semua perintah cluster di bawah memakai cluster LOKAL (node ini anggotanya), bukan nama CLU-SITEA,
# karena nama itu bisa belum terdaftar di DNS sesaat setelah dibuat ("No such host is known").
if (-not (Get-Cluster -ErrorAction SilentlyContinue)) {
    Test-Cluster -Node $nodes -WarningAction SilentlyContinue | Out-Null
    New-Cluster -Name CLU-SITEA -Node $nodes -StaticAddress 10.10.10.30 -NoStorage -WarningAction SilentlyContinue | Out-Null
}
for ($i = 0; $i -lt 30 -and -not (Get-Cluster -ErrorAction SilentlyContinue); $i++) { Start-Sleep 10 }
if (-not (Get-ClusterQuorum).QuorumResource) {
    $disk = @(Get-ClusterAvailableDisk -ErrorAction SilentlyContinue) | Where-Object Size -le 2GB | Select-Object -First 1
    if ($disk) { $r = $disk | Add-ClusterDisk; $r.Name = 'Disk-Quorum' } else { $r = Get-AvailableClusterDisk { param($size) $size -le 2GB } }
    if (-not $r) { throw 'Disk 1 GB untuk witness tidak ditemukan di cluster.' }
    Set-ClusterQuorum -DiskWitness $r.Name | Out-Null
}
if (-not (Get-ClusterSharedVolume -ErrorAction SilentlyContinue)) {
    $disk = @(Get-ClusterAvailableDisk -ErrorAction SilentlyContinue) | Where-Object Size -gt 2GB | Select-Object -First 1
    if ($disk) { $r = $disk | Add-ClusterDisk; $r.Name = 'Disk-CSV01' } else { $r = Get-AvailableClusterDisk { param($size) $size -gt 2GB } }
    if (-not $r) { throw 'Disk 40 GB untuk CSV tidak ditemukan di cluster.' }
    Add-ClusterSharedVolume -Name $r.Name | Out-Null
}
Get-ClusterNode | Format-Table Name, State
Get-ClusterQuorum | Format-List QuorumResource
Get-ClusterSharedVolume | Format-Table Name, State, OwnerNode
'@
    Complete-Phase 7
}

# ================================================================= FASE 8
if ($WithSCVMM -and $Phase -le 8) {
    Write-Phase 8 'ADK, WinPE, dan SQL Server di SCVMM-01'
    $sqlIsoName = Split-Path $SqlIsoPath -Leaf
    $ramGB      = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
    $sqlMaxMB   = if ($ramGB -ge 48) { 4096 } else { 2048 }   # 32 GB -> 2048, 64 GB -> 4096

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
            New-Item "${L}:\SQL" -ItemType Directory -Force | Out-Null
            Copy-Item $SqlIsoPath "${L}:\SQL\$sqlIsoName"
            Copy-Item $AdkLayoutDir "${L}:\ADK" -Recurse
            Copy-Item $WinPELayoutDir "${L}:\WinPE" -Recurse
            Copy-Item $VmmSetupDir "${L}:\VMM" -Recurse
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
    # SQL mengambil RAM sebanyak yang tersedia dan bisa membuat SCVMM kehabisan RAM, jadi dibatasi.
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
    } -ArgumentList $sqlMaxMB
    if ($r -ne 'ok') { throw "sqlcmd: $r" }
    Write-Host "  Memori SQL Server dibatasi $sqlMaxMB MB." -ForegroundColor Green
    Complete-Phase 8
}

# ================================================================= FASE 9
if ($WithSCVMM -and $Phase -le 9) {
    Write-Phase 9 'SCVMM 2025'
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
    Complete-Phase 9
}

# ================================================================= FASE 10
if ($WithSCVMM -and $Phase -le 10) {
    Write-Phase 10 'menambahkan server Hyper-V ke SCVMM'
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
    foreach ($n in $Nodes) {
        $st = Invoke-VM $n $DomainCred {
            param([string[]]$ids)
            $have = @(Get-MSDSMSupportedHW | ForEach-Object { "$($_.VendorId)|$($_.ProductId)" })
            [pscustomobject]@{ Missing = @($ids | Where-Object { $have -notcontains $_ }); List = ($have -join ';'); Mark = Get-Date }
        } -ArgumentList (, $VmmMpioIds)
        if ($st.Missing.Count) { throw "${n}: daftar MPIO untuk VMM belum lengkap ($($st.Missing -join ', ')). Jalankan lagi dengan -StartPhase 6." }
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
    foreach ($n in $Nodes) {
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
        Restart-ClusterNode $n
    }
    Complete-Phase 10
}

# ================================================================= FASE 11
if ($Phase -le 11) {
    Write-Phase 11 'VM-APP-01 di dalam cluster'
    $app = Get-AppVm
    if (-not (Test-Installed $app)) {
        Confirm-CsvWritable
        Enable-LabInternet
        $sess = New-PSSession -VMName 'HV-NODE-01' -Credential $DomainCred
        try {
            $have = Invoke-Command -Session $sess { param($d, $f) New-Item $d -ItemType Directory -Force | Out-Null; if (Test-Path $f) { (Get-Item $f).Length } else { 0 } } -ArgumentList "$Csv\ISO", "$Csv\ISO\alpine.iso"
            if ($have -ne (Get-Item $AlpineIso).Length) {
                Write-Step 'menyalin ISO Alpine ke CSV...'
                Copy-Item -Path $AlpineIso -Destination "$Csv\ISO\alpine.iso" -ToSession $sess -Force
            }
        } finally { Remove-PSSession $sess }

        if (-not $app) {
            Invoke-VMAsDomainAdmin -VMName 'HV-NODE-01' -Body @'
$name = 'VM-APP-01'
$vhd = "C:\ClusterStorage\Volume1\$name\$name.vhdx"
New-Item -ItemType Directory -Path (Split-Path $vhd) -Force | Out-Null
if (-not (Test-Path $vhd)) { New-VHD -Path $vhd -SizeBytes 4GB -Dynamic | Out-Null }
New-VM -Name $name -Generation 2 -MemoryStartupBytes 256MB -VHDPath $vhd -Path C:\ClusterStorage\Volume1 -SwitchName 'SET-vSwitch' | Out-Null
Set-VMMemory -VMName $name -DynamicMemoryEnabled $false
Set-VMProcessor -VMName $name -Count 1
Set-VMFirmware -VMName $name -EnableSecureBoot Off
Add-VMDvdDrive -VMName $name -Path 'C:\ClusterStorage\Volume1\ISO\alpine.iso'
Set-VMFirmware -VMName $name -FirstBootDevice (Get-VMDvdDrive -VMName $name)
Set-VM -VMName $name -AutomaticCheckpointsEnabled $false
'@
            $app = Get-AppVm
        }
        if (-not $app) { throw 'VM-APP-01 tidak ditemukan setelah dibuat.' }
        $appNode = $app.Node
        # ISO masih terpasang = instalasi belum selesai, jadi aman dimatikan dan diulang (disk dihapus saat instalasi).
        Invoke-VMAsDomainAdmin -VMName $appNode -Body @'
$name = 'VM-APP-01'
if (-not (Get-ClusterGroup -Name $name -ErrorAction SilentlyContinue)) { Add-ClusterVirtualMachineRole -VMName $name | Out-Null }
if ("$((Get-VM -Name $name).State)" -ne 'Off') { Stop-VM -Name $name -TurnOff -Force; Start-Sleep 5 }
Start-ClusterGroup -Name $name | Out-Null
'VM-APP-01 menyala dari ISO.'
'@
        $app = Get-AppVm; if ($app) { $appNode = $app.Node }
        try {
            Start-LabFileServer
            Start-AlpineInstall $AppVM $appNode @(
                'ip link set eth0 up; ip addr add 10.10.10.100/24 dev eth0; ip route add default via 10.10.10.1'
                'echo nameserver 1.1.1.1 > /etc/resolv.conf'
                "wget -qO /tmp/i.sh http://${LaptopIP}:$FilePort/vm-app-01-install.sh && sh /tmp/i.sh"
            ) 'vm-app-01-install.sh'
            Write-Step 'menunggu VM-APP-01 mati setelah instalasi...'
            $deadline = (Get-Date).AddMinutes(30)
            do {
                if ((Get-Date) -gt $deadline) { throw 'VM-APP-01 belum mati 30 menit setelah instalasi dimulai. Lihat pesan di konsolnya.' }
                Start-Sleep 5
                $app = Get-AppVm
            } while (-not $app -or $app.State -ne 'Off')
        } finally { Stop-LabFileServer }
        if ($app.DiskMB -le 64) { throw 'VM-APP-01 mati, tetapi disknya masih kosong. Internet laptop harus tersambung selama instalasi.' }
        Write-Step 'lepas ISO, boot dari disk...'
        Invoke-VMAsDomainAdmin -VMName $app.Node -Body @'
Set-VMDvdDrive -VMName 'VM-APP-01' -Path $null
Set-VMFirmware -VMName 'VM-APP-01' -FirstBootDevice (Get-VMHardDiskDrive -VMName 'VM-APP-01')
Start-ClusterGroup -Name 'VM-APP-01' | Out-Null
'@
    } elseif ($app.State -ne 'Running') {
        Write-Step 'VM-APP-01 sudah terinstal, dinyalakan...'
        Invoke-VMAsDomainAdmin -VMName $app.Node -Body "Start-ClusterGroup -Name 'VM-APP-01' | Out-Null"
    } else { Write-Step 'VM-APP-01 sudah terinstal.' }

    Write-Step "boot pertama: memasang guest tools dan halaman web, menunggu $AppUrl ..."
    $deadline = (Get-Date).AddMinutes(15)
    while (-not (Test-AppWeb)) {
        if ((Get-Date) -gt $deadline) { throw "$AppUrl belum menjawab setelah 15 menit. Di konsol VM-APP-01 (login root): cat /var/log/firstboot.log" }
        Start-Sleep 10
    }
    Write-Host "  VM-APP-01 hidup: $AppUrl" -ForegroundColor Green
    Complete-Phase 11
}

# ================================================================= FASE 12
if ($Phase -le 12) {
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
    Complete-Phase 12
}

# ================================================================= FASE 13
if ($Phase -le 13) {
    Write-Phase 13 'pemeriksaan akhir'
    Remove-NetNat -Name 'LabTempNat' -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item $WebDir -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path "$MediaVhd.ok") { Remove-Item $MediaVhd, "$MediaVhd.ok" -Force -ErrorAction SilentlyContinue }   # sudah dilepas di fase 9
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
    Complete-Phase 13
    Write-Host "`nLab selesai." -ForegroundColor Green
    Show-Next
}
