#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Mempromosikan DC-02 sebagai domain controller tambahan vdc.lab di Site-B-DRC.

.DESCRIPTION
    Kenapa DC kedua di Site B: jika seluruh Site A padam (Uji 4), identitas dan DNS tetap hidup di Site B.
    Tanpa DC-02, situs cadangan ikut lumpuh.

    Pemeriksaan dulu, tanpa mengubah apa pun: nama DC-02 (tanpa restart tertunda), IP 10.20.20.10,
    DNS pertama 10.10.10.10 (DC-01), vdc.lab bisa di-resolve, DC-01 terjangkau, kredensial Domain Admin
    benar, dan site Site-B-DRC sudah ada. Jika DC-02 sudah DC (mis. dipromosikan manual seperti di video),
    skrip berhenti dengan pesan "sudah ada". Semua masalah ditampilkan sekaligus.

    Kredensial VDC\Administrator dan password DSRM diminta saat dijalankan; tidak pernah disimpan.
    Server restart otomatis setelah promosi.

    Cara manual seperti di video (Scene 3.4): Server Manager > Add roles > AD DS > Promote this server >
    Add a domain controller to an existing domain: vdc.lab, kredensial VDC\Administrator;
    Site name = Site-B-DRC; isi password DSRM.

.NOTES
    Video       : Scene 3.4 (DC-02)
    Jalankan di : DC-02, PowerShell sebagai Administrator
    Sebelumnya  : 02-DC01-Sites-And-Accounts.ps1 di DC-01 (Site-B-DRC harus ada);
                  00-Set-LabIP.ps1 -NewName DC-02 di DC-02, lalu restart
    Sesudahnya  : setelah DC-02 restart, atur DNS kedua DC ke urutan akhir:
                    di DC-02: .\00-Set-LabIP.ps1 -NewName DC-02   (-> 10.20.20.10, 10.10.10.10)
                    di DC-01: .\00-Set-LabIP.ps1 -NewName DC-01   (-> 10.10.10.10, 10.20.20.10)
    Pemulihan   : promosi tidak dibatalkan otomatis; jika gagal di tengah, lihat pesan Windows lalu ulangi
#>

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 10. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi.' -ForegroundColor Yellow
    break
}
$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Test-Port([string]$Ip, [int]$Port) {
    $c = [System.Net.Sockets.TcpClient]::new()
    try { $c.ConnectAsync($Ip, $Port).Wait(3000) -and $c.Connected } catch { $false } finally { $c.Dispose() }
}

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
$cs = Get-CimInstance Win32_ComputerSystem
if ($cs.DomainRole -ge 4 -and $cs.Domain -eq 'vdc.lab') {
    Write-Host '  DC-02 sudah domain controller vdc.lab. Tidak ada yang perlu dikerjakan.' -ForegroundColor Green
    Write-Host '  Lanjut: atur DNS akhir dengan 00-Set-LabIP.ps1 -NewName DC-02 (dan -NewName DC-01 di DC-01).' -ForegroundColor Yellow
    exit 0
}

