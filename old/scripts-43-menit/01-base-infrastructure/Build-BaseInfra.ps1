#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Membangun infrastruktur dasar lab dalam satu langkah: Golden Image, dua virtual switch, 7 VM, router
    RTR-01, IP setiap server, serta Hyper-V + SET di ketiga host nested. Berhenti sebelum Active Directory.

.DESCRIPTION
    Jalankan di laptop, dari folder media yang sudah disiapkan Prepare-Media.ps1. VM Windows dikonfigurasi
    dari laptop lewat PowerShell Direct: tidak perlu login atau menyalin script ke dalam VM.
    Satu-satunya yang diketik di dalam VM adalah 3 baris di konsol RTR-01; script menampilkannya.

    Urutan kerja:
      0. PEMERIKSAAN. Hyper-V, media, ruang disk, NAT, serta switch dan VM lab yang sudah ada. Jika ada
         yang tidak sesuai, script menampilkan SEMUA masalah beserta cara memperbaikinya, lalu berhenti
         tanpa mengubah apa pun. VM/switch yang sudah ada tidak pernah ditimpa atau dihapus.
         Setelah lulus, script meminta password lab satu kali (Administrator di semua VM Windows).
      1. Golden Image (40 GB) langsung dari ISO Windows. Image ini belum pernah boot, jadi tidak perlu
         sysprep: setiap VM menjalankan specialize + OOBE sendiri. File ditandai read-only.
      2. Switch Internal vSW-SiteA dan vSW-SiteB (tanpa VLAN).
      3. 7 VM sesuai tabel $vms. VM Windows memakai differencing disk dan unattend.xml (nama komputer,
         zona waktu, password); RTR-01 memakai disk kosong 4 GB + ISO Alpine.
      4. RTR-01 diinstal ke disk sebagai router (rtr-01-install.sh di folder ini). Alpine mengunduh paket
         lewat laptop: laptop diberi IP 10.10.10.254 dan NAT 'LabTempNat'.
      5. VM Windows dinyalakan; unattend.xml (berisi password) dihapus; IP, gateway, dan DNS dipasang.
      6. HV-NODE-01/02 dan HV-DRC-01: role Hyper-V, SET-vSwitch dari Uplink-1 + Uplink-2, lalu IP.
      7. Wallpaper (Site A biru, Site B oranye, SCVMM-01 hijau) dan uji koneksi antar situs.

    Sudah ada dan sesuai = dilewati, jadi script aman dijalankan ulang (pakai password yang sama).

    Kenapa pengaturan host Hyper-V seperti itu:
      - Nested virtualization: agar VM ini bisa menjalankan VM lagi. Hanya bisa lewat PowerShell
        (Set-VMProcessor -ExposeVirtualizationExtensions), dan VM harus mati.
      - MAC spoofing: VM di dalam host punya MAC sendiri; tanpa ini paketnya dibuang switch laptop.
      - RAM static: RAM VM yang menjalankan Hyper-V tidak bisa berubah selama VM menyala.
      - Device naming: nama Uplink-1/Uplink-2 terbaca dari dalam VM (dipakai saat membuat SET).

    VM contoh di video (Demo-Windows, Demo-Alpine, vSW-Demo) tidak disentuh script ini.

.EXAMPLE
    # PowerShell sebagai Administrator
    Set-ExecutionPolicy -Scope Process Bypass -Force
    cd C:\ISO                                          # folder media
    & 'C:\hands-on-hyper-v\scripts\01-base-infrastructure\Build-BaseInfra.ps1'

.EXAMPLE
    # Laptop 64 GB: SCVMM-01 boleh memakai hingga 16 GB; VM disimpan di drive lain
    & '...\Build-BaseInfra.ps1' -SCVMMMaxRam 16GB -LabPath D:\HyperV-Lab

.NOTES
    Jalankan di : laptop (L0), PowerShell sebagai Administrator, dari folder media; internet aktif
    Sebelumnya  : scripts/00-preparation/Prepare-Media.ps1
    Sesudahnya  : Active Directory: manual di DC-01 dan DC-02, lalu scripts/02-active-directory/Join-Domain.ps1
    Pemulihan   : script berhenti di tengah? Perbaiki penyebabnya, lalu jalankan lagi.
    NAT 'LabTempNat' dibiarkan aktif: VM-APP-01 nanti mengunduh paket lewat jalur yang sama.
    Hanya untuk lab. Pakai password khusus lab, bukan password asli.
