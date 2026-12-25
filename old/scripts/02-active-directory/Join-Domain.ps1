#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Memeriksa Active Directory yang dibuat manual di DC-01 dan DC-02, lalu menggabungkan server lain ke
    domain vdc.lab: HV-NODE-01, HV-NODE-02, HV-DRC-01, dan SCVMM-01.

.DESCRIPTION
    Jalankan di laptop. Semua VM dihubungi lewat PowerShell Direct: tidak perlu login atau menyalin script
    ke dalam VM. Forest, site, dan DC-02 dikerjakan manual lebih dulu; script ini tidak membuatnya.

    Yang harus sudah dikerjakan manual:
      - DC-01 : role AD DS, forest baru vdc.lab (NetBIOS VDC).
      - DC-01 : AD Sites and Services: Default-First-Site-Name diganti nama menjadi Site-A-DC, site baru
                Site-B-DRC, subnet 10.10.10.0/24 (Site A) dan 10.20.20.0/24 (Site B).
      - DC-02 : join vdc.lab, lalu dipromosikan sebagai domain controller di Site-B-DRC.
      - DNS   : DC-01 = 10.10.10.10, 10.20.20.10; DC-02 = 10.20.20.10, 10.10.10.10 (ncpa.cpl).

    Urutan kerja:
      0. PEMERIKSAAN semua hal di atas dan kesiapan keempat server. Jika ada yang tidak sesuai, script
         menampilkan SEMUA masalah beserta cara memperbaikinya, lalu berhenti tanpa mengubah apa pun.
         Nama domain diperiksa karena langkah berikutnya (cluster, SCVMM, Replica) memakai vdc.lab dan VDC.
      1. Change Notification di DEFAULTIPSITELINK: perubahan AD langsung dikirim ke situs lain, tidak
         menunggu jadwal. Pengaturan ini tersembunyi di GUI, jadi dikerjakan script. Lalu dikirim ke DC-02,
         supaya berlaku sekarang juga.
      2. Join keempat server ke vdc.lab, lalu restart.
      3. Uji: setiap server anggota vdc.lab, hubungannya ke domain sehat, dan masuk ke site yang benar.

    Sudah bergabung = dilewati, jadi script aman dijalankan ulang.

.EXAMPLE
    # PowerShell sebagai Administrator
    Set-ExecutionPolicy -Scope Process Bypass -Force
    & 'C:\hands-on-hyper-v\scripts\02-active-directory\Join-Domain.ps1'

.NOTES
    Jalankan di : laptop (L0), PowerShell sebagai Administrator, dari folder mana saja
    Sebelumnya  : scripts/01-base-infrastructure/Build-BaseInfra.ps1, lalu langkah manual di atas
    Sesudahnya  : iSCSI Target manual di DC-01, lalu scripts/03-failover-cluster/Prepare-ClusterNodes.ps1
    Password    : password lab yang sama dengan Build-BaseInfra.ps1. Saat forest dibuat, password
                  Administrator DC-01 menjadi password VDC\Administrator.
    Pemulihan   : script berhenti di tengah? Perbaiki penyebabnya, lalu jalankan lagi.
#>

$ErrorActionPreference = 'Stop'
$Domain  = 'vdc.lab'
$NetBios = 'VDC'
$SiteA   = 'Site-A-DC'
$SiteB   = 'Site-B-DRC'
$Subnets = [ordered]@{ '10.10.10.0/24' = $SiteA; '10.20.20.0/24' = $SiteB }
$Dcs = @(
    @{ Name = 'DC-01'; IP = '10.10.10.10'; Site = $SiteA; Dns = '10.10.10.10', '10.20.20.10' }
    @{ Name = 'DC-02'; IP = '10.20.20.10'; Site = $SiteB; Dns = '10.20.20.10', '10.10.10.10' }
)
$Members = @(
    @{ Name = 'HV-NODE-01'; IP = '10.10.10.21'; Site = $SiteA }
    @{ Name = 'HV-NODE-02'; IP = '10.10.10.22'; Site = $SiteA }
    @{ Name = 'HV-DRC-01';  IP = '10.20.20.21'; Site = $SiteB }
    @{ Name = 'SCVMM-01';   IP = '10.20.20.40'; Site = $SiteB }
)
$script:Step = 'pemeriksaan'

trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Setelah penyebabnya diperbaiki, jalankan script ini lagi; yang sudah bergabung dilewati.' -ForegroundColor Yellow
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

