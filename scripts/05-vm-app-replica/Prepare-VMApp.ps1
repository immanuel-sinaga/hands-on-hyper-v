#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Menyiapkan VM-APP-01 dan tempat replikanya: ISO Alpine ke CSV, disk R: di HV-DRC-01, lalu instalasi
    Alpine dan halaman web setelah VM-APP-01 dibuat manual.

.DESCRIPTION
    Jalankan di laptop, dari folder media yang sama dengan Prepare-Media.ps1. Biarkan jendelanya terbuka:
    script menunggu VM-APP-01 dibuat manual, lalu melanjutkan sendiri.

    Yang dikerjakan manual:
      - membuat VM-APP-01 di Failover Cluster Manager (nilainya ditampilkan script);
      - mengetik 3 baris di konsol VM-APP-01 (ditampilkan script).
    Hyper-V Replica juga manual, sesudah script ini; periksa hasilnya dengan Test-Replica.ps1.

    Urutan kerja:
      0. PEMERIKSAAN cluster, SET-vSwitch, disk replika, ISO, dan internet. Jika ada yang tidak sesuai,
         script menampilkan SEMUA masalah beserta cara memperbaikinya, lalu berhenti tanpa mengubah apa pun.
      1. Menyalin ISO Alpine ke CSV, supaya kedua node bisa membacanya. Menyiapkan disk 40 GB di HV-DRC-01
         sebagai R:, dan folder replika di kedua sisi: R:\Replica dan C:\ClusterStorage\Volume1\Replica.
      2. Menunggu VM-APP-01 dibuat manual, dan memeriksa pengaturannya.
      3. Menunggu Alpine terinstal (VM mati sendiri), melepas ISO, lalu menyalakannya lagi. Saat boot pertama,
         VM memasang Hyper-V guest tools dan halaman web.
      4. Uji: http://10.10.10.100 dari laptop, dan VM-APP-01 sebagai peran cluster yang Online.
         NAT 'LabTempNat' lalu dihapus: tidak ada lagi yang perlu diunduh, dan lab kembali offline.

    Yang sudah selesai dilewati, jadi script aman dijalankan ulang.

.EXAMPLE
    # PowerShell sebagai Administrator
    Set-ExecutionPolicy -Scope Process Bypass -Force
    cd C:\ISO                                          # folder media
    & 'C:\hands-on-hyper-v\scripts\05-vm-app-replica\Prepare-VMApp.ps1'

.NOTES
    Jalankan di : laptop (L0), PowerShell sebagai Administrator, dari folder media. Butuh internet.
    Sebelumnya  : SCVMM selesai (CLU-SITEA dan HV-DRC-01 sudah ditambahkan di konsolnya), dan kedua node
                  sudah di-restart sesudahnya
    Sesudahnya  : Hyper-V Replica manual, lalu Test-Replica.ps1
    Password    : password lab yang sama dengan Build-BaseInfra.ps1
    Pemulihan   : script berhenti di tengah? Perbaiki penyebabnya, lalu jalankan lagi.
#>
param(
    [string]$MediaPath = (Get-Location).Path   # folder media; default: folder saat ini (cd)
)

$ErrorActionPreference = 'Stop'
$Domain   = 'vdc.lab'
$NetBios  = 'VDC'
$AppVM    = 'VM-APP-01'
$AppUrl   = 'http://10.10.10.100'
$Nodes    = 'HV-NODE-01', 'HV-NODE-02'
$Drc      = 'HV-DRC-01'
$HvHosts  = $Nodes + $Drc
$Csv      = 'C:\ClusterStorage\Volume1'
$CsvIso   = "$Csv\ISO\alpine.iso"
$LaptopIP = '10.10.10.254'
$FilePort = 8080
$NatName  = 'LabTempNat'
$FwRule   = 'Lab temp HTTP 8080'
$script:Step = 'pemeriksaan'
$script:FileServer = $null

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
# untuk perintah cluster dan replikasi yang menghubungi server lain (sesi remote biasa tidak meneruskan login).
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