$pending = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName').ComputerName
if ($env:COMPUTERNAME -ne 'DC-02') {
    if ($pending -eq 'DC-02') { Add-Problem 'Nama komputer' "$env:COMPUTERNAME (DC-02 menunggu restart)" 'DC-02' 'restart dulu: Restart-Computer' }
    else { Add-Problem 'Nama komputer' $env:COMPUTERNAME 'DC-02' 'jalankan 00-Set-LabIP.ps1 -NewName DC-02 (atau sysdm.cpl > Change), restart, lalu ulangi' }
}
if ($cs.PartOfDomain -and $cs.Domain -ne 'vdc.lab') {
    Add-Problem 'Keanggotaan domain' $cs.Domain 'vdc.lab atau belum anggota domain' 'keluarkan dari domain itu dulu (sysdm.cpl > Change > Workgroup)'
}
$ip = Get-NetIPAddress -AddressFamily IPv4 -IPAddress '10.20.20.10' -ErrorAction SilentlyContinue
$networkOk = $false
if (-not $ip) {
    $have = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -ne '127.0.0.1' }).IPAddress -join ', '
    Add-Problem 'IP DC-02' $have '10.20.20.10' 'jalankan 00-Set-LabIP.ps1 -NewName DC-02 (atau ncpa.cpl), lalu ulangi'
} else {
    $dns = @((Get-DnsClientServerAddress -InterfaceIndex $ip.InterfaceIndex -AddressFamily IPv4).ServerAddresses)
    if ($dns[0] -ne '10.10.10.10') {
        Add-Problem 'DNS DC-02' ($dns -join ', ') '10.10.10.10 (DC-01) di urutan pertama' "ncpa.cpl > $($ip.InterfaceAlias) > IPv4 > Preferred DNS = 10.10.10.10 (atau 00-Set-LabIP.ps1 -NewName DC-02)"
    } elseif (-not (Test-Port '10.10.10.10' 389)) {
        Add-Problem 'Koneksi ke DC-01 (10.10.10.10, LDAP 389)' 'tidak terjangkau' 'terjangkau lewat RTR-01' 'cek RTR-01 menyala (ip_forward=1), gateway DC-02 = 10.20.20.1, dan DC-01 menyala; uji: ping 10.10.10.10'
    } else {
        try { Resolve-DnsName -Name 'vdc.lab' -Type SOA -DnsOnly -ErrorAction Stop | Out-Null; $networkOk = $true }
        catch { Add-Problem 'Resolusi nama vdc.lab' 'gagal' 'berhasil lewat DNS DC-01' 'cek layanan DNS di DC-01 (forest sudah dibuat?) lalu ulangi' }
    }
}

$cred = $null
if ($networkOk) {
    $cred = Get-Credential -Message 'Akun Domain Admin (VDC\Administrator)' -UserName 'VDC\Administrator'
    $sitePath = 'LDAP://10.10.10.10/CN=Site-B-DRC,CN=Sites,CN=Configuration,DC=vdc,DC=lab'
    $entry = [System.DirectoryServices.DirectoryEntry]::new($sitePath, $cred.UserName, $cred.GetNetworkCredential().Password)
    try {
        [void]$entry.RefreshCache()
    } catch {
        # Kode error Windows (tidak bergantung bahasa): 0x8007052E = logon gagal, 0x80072030 = objek tidak ada.
        $hr = $null; $ex = $_.Exception
        while ($ex) { if ($ex -is [System.Runtime.InteropServices.COMException]) { $hr = $ex.ErrorCode }; $ex = $ex.InnerException }
        if ($hr -eq -2147023570) {
            Add-Problem 'Kredensial VDC\Administrator' 'ditolak' 'username/password Domain Admin yang benar' 'jalankan lagi dan ketik ulang password'
        } elseif ($hr -eq -2147016656) {
            Add-Problem 'Site Site-B-DRC' 'tidak ada' 'ada (dibuat oleh 02-DC01-Sites-And-Accounts.ps1)' 'di DC-01: jalankan 02-DC01-Sites-And-Accounts.ps1, atau AD Sites and Services > Sites > New Site: Site-B-DRC'
        } else {
            Add-Problem 'Pemeriksaan Site-B-DRC lewat LDAP' $_.Exception.Message 'berhasil' 'cek koneksi ke DC-01 dan kredensial, lalu ulangi'
        }
    } finally { $entry.Dispose() }
}

if ($Problems.Count) {
    Write-Host ''
    $Problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki $($Problems.Count) masalah di atas, lalu jalankan skrip ini lagi." -ForegroundColor Yellow
    exit 1
}
Write-Host '  Semua pemeriksaan lulus.' -ForegroundColor Green

# ================================================================= KERJAKAN
$script:Step = 'instal role AD DS + DNS'
if ((Get-WindowsFeature AD-Domain-Services).Installed -and (Get-WindowsFeature DNS).Installed) {
    Write-Host '  > role AD DS + DNS sudah terpasang, dilewati.' -ForegroundColor Gray
} else {
    Install-WindowsFeature AD-Domain-Services, DNS -IncludeManagementTools | Out-Null
    Write-Host '  role AD DS + DNS terpasang.' -ForegroundColor Green
}

$script:Step = 'promosi DC-02'
$dsrm = Read-Host -AsSecureString 'Password DSRM (Safe Mode)'
Install-ADDSDomainController `
    -DomainName 'vdc.lab' `
    -SiteName 'Site-B-DRC' `
    -InstallDns `
    -Credential $cred `
    -SafeModeAdministratorPassword $dsrm `
    -Force