function Wait-VMReady {
    param([string]$VMName, [pscredential]$Cred, [int]$TimeoutMin = 20)
    Write-Step "menunggu $VMName siap..."
    $deadline = (Get-Date).AddMinutes($TimeoutMin)
    while ((Get-Date) -lt $deadline) {
        try { Invoke-VM $VMName $Cred { $env:COMPUTERNAME } | Out-Null; return } catch { $last = $_.Exception.Message; Start-Sleep 15 }
    }
    throw "$VMName tidak bisa dihubungi dalam $TimeoutMin menit: $last"
}

# Menjalankan perintah di dalam VM sebagai VDC\Administrator lewat tugas terjadwal (token logon penuh),
# untuk repadmin yang menghubungi domain controller lain (sesi remote biasa tidak meneruskan login).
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

# Keanggotaan domain dibaca dari Windows, BUKAN dari berhasil-tidaknya login: lewat PowerShell Direct,
# VDC\Administrator bisa diterima server yang belum bergabung (password lokalnya sama).
$InfoBlock = {
    $cs = Get-CimInstance Win32_ComputerSystem
    $ip = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -like '10.*' })
    [pscustomobject]@{
        Name     = $env:COMPUTERNAME
        InDomain = [bool]$cs.PartOfDomain
        IsDC     = $cs.DomainRole -ge 4
        Domain   = [string]$cs.Domain
        IP       = @($ip | ForEach-Object { $_.IPAddress })
        Dns      = @($ip | Select-Object -First 1 | ForEach-Object {
                       (Get-DnsClientServerAddress -InterfaceIndex $_.InterfaceIndex -AddressFamily IPv4).ServerAddresses })
    }
}
# Mengembalikan info + kredensial yang diterima VM; $null jika tidak ada yang diterima.
function Get-GuestInfo([string]$VMName) {
    foreach ($c in $DomainCred, $LocalCred, $PlainCred) {
        try { return [pscustomobject]@{ Info = (Invoke-VM $VMName $c $InfoBlock); Cred = $c } } catch {}
    }
    $null
}

# ================================================================= 0. PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
if (-not (Get-Module -ListAvailable -Name Hyper-V)) {
    Add-Problem 'Hyper-V di laptop' 'tidak aktif' 'aktif' 'jalankan script ini di laptop yang dipakai Build-BaseInfra.ps1'
    Stop-IfProblems
}
foreach ($n in @('RTR-01') + $Dcs.Name + $Members.Name) {
    $vm = Get-VM -Name $n -ErrorAction SilentlyContinue
    if (-not $vm) { Add-Problem "VM $n" 'tidak ada' 'ada' 'jalankan Build-BaseInfra.ps1' }
    elseif ("$($vm.State)" -ne 'Running') { Add-Problem "VM $n" "$($vm.State)" 'Running' "Hyper-V Manager > $n > Start" }
}
Stop-IfProblems

$sec = Read-Host -AsSecureString 'Password lab (sama dengan saat Build-BaseInfra.ps1)'
$Pw  = [Net.NetworkCredential]::new('', $sec).Password
$DomainCred = [pscredential]::new("$NetBios\Administrator", $sec)
$LocalCred  = [pscredential]::new('.\Administrator', $sec)
$PlainCred  = [pscredential]::new('Administrator', $sec)   # DC dengan nama domain yang salah ketik