function Find-AlpineIso([string]$dir) {
    $isos = @(Get-ChildItem -Path $dir -Filter 'alpine-virt-*-x86_64.iso' -File -ErrorAction SilentlyContinue)
    if (-not $isos) { return $null }
    $isos | Sort-Object -Descending -Property {
        $v = $_.Name -replace '^alpine-virt-([0-9.]+)-x86_64\.iso$', '$1'
        try { [version]$v } catch { [version]'0.0' }
    } | Select-Object -First 1 -ExpandProperty FullName
}

# Server file kecil di laptop, supaya VM-APP-01 bisa mengambil script Alpine dari folder ini.
function Start-LabFileServer {
    if (-not (Get-NetFirewallRule -DisplayName $FwRule -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $FwRule -Direction Inbound -Protocol TCP -LocalPort $FilePort -Action Allow -Profile Any | Out-Null
    }
    $script:FileServer = Start-Job -ArgumentList $PSScriptRoot, $FilePort -ScriptBlock {
        param($root, $port)
        $l = [System.Net.HttpListener]::new(); $l.Prefixes.Add("http://+:$port/"); $l.Start()
        while ($l.IsListening) {
            $t = $l.GetContextAsync()
            while (-not $t.Wait(500)) { }   # menunggu bertahap agar Stop-Job tidak macet
            $c = $t.Result
            $p = Join-Path $root ($c.Request.Url.AbsolutePath.TrimStart('/') -replace '/', '\')
            if (Test-Path $p -PathType Leaf) {
                $b = [Text.Encoding]::UTF8.GetBytes(([IO.File]::ReadAllText($p) -replace "`r`n", "`n"))
                $c.Response.OutputStream.Write($b, 0, $b.Length)
            } else { $c.Response.StatusCode = 404 }
            $c.Response.Close()
        }
    }
    # Pastikan benar-benar melayani sebelum perintah wget ditampilkan (mis. port 8080 dipakai program lain).
    for ($i = 0; $i -lt 15; $i++) {
        try {
            $wc = [Net.WebClient]::new(); $wc.Proxy = $null   # jangan lewat proxy Windows
            [void]$wc.DownloadString("http://${LaptopIP}:$FilePort/vm-app-01-install.sh"); return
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

# VM-APP-01 di kedua node: keadaan dan pengaturannya. $null = belum dibuat.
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
function Get-AppVmIssue($v) {
    if ($v.Generation -ne 2) { 'Generation 1: hapus VM ini dan buat lagi dengan Generation 2' }
    if ($v.Path -notlike "$Csv*" -or $v.Disk -notlike "$Csv*") { "lokasi VM atau disk bukan di ${Csv}: hapus VM ini dan buat lagi di sana" }
    if ($v.RamMB -ne 256 -or $v.Dynamic) { 'Settings > Memory: 256 MB, tanpa Dynamic Memory' }
    if ($v.Switch -ne 'SET-vSwitch') { 'Settings > Network Adapter > Virtual switch: SET-vSwitch' }
    if ($v.SecureBoot -ne 'Off') { 'Settings > Security: hapus centang Enable Secure Boot' }
    if (-not $v.Iso -and $v.DiskMB -le 64) { "Settings > SCSI Controller > DVD Drive > Image file: $CsvIso" }
    if (-not $v.Role) { "belum menjadi peran cluster: Failover Cluster Manager > Roles > Configure Role > Virtual Machine > $AppVM" }
}
function Test-AppWeb { try { (Invoke-WebRequest $AppUrl -UseBasicParsing -TimeoutSec 5).Content -match 'masih hidup' } catch { $false } }

# ================================================================= 0. PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
foreach ($f in 'vm-app-01-install.sh', 'vm-app-01-setup.sh', 'hv_set_ifconfig') {
    if (-not (Test-Path "$PSScriptRoot\$f")) { Add-Problem "File $f" "tidak ada di $PSScriptRoot" 'ada di folder script ini' 'unduh ulang repo' }
}
if (-not (Get-Module -ListAvailable -Name Hyper-V)) {
    Add-Problem 'Hyper-V di laptop' 'tidak aktif' 'aktif' 'jalankan script ini di laptop yang dipakai Build-BaseInfra.ps1'
    Stop-IfProblems
}
foreach ($n in @('RTR-01', 'DC-01', 'DC-02') + $HvHosts) {
    $vm = Get-VM -Name $n -ErrorAction SilentlyContinue
    if (-not $vm) { Add-Problem "VM $n" 'tidak ada' 'ada' 'jalankan Build-BaseInfra.ps1' }
    elseif ("$($vm.State)" -ne 'Running') { Add-Problem "VM $n" "$($vm.State)" 'Running' "Hyper-V Manager > $n > Start" }
}
Stop-IfProblems

$sec = Read-Host -AsSecureString 'Password lab (sama dengan saat Build-BaseInfra.ps1)'
$Pw  = [Net.NetworkCredential]::new('', $sec).Password
$DomainCred = [pscredential]::new("$NetBios\Administrator", $sec)

# --- semua server bisa dihubungi (yang masih boot dicoba lagi, total +-2 menit)
Write-Step 'menghubungi ketiga host Hyper-V...'
$left = $HvHosts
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

# --- cluster dan CSV (dibaca dari HV-NODE-01)
$c = Invoke-VM 'HV-NODE-01' $DomainCred {
    param($csv, $iso)
    $k = if (Get-Command Get-Cluster -ErrorAction SilentlyContinue) { Get-Cluster -ErrorAction SilentlyContinue }
    [pscustomobject]@{
        Name  = [string]$k.Name
        Up    = @(if ($k) { Get-ClusterNode | Where-Object { "$($_.State)" -eq 'Up' } | ForEach-Object { [string]$_.Name } })
        Csv   = Test-Path $csv
        # Disk cluster bisa tampil Online tetapi menolak tulisan ("Online (No Access)"); hanya uji tulis yang memastikan.
        Write = $(if (Test-Path $csv) {
            try { Set-Content -Path "$csv\_uji-tulis.tmp" -Value 'x' -ErrorAction Stop; 'OK' } catch { [string]$_.Exception.Message }
            Remove-Item "$csv\_uji-tulis.tmp" -Force -ErrorAction SilentlyContinue
        })
        Iso   = $(if (Test-Path $iso) { (Get-Item $iso).Length } else { 0 })
    }
} -ArgumentList $Csv, $CsvIso
$fcm = 'di HV-NODE-01: Failover Cluster Manager'
if ($c.Name -ne 'CLU-SITEA') { Add-Problem 'Cluster' $(if ($c.Name) { $c.Name } else { 'belum ada' }) 'CLU-SITEA' "$fcm > Create Cluster (HV-NODE-01 dan HV-NODE-02, 10.10.10.30)" }
else {
    foreach ($n in $Nodes) { if ($c.Up -notcontains $n) { Add-Problem "Node $n di cluster" 'tidak Up' 'Up' "$fcm > Nodes: cek $n, lalu More Actions > Start Cluster Service" } }
    if (-not $c.Csv) { Add-Problem 'Cluster Shared Volume' 'tidak ada' $Csv "$fcm > Storage > Disks > disk 40 GB > Add to Cluster Shared Volumes" }
    elseif ($c.Write -ne 'OK') { Add-Problem 'Disk cluster' "tidak bisa ditulis ($($c.Write))" 'bisa ditulis' 'restart HV-NODE-01 dan HV-NODE-02 (DC-01 tetap menyala), tunggu keduanya Up' }
}
foreach ($n in $HvHosts) {
    if (-not (Invoke-VM $n $DomainCred { [bool](Get-VMSwitch -Name 'SET-vSwitch' -ErrorAction SilentlyContinue) })) {
        Add-Problem "SET-vSwitch di $n" 'tidak ada' 'ada' "di ${n}: New-VMSwitch -Name SET-vSwitch -NetAdapterName Uplink-1, Uplink-2 -EnableEmbeddedTeaming `$true, lalu isi lagi IP-nya di vEthernet (SET-vSwitch)"
    }
}

# --- disk replika di HV-DRC-01
$d = Invoke-VM $Drc $DomainCred {
    $r = Get-Volume -DriveLetter R -ErrorAction SilentlyContinue
    [pscustomobject]@{
        R    = [bool]$r
        SizeGB = $(if ($r) { [math]::Round($r.Size / 1GB) } else { 0 })
        Raw  = @(Get-Disk | Where-Object { "$($_.PartitionStyle)" -eq 'RAW' -and [math]::Round($_.Size / 1GB) -eq 40 }).Count
    }
}
if ($d.R -and $d.SizeGB -lt 38) {
    Add-Problem "Drive R: di $Drc" "$($d.SizeGB) GB" 'disk replika 40 GB' "di ${Drc}: Disk Management > ganti huruf drive itu, supaya R: bebas"
} elseif (-not $d.R -and -not $d.Raw) {
    Add-Problem "Disk replika 40 GB di $Drc" 'tidak ada disk kosong 40 GB' 'disk kosong 40 GB, atau sudah menjadi R:' "di ${Drc}: Disk Management. Disk sudah diformat? Ubah huruf drive-nya ke R:"
}

# --- VM-APP-01 dan yang dibutuhkan untuk memasangnya
$app  = if ($Problems.Count -eq 0) { Get-AppVm }
$done = (Test-Installed $app) -and (Test-AppWeb)
if (-not $done) {
    $iso = Find-AlpineIso $MediaPath
    if (-not $iso) { Add-Problem "ISO Alpine di $MediaPath" 'tidak ada' 'alpine-virt-*-x86_64.iso' 'jalankan script ini dari folder media (cd), atau unduh ISO-nya (link di deck slide 2)' }
    $otherNat = @(Get-NetNat -ErrorAction SilentlyContinue | Where-Object Name -ne $NatName)
    if ($otherNat) {
        Add-Problem 'NAT di laptop' ($otherNat.Name -join ', ') 'tidak ada NAT lain (Windows hanya mendukung satu)' `
            ('catat dulu: Get-NetNat | Format-List Name, InternalIPInterfaceAddressPrefix; lalu hapus: ' + (($otherNat | ForEach-Object { "Remove-NetNat -Name '$($_.Name)'" }) -join '; '))
    }
    if (-not (Test-Connection 10.10.10.1 -Count 2 -Quiet)) { Add-Problem 'RTR-01 dari laptop' 'tidak menjawab ping' '10.10.10.1 menjawab' 'cek konsol RTR-01: ip addr' }
    $tcp = [Net.Sockets.TcpClient]::new()
    try { $net = $tcp.ConnectAsync('dl-cdn.alpinelinux.org', 443).Wait(8000) } catch { $net = $false } finally { $tcp.Dispose() }
    if (-not $net) { Add-Problem 'Internet laptop' 'dl-cdn.alpinelinux.org tidak terjangkau' 'terjangkau (Alpine mengunduh paketnya dari sana)' 'cek koneksi internet laptop' }
}
Stop-IfProblems
Write-Host '  Semua pemeriksaan lulus: cluster, host, dan disk replika siap.' -ForegroundColor Green

# ================================================================= 1. ISO DAN DISK REPLIKA
Write-Host "`n[1/4] ISO Alpine dan disk replika" -ForegroundColor Cyan
if ($done) { Write-Step "$AppVM sudah terpasang; ISO tidak disalin lagi." }
elseif ($c.Iso -eq (Get-Item $iso).Length) { Write-Step 'ISO Alpine sudah ada di CSV, dilewati.' }
else {
    $script:Step = 'menyalin ISO Alpine ke CSV'
    $sess = New-PSSession -VMName 'HV-NODE-01' -Credential $DomainCred
    try {
        Invoke-Command -Session $sess { param($p) New-Item $p -ItemType Directory -Force | Out-Null } -ArgumentList "$Csv\ISO"
        Copy-Item -Path $iso -Destination $CsvIso -ToSession $sess -Force
    } finally { Remove-PSSession $sess }
    Write-Host "  ISO Alpine: $CsvIso" -ForegroundColor Green
}
$script:Step = "disk replika di $Drc"
Invoke-VM $Drc $DomainCred {
    $ErrorActionPreference = 'Stop'
    if (-not (Get-Volume -DriveLetter R -ErrorAction SilentlyContinue)) {
        $k = @(Get-Disk | Where-Object { "$($_.PartitionStyle)" -eq 'RAW' -and [math]::Round($_.Size / 1GB) -eq 40 })[0]
        if ($k.IsOffline) { Set-Disk -Number $k.Number -IsOffline $false }
        Initialize-Disk -Number $k.Number -PartitionStyle GPT
        New-Partition -DiskNumber $k.Number -DriveLetter R -UseMaximumSize | Format-Volume -FileSystem NTFS -NewFileSystemLabel Replica -Confirm:$false | Out-Null
    }
    New-Item 'R:\Replica' -ItemType Directory -Force | Out-Null
}
Invoke-VM 'HV-NODE-01' $DomainCred { param($p) New-Item $p -ItemType Directory -Force | Out-Null } -ArgumentList "$Csv\Replica"
Write-Host "  Folder replika: R:\Replica ($Drc) dan $Csv\Replica (cluster)" -ForegroundColor Green

if ($done) { Write-Step "[2/4] dan [3/4]: $AppVM sudah dibuat dan terpasang, dilewati." }
else {
    # ============================================================= 2. MENUNGGU VM DIBUAT
    Write-Host "`n[2/4] Buat $AppVM (manual)" -ForegroundColor Cyan
    $script:Step = "menunggu $AppVM dibuat"
    if (-not $app) {
        Write-Host @"

  Di HV-NODE-01: Failover Cluster Manager > Roles > Virtual Machines > New Virtual Machine > HV-NODE-01

    Name        : $AppVM
    Location    : $Csv   (centang Store the virtual machine in a different location)
    Generation  : 2
    Memory      : 256 MB, tanpa Dynamic Memory
    Connection  : SET-vSwitch
    Disk        : 4 GB
    Install     : bootable image file, $CsvIso

  Lalu klik kanan $AppVM > Settings > Security: hapus centang Enable Secure Boot. Terakhir, Start.

"@ -ForegroundColor Yellow
    }
    $deadline = (Get-Date).AddMinutes(60); $shown = ''
    while ($true) {
        $app = Get-AppVm
        $issue = @(if ($app) { Get-AppVmIssue $app })
        if ($app -and -not $issue -and ((Test-Installed $app) -or $app.State -eq 'Running')) { break }
        $msg = if (-not $app) { "menunggu $AppVM dibuat..." }
               elseif ($issue) { "$AppVM ada di $($app.Node), tetapi belum sesuai (matikan dulu jika menyala):`n      - " + ($issue -join "`n      - ") }
               else { "$AppVM sudah sesuai. Klik Start." }
        if ($msg -ne $shown) { Write-Step $msg; $shown = $msg }
        if ((Get-Date) -gt $deadline) { throw "$AppVM belum siap setelah 60 menit." }
        Start-Sleep 10
    }
    Write-Host "  $AppVM dibuat di $($app.Node): peran cluster, disk di CSV." -ForegroundColor Green

    # ============================================================= 3. ALPINE
    Write-Host "`n[3/4] Alpine di $AppVM" -ForegroundColor Cyan
    $script:Step = 'jaringan sementara'
    $ifA = 'vEthernet (vSW-SiteA)'
    if (-not (Get-NetIPAddress -InterfaceAlias $ifA -IPAddress $LaptopIP -ErrorAction SilentlyContinue)) {
        New-NetIPAddress -InterfaceAlias $ifA -IPAddress $LaptopIP -PrefixLength 24 | Out-Null
    }
    if (-not (Get-NetNat -Name $NatName -ErrorAction SilentlyContinue)) {
        New-NetNat -Name $NatName -InternalIPInterfaceAddressPrefix '10.10.10.0/24' | Out-Null
    }
    if (-not (Test-Installed $app)) {
        $script:Step = "instalasi Alpine di $AppVM"
        try {
            Start-LabFileServer
            Write-Host @"

  Di Failover Cluster Manager: klik kanan $AppVM > Connect. Login: root (tanpa password). Ketik 3 baris ini:

    ip link set eth0 up; ip addr add 10.10.10.100/24 dev eth0; ip route add default via 10.10.10.1
    echo nameserver 1.1.1.1 > /etc/resolv.conf
    wget -qO /tmp/i.sh http://${LaptopIP}:$FilePort/vm-app-01-install.sh && sh /tmp/i.sh

  Alpine terinstal ke disk, lalu $AppVM mati sendiri dan script ini melanjutkan otomatis.

"@ -ForegroundColor Yellow
            Write-Step "menunggu $AppVM mati setelah instalasi..."
            $deadline = (Get-Date).AddMinutes(30)
            do {
                if ((Get-Date) -gt $deadline) { throw "$AppVM belum mati setelah 30 menit. Lihat pesan di konsolnya." }
                Start-Sleep 5
                $app = Get-AppVm
            } while (-not $app -or $app.State -ne 'Off')
        } finally { Stop-LabFileServer }
        if ($app.DiskMB -le 64) { throw "$AppVM mati, tetapi disknya masih kosong. Klik Start, lalu jalankan script ini lagi dan ketik 3 baris itu." }
        $script:Step = "boot $AppVM dari disk"
        Write-Step 'lepas ISO, boot dari disk...'
        Invoke-VMAsDomainAdmin -VMName $app.Node -Body @'
Set-VMDvdDrive -VMName 'VM-APP-01' -Path $null
Set-VMFirmware -VMName 'VM-APP-01' -FirstBootDevice (Get-VMHardDiskDrive -VMName 'VM-APP-01')
Start-ClusterGroup -Name 'VM-APP-01' | Out-Null
'@
    } elseif ($app.State -ne 'Running') {
        $script:Step = "menyalakan $AppVM"
        Invoke-VMAsDomainAdmin -VMName $app.Node -Body "Start-ClusterGroup -Name '$AppVM' | Out-Null"
    }
    $script:Step = "halaman web $AppVM"
    Write-Step "boot pertama: memasang guest tools dan halaman web, menunggu $AppUrl ..."
    $deadline = (Get-Date).AddMinutes(15)
    while (-not (Test-AppWeb)) {
        if ((Get-Date) -gt $deadline) { throw "$AppUrl belum menjawab setelah 15 menit. Di konsol ${AppVM}: cat /var/log/firstboot.log" }
        Start-Sleep 10
    }
}

# ================================================================= 4. UJI
Write-Host "`n[4/4] Uji hasil" -ForegroundColor Cyan
$script:Step = 'uji hasil'
$app = Get-AppVm
$bad = @(if (-not $app) { "$AppVM tidak ditemukan di kedua node" } else { Get-AppVmIssue $app; if ($app.State -ne 'Running') { "state $($app.State)" } })
if ($bad) { Write-Host "  GAGAL: ${AppVM}: $($bad -join '; ')" -ForegroundColor Red }
else { Write-Host "  LULUS: $AppVM -> Running di $($app.Node), peran cluster, disk di CSV" -ForegroundColor Green }
if (-not (Test-AppWeb)) { $bad += "$AppUrl tidak menjawab"; Write-Host "  GAGAL: $AppUrl tidak menjawab" -ForegroundColor Red }
else { Write-Host "  LULUS: $AppUrl" -ForegroundColor Green }
if ($bad) { throw ($bad -join '; ') }

if (Get-NetNat -Name $NatName -ErrorAction SilentlyContinue) {
    Remove-NetNat -Name $NatName -Confirm:$false
    Write-Step "NAT $NatName dihapus: lab kembali offline."
}
Write-Host "`n$AppVM hidup. Selanjutnya manual: Hyper-V Replica, lalu periksa dengan Test-Replica.ps1." -ForegroundColor Green