#>
param(
    [string]$MediaPath = (Get-Location).Path,   # folder media; default: folder saat ini (cd)
    [string]$LabPath = 'C:\HyperV-Lab',         # tempat VM & disk
    # RAM maksimum SCVMM-01 (dynamic, mulai 4 GB). 8 GB untuk laptop 32 GB; sampai 16 GB untuk laptop 64 GB.
    [ValidateRange(8589934592, 17179869184)] [long]$SCVMMMaxRam = 8GB
)

$ErrorActionPreference = 'Stop'
$GoldenVhdPath = Join-Path $LabPath 'Golden\WS2025-Golden.vhdx'
$TimeZone      = 'SE Asia Standard Time'        # WIB (UTC+07:00)
$LaptopIP      = '10.10.10.254'
$FilePort      = 8080
$NatName       = 'LabTempNat'
$FwRule        = 'Lab temp HTTP 8080'
$script:Step = 'pemeriksaan'
$script:CurrentVM = $null

trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    if ($script:CurrentVM) {
        Write-Host "        VM $script:CurrentVM mungkin baru dibuat sebagian: hapus VM itu di Hyper-V Manager." -ForegroundColor Yellow
    }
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

# ---------------------------------------------------------------- rencana VM (satu baris = satu VM)
# RamMode: Static | Dynamic. Data disk & OsDiskSize dalam byte.
$vms = @(
    @{ Name='RTR-01';     Os='Alpine';  Cpu=1; Ram=256MB; RamMode='Static';  Nics=@(@{Name='SiteA';    Switch='vSW-SiteA'}, @{Name='SiteB';    Switch='vSW-SiteB'}) }
    @{ Name='DC-01';      Os='Windows'; Cpu=2; Ram=2GB;   RamMode='Dynamic'; Nics=@(@{Name='SiteA';    Switch='vSW-SiteA'}); DataDisks=@(@{Name='iSCSI'; Size=60GB}) }
    @{ Name='HV-NODE-01'; Os='Windows'; Cpu=4; Ram=3GB;   RamMode='Static';  Nics=@(@{Name='Uplink-1'; Switch='vSW-SiteA'}, @{Name='Uplink-2'; Switch='vSW-SiteA'}); Nested=$true }
    @{ Name='HV-NODE-02'; Os='Windows'; Cpu=4; Ram=3GB;   RamMode='Static';  Nics=@(@{Name='Uplink-1'; Switch='vSW-SiteA'}, @{Name='Uplink-2'; Switch='vSW-SiteA'}); Nested=$true }
    @{ Name='DC-02';      Os='Windows'; Cpu=1; Ram=2GB;   RamMode='Dynamic'; Nics=@(@{Name='SiteB';    Switch='vSW-SiteB'}) }
    @{ Name='HV-DRC-01';  Os='Windows'; Cpu=4; Ram=3GB;   RamMode='Static';  Nics=@(@{Name='Uplink-1'; Switch='vSW-SiteB'}, @{Name='Uplink-2'; Switch='vSW-SiteB'}); Nested=$true; DataDisks=@(@{Name='Replica'; Size=40GB}) }
    @{ Name='SCVMM-01';   Os='Windows'; Cpu=4; Ram=4GB;   RamMode='Dynamic'; MaxRam=$SCVMMMaxRam; Nics=@(@{Name='SiteB'; Switch='vSW-SiteB'}); OsDiskSize=60GB }
)
$switches = 'vSW-SiteA', 'vSW-SiteB'