# --- setiap server bisa dihubungi (yang masih boot dicoba lagi, total +-2 menit)
Write-Step 'membaca keenam server Windows...'
$guest = @{}; $names = $Dcs.Name + $Members.Name
for ($i = 0; $i -lt 8; $i++) {
    foreach ($n in $names) { if (-not $guest[$n]) { $guest[$n] = Get-GuestInfo $n } }
    $left = @($names | Where-Object { -not $guest[$_] })
    if (-not $left) { break }
    Write-Step "belum bisa login: $($left -join ', ')"
    if ($i -lt 7) { Start-Sleep 15 }
}
foreach ($n in $left) {
    Add-Problem $n 'tidak bisa login lewat PowerShell Direct' 'Administrator dengan password lab' `
        'cek password yang diketik (sama dengan saat Build-BaseInfra.ps1), atau tunggu sampai VM selesai boot'
}
Stop-IfProblems

# --- DC-01: forest
$dc1 = $guest['DC-01'].Info
$forestOk = $dc1.IsDC -and $dc1.Domain -eq $Domain
if (-not $dc1.IsDC) {
    Add-Problem 'DC-01' 'belum menjadi domain controller' "domain controller forest $Domain" `
        "di DC-01: Server Manager > Add roles > Active Directory Domain Services, lalu Promote this server > Add a new forest: $Domain, NetBIOS $NetBios"
} elseif (-not $forestOk) {
    Add-Problem 'Nama domain' $dc1.Domain $Domain `
        'forest harus dibuat ulang: hapus VM DC-01 dan folder DC-01 di folder lab, jalankan Build-BaseInfra.ps1, lalu ulangi langkah manual'
}

# --- DC-02
$dc2 = $guest['DC-02'].Info
if ($forestOk -and -not $dc2.IsDC) {
    $now = if ($dc2.InDomain) { 'anggota domain, belum dipromosikan' } else { 'belum bergabung ke domain' }
    Add-Problem 'DC-02' $now "domain controller $Domain di $SiteB" `
        "di DC-02: $(if (-not $dc2.InDomain) { "sysdm.cpl > Change > Domain: $Domain, restart; lalu " })Server Manager > AD DS > Promote this server > Add a domain controller to an existing domain, site $SiteB"
} elseif ($forestOk -and $dc2.Domain -ne $Domain) {
    Add-Problem 'Domain DC-02' $dc2.Domain $Domain `
        'DC-02 harus dibuat ulang: hapus VM DC-02 dan folder DC-02 di folder lab, jalankan Build-BaseInfra.ps1, lalu ulangi langkah manual'
}

# --- isi AD dibaca dari DC-01
if ($forestOk) {
    $script:Step = 'membaca Active Directory di DC-01'
    $ad = Invoke-VM 'DC-01' $guest['DC-01'].Cred {
        $ErrorActionPreference = 'Stop'
        # Layanan AD baru menjawab beberapa saat setelah DC boot.
        for ($i = 0; $i -lt 30; $i++) { try { $d = Get-ADDomain; break } catch { if ($i -eq 29) { throw }; Start-Sleep 10 } }
        $cn = { param($dn) ($dn -split ',')[0] -replace '^CN=' }
        $link = Get-ADReplicationSiteLink -Filter "Name -eq 'DEFAULTIPSITELINK'"
        [pscustomobject]@{
            NetBios   = $d.NetBIOSName
            Sites     = @(Get-ADReplicationSite -Filter * | ForEach-Object { $_.Name })
            Subnets   = @(Get-ADReplicationSubnet -Filter * -Properties Site | ForEach-Object { "$($_.Name)=$(& $cn $_.Site)" })
            LinkSites = @($link.SitesIncluded | ForEach-Object { & $cn $_ })
            DcSites   = @(Get-ADDomainController -Filter * | ForEach-Object { "$($_.Name)=$($_.Site)" })
        }
    }
    $script:Step = 'pemeriksaan'
    $gui = 'di DC-01: AD Sites and Services'
    if ($ad.NetBios -ne $NetBios) {
        Add-Problem 'Nama NetBIOS domain' $ad.NetBios $NetBios `
            'forest harus dibuat ulang: hapus VM DC-01 dan folder DC-01 di folder lab, jalankan Build-BaseInfra.ps1, lalu ulangi langkah manual'
    }
    if ($ad.Sites -notcontains $SiteA) { Add-Problem "Site $SiteA" 'tidak ada' 'ada' "$gui > Sites > Default-First-Site-Name > Rename: $SiteA" }
    if ($ad.Sites -notcontains $SiteB) { Add-Problem "Site $SiteB" 'tidak ada' 'ada' "$gui > Sites > New Site: $SiteB, pilih DEFAULTIPSITELINK" }
    foreach ($s in $Subnets.Keys) {
        $have = @($ad.Subnets | Where-Object { $_ -like "$s=*" } | ForEach-Object { ($_ -split '=', 2)[1] })
        if ($have -notcontains $Subnets[$s]) {
            Add-Problem "Subnet $s" $(if ("$have") { "site $have" } else { 'tidak ada, atau belum punya site' }) "site $($Subnets[$s])" "$gui > Subnets > New Subnet (atau Properties > Site): $s, site $($Subnets[$s])"
        }
    }
    foreach ($s in $SiteA, $SiteB) {
        if ($ad.Sites -contains $s -and $ad.LinkSites -notcontains $s) {
            Add-Problem 'DEFAULTIPSITELINK' "tanpa $s" "$SiteA dan $SiteB" "$gui > Inter-Site Transports > IP > DEFAULTIPSITELINK > Properties > Add: $s"
        }
    }
    foreach ($d in $Dcs) {
        if (-not $guest[$d.Name].Info.IsDC) { continue }
        $have = @($ad.DcSites | Where-Object { $_ -like "$($d.Name)=*" } | ForEach-Object { ($_ -split '=', 2)[1] })
        if ("$have" -ne $d.Site) {
            Add-Problem "Site $($d.Name)" $(if ("$have") { "$have" } else { 'tidak terdaftar' }) $d.Site $(
                if ("$have") { "$gui > Sites > $have > Servers > $($d.Name) > Move: $($d.Site)" }
                else { "$($d.Name) belum terlihat di DC-01: tunggu beberapa menit setelah promosi, lalu ulangi" })
        }
        $dns = $guest[$d.Name].Info.Dns -join ', '
        if ($dns -ne ($d.Dns -join ', ')) {
            Add-Problem "DNS $($d.Name)" $dns ($d.Dns -join ', ') "di $($d.Name): ncpa.cpl > adapter > IPv4 > Preferred $($d.Dns[0]), Alternate $($d.Dns[1])"
        }
    }
}

