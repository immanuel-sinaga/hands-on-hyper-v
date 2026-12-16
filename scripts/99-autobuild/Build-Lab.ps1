#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Uji cepat: membangun seluruh lab dari laptop (L0) secara otomatis lewat PowerShell Direct.

.DESCRIPTION
    Satu skrip, dijalankan di laptop. Semua VM Windows dikonfigurasi lewat PowerShell Direct
    (tanpa login manual). Hanya dua bagian Alpine yang butuh mengetik beberapa baris di konsol:
    RTR-01 (3 baris) dan VM-APP-01 (3 baris). Skrip berhenti dan menampilkan baris itu.

    Fase:
      1  Golden Image (langsung dari ISO, tanpa instal manual), switch, 7 VM, unattend.xml
      2  NAT sementara di laptop + server file kecil, RTR-01 (ketik 3 baris)
      3  DC-01: forest vdc.lab
      4  Sites, svc-vmm + svc-vmmhost, VMMDKM; DC-02 jadi DC kedua
      5  HV-NODE-01/02, HV-DRC-01: role Hyper-V, SET, join domain; SCVMM-01: join domain
      6  iSCSI Target (DC-01) + initiator (kedua node)
      7  Cluster CLU-SITEA + witness + CSV
      8  VM-APP-01 di cluster (ketik 3 baris di konsolnya)
      9  Replica Broker, Replica Server, replikasi VM-APP-01, IP failover
     10  Bersihkan NAT/server file sementara, ringkasan

    SCVMM (SQL + VMM) TIDAK diinstal: tidak dibutuhkan untuk uji chaos. SCVMM-01 hanya join domain.

    Jika gagal di tengah, perbaiki penyebabnya lalu lanjutkan dengan -StartPhase <nomor fase>.

.EXAMPLE
    .\Build-Lab.ps1 -WindowsIsoPath C:\ISO\WS2025.iso -AlpineIsoPath C:\ISO\alpine-virt-x86_64.iso
.EXAMPLE
    .\Build-Lab.ps1 -WindowsIsoPath C:\ISO\WS2025.iso -AlpineIsoPath C:\ISO\alpine-virt-x86_64.iso -StartPhase 6
.NOTES
    Hanya untuk lab. Satu password dipakai untuk semua akun (Administrator lokal, VDC\Administrator,
    DSRM, VDC\svc-vmm, VDC\svc-vmmhost). Password diminta saat skrip berjalan dan disimpan di file sementara di dalam VM
    hanya selama tugas terjadwal berjalan.
#>
param(
    [Parameter(Mandatory)] [string]$WindowsIsoPath,
    [Parameter(Mandatory)] [string]$AlpineIsoPath,
    [string]$LabPath = 'C:\HyperV-Lab',
    [int]$StartPhase = 1,
    [string]$TimeZone = 'SE Asia Standard Time'   # WIB (UTC+07:00 Bangkok, Hanoi, Jakarta)
)

$ErrorActionPreference = 'Stop'
$ScriptsRoot = Split-Path $PSScriptRoot -Parent           # ...\scripts
$GoldenVhd   = Join-Path $LabPath 'Golden\WS2025-Golden.vhdx'
$LaptopIP    = '10.10.10.254'
$FilePort    = 8080

# ---------------------------------------------------------------- password & kredensial
$sec = Read-Host -AsSecureString 'Password lab (min. 8 karakter, huruf besar+kecil+angka; dipakai untuk SEMUA akun)'
$Pw  = [Net.NetworkCredential]::new('', $sec).Password
# Aturan default domain baru: min. 7 karakter dan 3 dari 4 jenis (besar, kecil, angka, simbol). Dipakai 8.
$kinds = @('[A-Z]', '[a-z]', '[0-9]', '[^A-Za-z0-9]' | Where-Object { $Pw -cmatch $_ }).Count
if ($Pw.Length -lt 8 -or $kinds -lt 3) { throw 'Password minimal 8 karakter dengan 3 dari: huruf besar, huruf kecil, angka, simbol.' }