# IP sebelum domain ada. DC-01 menunjuk dirinya sendiri; DC-02 menunjuk DC-01 agar bisa menemukan domain.
$ipPlan = @(
    @{ Name='DC-01';      IP='10.10.10.10'; GW='10.10.10.1'; Dns=@('127.0.0.1');                  Peer='10.20.20.10'; Color='Biru' }
    @{ Name='HV-NODE-01'; IP='10.10.10.21'; GW='10.10.10.1'; Dns=@('10.10.10.10', '10.20.20.10'); Peer='10.20.20.10'; Color='Biru';   HvHost=$true }
    @{ Name='HV-NODE-02'; IP='10.10.10.22'; GW='10.10.10.1'; Dns=@('10.10.10.10', '10.20.20.10'); Peer='10.20.20.10'; Color='Biru';   HvHost=$true }
    @{ Name='DC-02';      IP='10.20.20.10'; GW='10.20.20.1'; Dns=@('10.10.10.10');                Peer='10.10.10.10'; Color='Oranye' }
    @{ Name='HV-DRC-01';  IP='10.20.20.21'; GW='10.20.20.1'; Dns=@('10.20.20.10', '10.10.10.10'); Peer='10.10.10.10'; Color='Oranye'; HvHost=$true }
    @{ Name='SCVMM-01';   IP='10.20.20.40'; GW='10.20.20.1'; Dns=@('10.20.20.10', '10.10.10.10'); Peer='10.10.10.10'; Color='Hijau' }
)
$colors = @{ Biru = @(31, 95, 168); Oranye = @(194, 87, 12); Hijau = @(46, 125, 50) }   # R, G, B