# --- keempat server: IP dari Build-BaseInfra, belum menjadi anggota domain lain, dan bisa menemukan vdc.lab
$todo = @()
foreach ($m in $Members) {
    $n = $m.Name; $g = $guest[$n]
    if ($g.Info.InDomain) {
        if ($g.Info.Domain -eq $Domain) { Write-Step "$n sudah anggota $Domain." }
        else { Add-Problem "Domain $n" $g.Info.Domain "$Domain atau belum bergabung" "di ${n}: sysdm.cpl > Change > Workgroup, restart" }
        continue
    }
    $todo += $m
    if ($g.Info.IP -notcontains $m.IP) {
        Add-Problem "IP $n" ($g.Info.IP -join ', ') $m.IP 'jalankan Build-BaseInfra.ps1 lagi (IP dan SET dipasang di sana)'
    } elseif ($Problems.Count -eq 0) {
        $found = Invoke-VM $n $g.Cred {
            param($domain)
            for ($i = 0; $i -lt 6; $i++) {
                Clear-DnsClientCache
                if (Resolve-DnsName "_ldap._tcp.dc._msdcs.$domain" -Type SRV -ErrorAction SilentlyContinue) { return $true }
                Start-Sleep 5
            }
            $false
        } -ArgumentList $Domain
        if (-not $found) { Add-Problem "DNS dari $n" "tidak menemukan $Domain" 'menemukan domain controller' "cek DC-01, DC-02, dan RTR-01 menyala; di ${n}: ping 10.10.10.10 dan ping 10.20.20.10" }
    }
}
Stop-IfProblems
Write-Host "  Semua pemeriksaan lulus: $Domain ($NetBios), $SiteA + $SiteB, DC-01 dan DC-02." -ForegroundColor Green

# ================================================================= 1. CHANGE NOTIFICATION
$script:Step = 'Change Notification'
Write-Host "`n[1/3] Change Notification antar situs" -ForegroundColor Cyan
$changed = Invoke-VM 'DC-01' $guest['DC-01'].Cred {
    $ErrorActionPreference = 'Stop'
    $link = Get-ADReplicationSiteLink -Filter "Name -eq 'DEFAULTIPSITELINK'" -Properties options
    $old = [int]$link.options
    if ($old -band 1) { return $false }                       # bit 1 = USE_NOTIFY
    Set-ADReplicationSiteLink -Identity 'DEFAULTIPSITELINK' -Replace @{ options = ($old -bor 1) }
    $true
}
if (-not $changed) { Write-Step 'sudah aktif di DC-01.' }
# Pengaturan ini sendiri harus sampai ke DC-02 dulu, dan jadwal bawaan antar situs = 3 jam. Jadi: kirim sekarang,
# lalu jalankan KCC di kedua DC supaya koneksi replikasinya memakai pengaturan baru.
$script:Step = 'Change Notification ke DC-02'
$seen = $false
for ($i = 0; $i -lt 20 -and -not $seen; $i++) {
    try {
        $seen = [bool](Invoke-VM 'DC-02' $DomainCred {
            $l = Get-ADReplicationSiteLink -Filter "Name -eq 'DEFAULTIPSITELINK'" -Properties options -Server localhost -ErrorAction Stop
            [bool]([int]$l.options -band 1)
        })
    } catch { $seen = $false }
    # Di putaran pertama selalu dikirim: pengaturan bisa sudah sampai, tetapi KCC belum menghitung ulang.
    if ($i -eq 0 -or (-not $seen -and $i % 4 -eq 0)) {
        if ($i -eq 0) { Write-Step 'mengirim pengaturan ke DC-02 dan menghitung ulang koneksi replikasi...' }
        try {
            Invoke-VMAsDomainAdmin -VMName 'DC-01' -TimeoutMin 5 -Body @'
foreach ($round in 1, 2) {
    cmd.exe /c "repadmin /kcc DC-01 >nul 2>&1"
    cmd.exe /c "repadmin /kcc DC-02 >nul 2>&1"
    cmd.exe /c "repadmin /syncall DC-01 /AdeP >nul 2>&1"
}
'@ | Out-Null
        } catch { Write-Step "pengiriman gagal, dicoba lagi: $($_.Exception.Message)" }
    }
    if (-not $seen) { Start-Sleep 15 }
}
if ($seen) { Write-Host '  DEFAULTIPSITELINK: aktif di DC-01 dan DC-02.' -ForegroundColor Green }
else { Write-Warning 'Pengaturan belum sampai ke DC-02 dalam 5 menit. Langkah berikutnya tetap jalan; periksa di DC-01: repadmin /showrepl DC-02' }