# ---------------------------------------------------------------- pemeriksaan awal
foreach ($f in $WindowsIsoPath, $AlpineIsoPath) { if (-not (Test-Path $f)) { throw "File tidak ditemukan: $f" } }
if ($StartPhase -le 2) {
    $otherNat = Get-NetNat -ErrorAction SilentlyContinue | Where-Object Name -ne 'LabTempNat'
    if ($otherNat) { throw "Sudah ada NAT lain di laptop ($($otherNat.Name -join ', ')). Windows hanya mendukung satu; hapus dulu atau beri tahu saya." }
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
    param([string]$VMName, [pscredential]$Cred, [int]$TimeoutMin = 30)
    $deadline = (Get-Date).AddMinutes($TimeoutMin)
    Write-Step "menunggu $VMName siap (PowerShell Direct, $($Cred.UserName))..."
    $tries = 0
    while ((Get-Date) -lt $deadline) {
        try {
            Invoke-Command -VMName $VMName -Credential $Cred -ScriptBlock { $env:COMPUTERNAME } -ErrorAction Stop | Out-Null
            return
        } catch {
            # Error yang sama terus-menerus (mis. "credential is invalid" padahal VM sudah lama hidup) = cek password.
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

# Menjalankan skrip di dalam VM sebagai VDC\Administrator lewat tugas terjadwal (token logon penuh),
# untuk perintah yang perlu menghubungi server lain (cluster, replikasi). Menghindari masalah "double hop".
function Invoke-VMAsDomainAdmin {
    param([string]$VMName, [string]$Body, [int]$TimeoutMin = 45)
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
        Remove-Item $ps -Force
        if (Test-Path $log) { Get-Content $log; Remove-Item $log -Force }
        if ($res -ne 0) { throw "Tugas gagal (kode $res). Lihat output di atas." }
    }
    Invoke-VM -VMName $VMName -Cred $DomainCred -ScriptBlock $sb -ArgumentList $Body, $Pw, $TimeoutMin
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

# ================================================================= FASE 1
if ($StartPhase -le 1) {
    Write-Phase 1 'Golden Image, switch, VM'
    if (-not (Test-Path $GoldenVhd)) {
        Write-Step 'membuat Golden Image langsung dari ISO (Expand-WindowsImage)...'
        New-Item (Split-Path $GoldenVhd) -ItemType Directory -Force | Out-Null
        # Dibangun dengan nama sementara; baru diganti ke nama akhir jika semua langkah berhasil.
        $buildVhd = "$GoldenVhd.building.vhdx"
        if (Test-Path $buildVhd) { Dismount-VHD -Path $buildVhd -ErrorAction SilentlyContinue; Remove-Item $buildVhd -Force }
        $iso = Mount-DiskImage -ImagePath $WindowsIsoPath -PassThru
        try {
            $isoDrive = ($iso | Get-Volume).DriveLetter
            $wim = Get-ChildItem "${isoDrive}:\sources\install.*" | Where-Object Extension -in '.wim', '.esd' | Select-Object -First 1
            $img = Get-WindowsImage -ImagePath $wim.FullName | Where-Object ImageName -like '*Standard*Desktop*' | Select-Object -First 1
            if (-not $img) { throw 'Edisi "Standard (Desktop Experience)" tidak ditemukan di ISO.' }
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
            Dismount-DiskImage -ImagePath $WindowsIsoPath | Out-Null
        }
        Rename-Item -Path $buildVhd -NewName (Split-Path $GoldenVhd -Leaf)
        & "$ScriptsRoot\00-host\00-Prepare-GoldenImage.ps1" -GoldenVhdPath $GoldenVhd
    } else { Write-Step 'Golden Image sudah ada, dilewati.' }

    & "$ScriptsRoot\00-host\01-New-LabSwitches.ps1"
    & "$ScriptsRoot\00-host\02-New-LabVMs.ps1" -GoldenVhdPath $GoldenVhd -AlpineIsoPath $AlpineIsoPath -LabPath $LabPath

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
    Start-VM -Name 'RTR-01'
    $mac = (Get-VMNetworkAdapter -VMName 'RTR-01' -Name 'SiteA').MacAddress -replace '(..)(?!$)', '$1:'
    Write-Host @"

  Buka konsol RTR-01 (vmconnect localhost RTR-01). Login: root (tanpa password). Ketik 3 baris ini:

    ip link set eth0 up; ip addr add 10.10.10.1/24 dev eth0
    ip link set eth1 up; ip addr add 10.20.20.1/24 dev eth1
    ip route add default via $LaptopIP; sysctl -w net.ipv4.ip_forward=1

  Cek dulu dengan 'ip link': eth0 harus punya MAC $($mac.ToLower()). Jika itu eth1, tukar eth0/eth1 di atas.
  (RTR-01 berjalan dari ISO: jangan restart RTR-01 selama uji ini, atau ketik ulang 3 baris di atas.)
"@ -ForegroundColor Yellow
    do {
        Read-Host '  Tekan Enter setelah selesai'
        $ok = Test-Connection 10.10.10.1 -Count 2 -Quiet
        if (-not $ok) { Write-Warning 'Laptop belum bisa ping 10.10.10.1. Cek baris di atas.' }
    } until ($ok)
}

# ================================================================= FASE 3
if ($StartPhase -le 3) {
    Write-Phase 3 'DC-01: forest vdc.lab'
    Start-VM -Name 'DC-01'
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
    Wait-VMReady -VMName 'DC-01' -Cred $DomainCred
    Write-Step 'menunggu layanan AD siap...'
    Invoke-VM 'DC-01' $DomainCred { for ($i = 0; $i -lt 60; $i++) { try { Get-ADDomain | Out-Null; return } catch { Start-Sleep 10 } }; throw 'AD belum siap.' }
}

# ================================================================= FASE 4
if ($StartPhase -le 4) {
    Write-Phase 4 'Sites & akun; DC-02'
    Invoke-VM 'DC-01' $DomainCred {
        param($pw)
        $ErrorActionPreference = 'Stop'
        $domainDn = (Get-ADDomain).DistinguishedName
        $def = Get-ADReplicationSite -Filter "Name -eq 'Default-First-Site-Name'"
        if ($def) { Get-ADObject -Identity $def.DistinguishedName | Rename-ADObject -NewName 'Site-A-DC' }
        if (-not (Get-ADReplicationSite -Filter "Name -eq 'Site-B-DRC'")) { New-ADReplicationSite -Name 'Site-B-DRC' }
        New-ADReplicationSubnet -Name '10.10.10.0/24' -Site 'Site-A-DC'  -ErrorAction SilentlyContinue
        New-ADReplicationSubnet -Name '10.20.20.0/24' -Site 'Site-B-DRC' -ErrorAction SilentlyContinue
        Set-ADReplicationSiteLink -Identity 'DEFAULTIPSITELINK' -SitesIncluded @{ Add = 'Site-B-DRC' }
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
    Wait-VMReady -VMName 'DC-02' -Cred $DomainCred
    Invoke-VM 'DC-02' $DomainCred { $a = (Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1).Name; Set-DnsClientServerAddress -InterfaceAlias $a -ServerAddresses 10.20.20.10, 10.10.10.10 }
    Invoke-VM 'DC-01' $DomainCred { $a = (Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1).Name; Set-DnsClientServerAddress -InterfaceAlias $a -ServerAddresses 10.10.10.10, 10.20.20.10 }
}

# ================================================================= FASE 5
if ($StartPhase -le 5) {
    Write-Phase 5 'Host Hyper-V, SET, join domain; SCVMM-01'
    foreach ($h in $HvHosts) {
        $n = $h.Name
        Start-VM -Name $n -ErrorAction SilentlyContinue
        if (Test-VMDomainJoined $n) { Write-Step "$n sudah join domain, dilewati."; continue }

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
        Invoke-VM $n $DomainCred {
            foreach ($m in 'VDC\svc-vmm', 'VDC\svc-vmmhost') {
                if (-not (Get-LocalGroupMember -Group Administrators | Where-Object Name -eq $m)) { Add-LocalGroupMember -Group Administrators -Member $m }
            }
        }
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
            $ErrorActionPreference = 'Stop'
            Enable-MSDSMAutomaticClaim -BusType iSCSI | Out-Null
            # Isi dulu daftar perangkat MPIO yang nanti ditambahkan SCVMM (lihat 02-storage\02-Node-iSCSI-Initiator.ps1).
            # Jika VMM menambahkannya saat CSV sudah dipakai, jalur iSCSI diputus-sambung dan CSV/VM macet.
            $vmmIds = @(
            @('NETAPP', 'LUN'), @('NETAPP', 'LUN C-Mode'), @('EMC', 'SYMMETRIX'), @('HP', 'HSV300'),
            @('DGC', 'DISK'), @('DGC', 'LUNZ'), @('DGC', 'RAID 0'), @('DGC', 'RAID 1'), @('DGC', 'RAID 10'),
            @('DGC', 'RAID 3'), @('DGC', 'RAID 5'), @('DGC', 'VRAID'), @('3PARdata', 'VV'), @('EQLOGIC_', '100E-00'), @('IBM', '2145')
            )
            $have = @(Get-MSDSMSupportedHW | ForEach-Object { "$($_.VendorId)|$($_.ProductId)" })
            foreach ($id in $vmmIds) { if ($have -notcontains "$($id[0])|$($id[1])") { New-MSDSMSupportedHW -VendorId $id[0] -ProductId $id[1] | Out-Null } }
            Set-Service MSiSCSI -StartupType Automatic; Start-Service MSiSCSI
            if (-not (Get-IscsiTargetPortal | Where-Object TargetPortalAddress -eq '10.10.10.10')) { New-IscsiTargetPortal -TargetPortalAddress 10.10.10.10 | Out-Null }
            Get-IscsiTarget | Where-Object { -not $_.IsConnected } | Connect-IscsiTarget -IsPersistent $true -IsMultipathEnabled $true | Out-Null
            Install-WindowsFeature Failover-Clustering -IncludeManagementTools | Out-Null
            "$($env:COMPUTERNAME): $((Get-Disk | Where-Object BusType -eq 'iSCSI').Count) disk iSCSI"
        }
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
if ($StartPhase -le 8) {
    Write-Phase 8 'VM-APP-01 di cluster'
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

    # Server file kecil di laptop agar VM-APP-01 bisa mengambil skrip dari repo (LF, bukan CRLF).
    if (-not (Get-NetFirewallRule -DisplayName 'Lab temp HTTP 8080' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName 'Lab temp HTTP 8080' -Direction Inbound -Protocol TCP -LocalPort $FilePort -Action Allow -Profile Any | Out-Null
    }
    $server = Start-Job -ArgumentList $ScriptsRoot, $FilePort -ScriptBlock {
        param($root, $port)
        $l = [System.Net.HttpListener]::new(); $l.Prefixes.Add("http://+:$port/"); $l.Start()
        while ($l.IsListening) {
            $c = $l.GetContext()
            $p = Join-Path $root ($c.Request.Url.AbsolutePath.TrimStart('/') -replace '/', '\')
            if (Test-Path $p -PathType Leaf) {
                $b = [Text.Encoding]::UTF8.GetBytes(([IO.File]::ReadAllText($p) -replace "`r`n", "`n"))
                $c.Response.OutputStream.Write($b, 0, $b.Length)
            } else { $c.Response.StatusCode = 404 }
            $c.Response.Close()
        }
    }

    Write-Host @"

  Buka konsol VM-APP-01: vmconnect localhost HV-NODE-01 -> login VDC\Administrator -> Hyper-V Manager
  -> klik dua kali VM-APP-01. Login: root (tanpa password). Ketik 3 baris ini:

    ip link set eth0 up; ip addr add 10.10.10.100/24 dev eth0; ip route add default via 10.10.10.1
    echo nameserver 1.1.1.1 > /etc/resolv.conf
    wget -qO /tmp/i.sh http://${LaptopIP}:$FilePort/99-autobuild/vm-app-01-install.sh && sh /tmp/i.sh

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
    Stop-Job $server -ErrorAction SilentlyContinue; Remove-Job $server -Force -ErrorAction SilentlyContinue
    if (-not $up) { throw 'Halaman VM-APP-01 belum muncul. Di konsol VM-APP-01, cek: cat /var/log/firstboot.log' }
    Write-Host '  VM-APP-01 hidup: http://10.10.10.100' -ForegroundColor Green
}

# ================================================================= FASE 9
if ($StartPhase -le 9) {
    Write-Phase 9 'Hyper-V Replica'
    foreach ($h in $HvHosts) { Confirm-HostNetwork $h }
    Invoke-VMAsDomainAdmin -VMName 'HV-NODE-01' -Body @'
if (-not (Get-ClusterGroup -Name 'CLU-SITEA-RB' -ErrorAction SilentlyContinue)) {
    Add-ClusterServerRole -Name 'CLU-SITEA-RB' -StaticAddress 10.10.10.31 | Out-Null
    Add-ClusterResource -Name 'Virtual Machine Replication Broker' -Type 'Virtual Machine Replication Broker' -Group 'CLU-SITEA-RB' | Out-Null
    Add-ClusterResourceDependency -Resource 'Virtual Machine Replication Broker' -Provider 'CLU-SITEA-RB' | Out-Null
}
Start-ClusterGroup -Name 'CLU-SITEA-RB' | Out-Null
Get-ClusterGroup -Name 'CLU-SITEA-RB' | Format-Table Name, State, OwnerNode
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
}

# ================================================================= FASE 10
if ($StartPhase -le 10) {
    Write-Phase 10 'Bersih-bersih + ringkasan'
    Remove-NetNat -Name 'LabTempNat' -Confirm:$false -ErrorAction SilentlyContinue
    Get-NetFirewallRule -DisplayName 'Lab temp HTTP 8080' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    Write-Host '  NAT sementara dihapus (lab offline). IP laptop 10.10.10.254 dibiarkan agar laptop bisa membuka http://10.10.10.100.' -ForegroundColor Gray
    Invoke-VMAsDomainAdmin -VMName 'HV-NODE-01' -Body @'
Get-ClusterNode | Format-Table Name, State
Get-ClusterGroup | Format-Table Name, State, OwnerNode
'@
    Write-Host "`nLab selesai. Lanjutkan uji chaos: docs/chaos-tests.md (scripts/08-chaos-tests)." -ForegroundColor Green
}