# ---------------------------------------------------------------- media
function Find-AlpineIso([string]$dir) {
    $isos = @(Get-ChildItem -Path $dir -Filter 'alpine-virt-*-x86_64.iso' -File -ErrorAction SilentlyContinue)
    if (-not $isos) { return $null }
    $isos | Sort-Object -Descending -Property {
        $v = $_.Name -replace '^alpine-virt-([0-9.]+)-x86_64\.iso$', '$1'
        try { [version]$v } catch { [version]'0.0' }
    } | Select-Object -First 1 -ExpandProperty FullName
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
    throw "$VMName belum siap setelah $TimeoutMin menit. Lihat layarnya: Hyper-V Manager > $VMName > Connect. Masih menyiapkan Windows: tunggu, lalu jalankan script ini lagi. Sudah di layar login: password berbeda dengan saat VM dibuat. (Pesan terakhir: $last)"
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

# ---------------------------------------------------------------- server file kecil untuk RTR-01
# Alpine mengambil rtr-01-install.sh dari folder ini (dikirim dengan akhir baris LF).
$script:FileServer = $null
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
            [void]$wc.DownloadString("http://${LaptopIP}:$FilePort/rtr-01-install.sh"); return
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
    [pscustomobject]@{
        Name     = $env:COMPUTERNAME
        Leftover = Test-Path $file
        Domain   = [bool](Get-CimInstance Win32_ComputerSystem).PartOfDomain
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

# Wallpaper polos. Dipasang saat setiap login (HKLM Run), jadi berlaku juga untuk akun domain nanti.
$WallpaperBlock = {
    param([int]$r, [int]$g, [int]$b)
    $ErrorActionPreference = 'Stop'
    $dir = "$env:SystemRoot\LabWallpaper"
    New-Item $dir -ItemType Directory -Force | Out-Null
    # BMP 16x16, 24-bit: header 54 byte + 16 baris x 48 byte (urutan warna B, G, R).
    $bmp = [byte[]]::new(54 + 768)
    $bmp[0] = 0x42; $bmp[1] = 0x4D
    [BitConverter]::GetBytes([int]$bmp.Length).CopyTo($bmp, 2)
    $bmp[10] = 54; $bmp[14] = 40; $bmp[18] = 16; $bmp[22] = 16; $bmp[26] = 1; $bmp[28] = 24
    [BitConverter]::GetBytes([int]768).CopyTo($bmp, 34)
    for ($i = 54; $i -lt $bmp.Length; $i += 3) { $bmp[$i] = $b; $bmp[$i + 1] = $g; $bmp[$i + 2] = $r }
    [IO.File]::WriteAllBytes("$dir\wallpaper.bmp", $bmp)
    Set-Content "$dir\Set-Wallpaper.ps1" -Encoding UTF8 -Value @"
Set-ItemProperty 'HKCU:\Control Panel\Desktop' WallpaperStyle '2'
Set-ItemProperty 'HKCU:\Control Panel\Desktop' TileWallpaper '0'
Set-ItemProperty 'HKCU:\Control Panel\Colors' Background '$r $g $b'
Add-Type -Namespace Lab -Name Desktop -MemberDefinition '[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern bool SystemParametersInfo(uint a, uint b, string c, uint d);'
[void][Lab.Desktop]::SystemParametersInfo(20, 0, '$dir\wallpaper.bmp', 3)
"@
    Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' LabWallpaper `
        "powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$dir\Set-Wallpaper.ps1`""
}

# ================================================================= 0. PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan

# Hyper-V harus aktif sebelum pemeriksaan lain bisa berjalan.
$vmms = Get-Service -Name vmms -ErrorAction SilentlyContinue
if (-not (Get-Module -ListAvailable -Name Hyper-V) -or -not $vmms -or $vmms.Status -ne 'Running') {
    Add-Problem 'Hyper-V di laptop' 'tidak aktif' 'aktif (layanan vmms berjalan)' `
        ("Turn Windows features on or off > centang Hyper-V > restart, atau (PowerShell Admin): " +
         "Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All")
    Stop-IfProblems
}

# --- media
if (-not (Test-Path $MediaPath -PathType Container)) {
    Add-Problem 'Folder media' $MediaPath 'folder yang berisi unduhan' 'cd ke folder media, atau beri -MediaPath <folder>'
    Stop-IfProblems
}
$MediaPath = (Resolve-Path $MediaPath).ProviderPath
Write-Step "folder media: $MediaPath"

# ISO Alpine hanya dibutuhkan selama RTR-01 belum terinstal (setelah instalasi, ISO dilepas).
$rtr = Get-VM -Name 'RTR-01' -ErrorAction SilentlyContinue
$needAlpine = -not $rtr -or [bool](Get-VMDvdDrive -VMName 'RTR-01' | Where-Object Path)
$AlpineIso = Find-AlpineIso $MediaPath
if ($needAlpine) {
    if ($AlpineIso) { Write-Step "Alpine : $(Split-Path $AlpineIso -Leaf)" }
    else { Add-Problem 'ISO Alpine' 'tidak ada' 'alpine-virt-<versi>-x86_64.iso' 'jalankan Prepare-Media.ps1 dari folder ini' }
    if (-not (Test-Path "$PSScriptRoot\rtr-01-install.sh")) {
        Add-Problem 'rtr-01-install.sh' 'tidak ada' "ada di $PSScriptRoot" 'unduh ulang repo secara lengkap (jangan menyalin satu file saja)'
    }
}

$needGolden = -not (Test-Path $GoldenVhdPath -PathType Leaf)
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
            'ISO Windows Server 2025 Evaluation (berisi Standard Desktop Experience)' 'jalankan Prepare-Media.ps1 dari folder ini'
    }
} else { Write-Step "Golden Image sudah ada: $GoldenVhdPath" }

# --- NAT: Windows hanya mendukung satu NetNat
$otherNat = @(Get-NetNat -ErrorAction SilentlyContinue | Where-Object Name -ne $NatName)
if ($otherNat) {
    Add-Problem 'NAT di laptop' ($otherNat.Name -join ', ') "tidak ada NAT lain (Windows hanya mendukung satu)" `
        ("catat dulu: Get-NetNat | Format-List Name, InternalIPInterfaceAddressPrefix; lalu hapus: " +
         (($otherNat | ForEach-Object { "Remove-NetNat -Name '$($_.Name)'" }) -join '; '))
}

# --- ruang disk: build baru butuh ~45-65 GB; minta 80 GB kosong.
$root = [System.IO.Path]::GetPathRoot($LabPath)
$psd  = if ($root) { Get-PSDrive -Name $root.TrimEnd(':\') -ErrorAction SilentlyContinue }
if (-not $psd) {
    Add-Problem 'Drive untuk -LabPath' $LabPath 'drive yang ada di laptop (mis. C:\HyperV-Lab)' 'beri -LabPath di drive yang ada'
} else {
    $freeGB = [math]::Round($psd.Free / 1GB)
    if ($needGolden -and $freeGB -lt 80) {
        Add-Problem "Ruang kosong di $root" "$freeGB GB" 'min. 80 GB' 'kosongkan drive ini, atau pakai drive lain dengan -LabPath D:\HyperV-Lab'
    } elseif ($freeGB -lt 20) {
        Write-Warning "Ruang kosong di ${root}: hanya $freeGB GB. Differencing disk akan membesar saat VM dipakai."
    }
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

Stop-IfProblems
Write-Host '  Semua pemeriksaan lulus.' -ForegroundColor Green


# --- password lab: satu untuk semua VM Windows
Write-Host ''
while ($true) {
    $sec = Read-Host -AsSecureString 'Password lab (min. 8 karakter; 3 dari: huruf besar, huruf kecil, angka, simbol)'
    $Pw  = [Net.NetworkCredential]::new('', $sec).Password
    $kinds = @('[A-Z]', '[a-z]', '[0-9]', '[^A-Za-z0-9]' | Where-Object { $Pw -cmatch $_ }).Count
    if ($Pw.Length -lt 8 -or $kinds -lt 3) { Write-Host '  Terlalu lemah: Windows Server akan menolaknya.' -ForegroundColor Yellow; continue }
    # Setup SCVMM nanti menerima password lewat baris perintah.
    if ($Pw -match '"') { Write-Host '  Jangan pakai tanda kutip ganda (").' -ForegroundColor Yellow; continue }
    break
}
$LocalCred = [pscredential]::new('.\Administrator', $sec)

# ================================================================= 1. GOLDEN IMAGE
$script:Step = 'Golden Image'
Write-Host "`n[1/7] Golden Image" -ForegroundColor Cyan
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

# ================================================================= 2. SWITCH
$script:Step = 'virtual switch'
Write-Host "`n[2/7] Virtual switch" -ForegroundColor Cyan
foreach ($name in $switches) {
    if (Get-VMSwitch -Name $name -ErrorAction SilentlyContinue) { Write-Step "$name sudah ada dan sesuai, dilewati."; continue }
    New-VMSwitch -Name $name -SwitchType Internal | Out-Null
    Write-Host "  $name dibuat (Internal)." -ForegroundColor Green
}

# ================================================================= 3. VM
$script:Step = 'membuat VM'
Write-Host "`n[3/7] VM lab" -ForegroundColor Cyan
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

    $script:CurrentVM = $name
    New-VM -Name $name -Generation 2 -MemoryStartupBytes $vm.Ram -VHDPath $osDisk -Path $LabPath | Out-Null
    # New-VM selalu membuat satu adapter jaringan; dihapus karena adapter bernama ditambahkan di bawah.
    Get-VMNetworkAdapter -VMName $name | Remove-VMNetworkAdapter
    Set-VMProcessor -VMName $name -Count $vm.Cpu
    # Laptop dimatikan: VM ikut di-shut down, bukan disimpan (saved state tidak dianjurkan untuk domain controller).
    # Laptop menyala lagi: VM tidak menyala sendiri, karena urutannya penting (lihat docs/membangun-lab.md).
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
    $script:CurrentVM = $null
}

# ================================================================= 4. RTR-01
$script:Step = 'RTR-01'
Write-Host "`n[4/7] Router RTR-01" -ForegroundColor Cyan
$ifA = 'vEthernet (vSW-SiteA)'
if (-not (Get-NetIPAddress -InterfaceAlias $ifA -IPAddress $LaptopIP -ErrorAction SilentlyContinue)) {
    New-NetIPAddress -InterfaceAlias $ifA -IPAddress $LaptopIP -PrefixLength 24 | Out-Null
}
if (-not (Get-NetNat -Name $NatName -ErrorAction SilentlyContinue)) {
    New-NetNat -Name $NatName -InternalIPInterfaceAddressPrefix '10.10.10.0/24' | Out-Null
}
Write-Step "laptop: $LaptopIP di $ifA + NAT $NatName"

$rtrDvd = Get-VMDvdDrive -VMName 'RTR-01' | Where-Object Path | Select-Object -First 1
if ($rtrDvd) {
    # ISO masih terpasang = instalasi belum selesai, jadi aman diulang dari awal (disk dihapus saat instalasi).
    if ("$((Get-VM -Name 'RTR-01').State)" -ne 'Off') { Stop-VM -Name 'RTR-01' -TurnOff -Force }
    try {
        Start-LabFileServer
        Start-VM -Name 'RTR-01'
        $mac = (Get-VMNetworkAdapter -VMName 'RTR-01' -Name 'SiteA').MacAddress -replace '(..)(?!$)', '$1:'
        Write-Host @"

  Buka konsol RTR-01 (Hyper-V Manager > RTR-01 > Connect). Login: root (tanpa password). Ketik 3 baris ini:

    ip link set eth0 up; ip addr add 10.10.10.1/24 dev eth0; ip route add default via $LaptopIP
    echo nameserver 1.1.1.1 > /etc/resolv.conf
    wget -qO /tmp/i.sh http://${LaptopIP}:$FilePort/rtr-01-install.sh && sh /tmp/i.sh

  Cek dulu dengan 'ip link': eth0 harus punya MAC $($mac.ToLower()). Jika itu eth1, ganti eth0 dengan eth1
  di baris pertama. Alpine terinstal ke disk, lalu RTR-01 mati sendiri dan script ini melanjutkan otomatis.

"@ -ForegroundColor Yellow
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

# ================================================================= 5. WINDOWS: NYALA + IP
$script:Step = 'menyalakan VM Windows'
Write-Host "`n[5/7] VM Windows: boot pertama + IP" -ForegroundColor Cyan
foreach ($p in $ipPlan) { if ("$((Get-VM -Name $p.Name).State)" -ne 'Running') { Start-VM -Name $p.Name } }
$todo = @()   # VM yang belum masuk domain; setelah masuk domain, IP/DNS bukan urusan script ini lagi
foreach ($p in $ipPlan) {
    $n = $p.Name; $script:Step = "boot pertama $n"
    Wait-VMReady -VMName $n -Cred $LocalCred
    $s = Invoke-VM $n $LocalCred $FinishSetupBlock
    if ($s.Name -ne $n) { throw "nama komputer di dalam VM adalah $($s.Name), bukan $n. VM ini tidak dibuat oleh script ini: hapus VM dan disknya, lalu jalankan lagi." }
    if ($s.Leftover) { Write-Warning "${n}: C:\Windows\Panther\unattend.xml (berisi password) belum terhapus. Jalankan script ini lagi setelah selesai." }
    if ($s.Domain) { Write-Step "$n sudah masuk domain, tidak diubah."; continue }
    $todo += $p
    if (-not $p.HvHost) {
        $script:Step = "IP $n"
        Invoke-VM $n $LocalCred $SetIpBlock -ArgumentList $p.IP, $p.GW, $p.Dns, $null
        Write-Host "  ${n}: $($p.IP)" -ForegroundColor Green
    }
}

# ================================================================= 6. HOST HYPER-V + SET
Write-Host "`n[6/7] Host Hyper-V nested: role Hyper-V, SET-vSwitch, IP" -ForegroundColor Cyan
$hvTodo = @($todo | Where-Object { $_.HvHost })
$restarted = $false
foreach ($p in $hvTodo) {
    $n = $p.Name; $script:Step = "role Hyper-V $n"
    Write-Step "${n}: nama NIC + role Hyper-V"
    $restart = Invoke-VM $n $LocalCred {
        $ErrorActionPreference = 'Stop'
        foreach ($a in Get-NetAdapter -Physical) {
            $hv = (Get-NetAdapterAdvancedProperty -Name $a.Name -DisplayName 'Hyper-V Network Adapter Name' -ErrorAction SilentlyContinue).DisplayValue
            if ($hv -and $a.Name -ne $hv) { Rename-NetAdapter -Name $a.Name -NewName $hv }
        }
        if (@(Get-NetAdapter -Name 'Uplink-1', 'Uplink-2' -ErrorAction SilentlyContinue).Count -ne 2) { throw 'Uplink-1/Uplink-2 tidak ditemukan.' }
        Install-WindowsFeature Hyper-V -IncludeManagementTools | Out-Null
        (Get-Service vmms -ErrorAction SilentlyContinue).Status -ne 'Running'
    }
    if ($restart) {
        Write-Step "restart $n"
        try { Invoke-VM $n $LocalCred { Restart-Computer -Force } } catch {}   # sesi terputus karena restart: normal
        $restarted = $true
    }
}
if ($restarted) { Start-Sleep 45 }
foreach ($p in $hvTodo) {
    $n = $p.Name; $script:Step = "Hyper-V siap di $n"
    Wait-VMReady -VMName $n -Cred $LocalCred
    # Role Hyper-V bisa restart dua kali. Siap = vmms berjalan DAN WMI Hyper-V menjawab (dipakai New-VMSwitch).
    $ready = $false
    for ($i = 0; $i -lt 30 -and -not $ready; $i++) {
        try {
            $ready = Invoke-VM $n $LocalCred {
                if ((Get-Service vmms -ErrorAction SilentlyContinue).Status -ne 'Running') { return $false }
                try { Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemManagementService -ErrorAction Stop | Out-Null; $true }
                catch { $false }
            }
        } catch {}
        if (-not $ready) { Start-Sleep 20 }
    }
    if (-not $ready) { throw "Hyper-V di $n belum siap (vmms/WMI) setelah 10 menit." }

    $script:Step = "SET $n"
    Invoke-VM $n $LocalCred {
        $ErrorActionPreference = 'Stop'
        if (-not (Get-VMSwitch -Name 'SET-vSwitch' -ErrorAction SilentlyContinue)) {
            New-VMSwitch -Name 'SET-vSwitch' -NetAdapterName 'Uplink-1', 'Uplink-2' -EnableEmbeddedTeaming $true -AllowManagementOS $true | Out-Null
        }
        Set-VMSwitchTeam -Name 'SET-vSwitch' -LoadBalancingAlgorithm Dynamic
        Start-Sleep 10
    }
    Invoke-VM $n $LocalCred $SetIpBlock -ArgumentList $p.IP, $p.GW, $p.Dns, 'vEthernet (SET-vSwitch)'
    Write-Host "  ${n}: SET-vSwitch (Uplink-1 + Uplink-2), $($p.IP)" -ForegroundColor Green
}

# ================================================================= 7. WALLPAPER + UJI KONEKSI
Write-Host "`n[7/7] Wallpaper + uji koneksi" -ForegroundColor Cyan
$failed = @()
foreach ($p in $todo) {
    $n = $p.Name; $script:Step = "wallpaper $n"
    Invoke-VM $n $LocalCred $WallpaperBlock -ArgumentList $colors[$p.Color]
}
foreach ($p in $todo) {
    $n = $p.Name; $script:Step = "uji koneksi $n"
    $bad = @(Invoke-VM $n $LocalCred {
        param([string[]]$targets)
        foreach ($t in $targets) {
            $ok = $false
            for ($i = 0; $i -lt 12 -and -not $ok; $i++) { $ok = Test-Connection $t -Count 1 -Quiet -ErrorAction SilentlyContinue; if (-not $ok) { Start-Sleep 5 } }
            if (-not $ok) { $t }
        }
    } -ArgumentList (, @($p.GW, $p.Peer)))
    if ($bad) { $failed += "$n -> $($bad -join ', ')"; Write-Host "  GAGAL: $n tidak bisa ping $($bad -join ', ')" -ForegroundColor Red }
    else { Write-Host "  LULUS: $n -> gateway $($p.GW), situs seberang $($p.Peer)" -ForegroundColor Green }
}
if ($failed) { $script:Step = 'uji koneksi'; throw "koneksi belum lengkap: $($failed -join '; ')" }

# ---------------------------------------------------------------- ringkasan
Get-VM -Name $vms.Name | Format-Table Name, State, ProcessorCount,
    @{n='RAM (MB)'; e={ $_.MemoryStartup / 1MB }}, DynamicMemoryEnabled,
    @{n='Nested'; e={ (Get-VMProcessor -VMName $_.Name).ExposeVirtualizationExtensions }}
Write-Host 'Infrastruktur dasar siap. Selanjutnya: Active Directory (forest vdc.lab di DC-01).' -ForegroundColor Green