# ================================================================= 2. JOIN
Write-Host "`n[2/3] Join ke $Domain" -ForegroundColor Cyan
if (-not $todo) { Write-Step 'keempat server sudah bergabung, dilewati.' }
foreach ($m in $todo) {
    $n = $m.Name; $script:Step = "join $n"
    Invoke-VM $n $guest[$n].Cred {
        param($domain, $user, $pw)
        $ErrorActionPreference = 'Stop'
        $c = [pscredential]::new($user, (ConvertTo-SecureString $pw -AsPlainText -Force))
        Add-Computer -DomainName $domain -Credential $c -Force -WarningAction SilentlyContinue
    } -ArgumentList $Domain, "$NetBios\Administrator", $Pw
    Write-Host "  $n bergabung, restart." -ForegroundColor Green
    try { Invoke-VM $n $guest[$n].Cred { Restart-Computer -Force } } catch {}   # sesi terputus karena restart: normal
}
if ($todo) { Start-Sleep 45 }

# ================================================================= 3. UJI
Write-Host "`n[3/3] Uji keanggotaan domain" -ForegroundColor Cyan
$failed = @()
foreach ($m in $Members) {
    $n = $m.Name; $script:Step = "uji $n"
    Wait-VMReady -VMName $n -Cred $DomainCred
    $r = $null
    for ($i = 0; $i -lt 20; $i++) {
        try {
            $r = Invoke-VM $n $DomainCred {
                $cs = Get-CimInstance Win32_ComputerSystem
                [pscustomobject]@{
                    Domain = $(if ($cs.PartOfDomain) { [string]$cs.Domain } else { '(belum bergabung)' })
                    Secure = [bool](Test-ComputerSecureChannel -ErrorAction SilentlyContinue)
                    Site   = [string](@(nltest.exe /dsgetsite 2>$null)[0])
                }
            }
        } catch {}
        if ($r -and $r.Domain -eq $Domain -and $r.Secure -and $r.Site -eq $m.Site) { break }
        Start-Sleep 15
    }
    if ($r -and $r.Domain -eq $Domain -and $r.Secure -and $r.Site -eq $m.Site) {
        Write-Host "  LULUS: $n -> $Domain, $($m.Site)" -ForegroundColor Green
    } else {
        $what = if ($r) { "domain $($r.Domain), hubungan ke domain $(if ($r.Secure) { 'sehat' } else { 'gagal' }), site '$($r.Site)' (seharusnya $($m.Site))" } else { 'tidak menjawab' }
        $failed += "$n ($what)"; Write-Host "  GAGAL: ${n}: $what" -ForegroundColor Red
    }
}
if ($failed) { $script:Step = 'uji keanggotaan domain'; throw ($failed -join '; ') }

Write-Host "`nActive Directory siap: DC-01 + DC-02, dan 4 server anggota $Domain." -ForegroundColor Green
Write-Host "Mulai sekarang login ke semua server sebagai $NetBios\Administrator. Selanjutnya: failover cluster (iSCSI Target di DC-01)." -ForegroundColor Yellow
