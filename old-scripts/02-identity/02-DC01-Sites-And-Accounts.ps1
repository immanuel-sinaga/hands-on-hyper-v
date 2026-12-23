#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Menyiapkan AD Sites & Subnets, akun SCVMM, dan container DKM; hanya mengerjakan yang belum ada.

.DESCRIPTION
    Yang disiapkan:
      - Site Site-A-DC (nama baru Default-First-Site-Name) dan Site-B-DRC.
        Sites memberi tahu setiap server DC mana yang terdekat.
      - Subnet 10.10.10.0/24 -> Site-A-DC, 10.20.20.0/24 -> Site-B-DRC.
      - DEFAULTIPSITELINK mencakup kedua situs + Change Notification (replikasi antar situs langsung,
        bukan menunggu jadwal 15 menit-an; cocok untuk lab).
      - VDC\svc-vmm: akun layanan SCVMM. VDC\svc-vmmhost: Run As SCVMM untuk mengelola host Hyper-V.
        Harus berbeda: VMM menolak akun layanannya sendiri untuk host (Error ID 10421).
      - Container CN=VMMDKM,DC=vdc,DC=lab dengan Full Control untuk svc-vmm: tempat SCVMM menyimpan
        kunci enkripsinya (Distributed Key Management).

    Di video (Scene 3.3) site, subnet, dan kedua akun dibuat manual di AD Sites and Services dan ADUC.
    Change Notification dan VMMDKM tidak terlihat jelas di GUI dan mudah terlewat, jadi itu bagian skrip ini.
    Menjalankan skrip setelah langkah manual aman: yang sudah ada dan sesuai dilewati.

    Pemeriksaan dulu, tanpa mengubah apa pun: dijalankan di DC-01, domain vdc.lab, site/subnet yang ada
    tidak bertentangan dengan rencana, akun yang ada aktif. Semua masalah ditampilkan sekaligus.
    Password akun yang sudah ada tidak pernah diubah.

.NOTES
    Video       : Scene 3.3 (Sites & akun)
    Jalankan di : DC-01 sebagai VDC\Administrator, PowerShell sebagai Administrator
    Sebelumnya  : 01-DC01-New-Forest.ps1 (atau manual seperti di video), login ulang sebagai VDC\Administrator
    Sesudahnya  : DC-02: 00-Set-LabIP.ps1 -NewName DC-02, restart, lalu 03-DC02-Add-DomainController.ps1
                  (Site-B-DRC harus sudah ada sebelum DC-02 dipromosikan)
    Pemulihan   : objek AD bisa dihapus manual di AD Sites and Services / ADUC / ADSI Edit
#>

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Lihat README langkah 8. Setelah penyebabnya diperbaiki, jalankan skrip ini lagi;' -ForegroundColor Yellow
    Write-Host '        yang sudah ada dan sesuai akan dilewati.' -ForegroundColor Yellow
    break
}
$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }

$SiteA = 'Site-A-DC'; $SiteB = 'Site-B-DRC'
$Subnets  = [ordered]@{ '10.10.10.0/24' = $SiteA; '10.20.20.0/24' = $SiteB }
$Accounts = [ordered]@{ 'svc-vmm' = 'Akun layanan SCVMM'; 'svc-vmmhost' = 'Run As SCVMM untuk host Hyper-V' }

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
$cs = Get-CimInstance Win32_ComputerSystem
if ($env:COMPUTERNAME -ne 'DC-01' -or $cs.DomainRole -lt 4) {
    Add-Problem 'Mesin' "$env:COMPUTERNAME (DomainRole $($cs.DomainRole))" 'DC-01 sebagai domain controller' 'jalankan skrip ini di DC-01 setelah forest dibuat (01-DC01-New-Forest.ps1)'
}
if (-not (Get-Module -ListAvailable ActiveDirectory)) {
    Add-Problem 'Modul PowerShell ActiveDirectory' 'tidak ada' 'terpasang' 'Install-WindowsFeature RSAT-AD-PowerShell (biasanya ikut terpasang bersama AD DS)'
}
if ($Problems.Count -eq 0) {
    Import-Module ActiveDirectory
    $domain = Get-ADDomain
    if ($domain.DNSRoot -ne 'vdc.lab') {
        Add-Problem 'Domain' $domain.DNSRoot 'vdc.lab' 'skrip ini untuk forest vdc.lab dari 01-DC01-New-Forest.ps1'
    }
    $domainDn = $domain.DistinguishedName

    # --- sites
    $sites = @(Get-ADReplicationSite -Filter * | ForEach-Object Name)
    $renameDefault = $false
    if ($SiteA -in $sites) { Write-Step "$SiteA sudah ada" }
    elseif ('Default-First-Site-Name' -in $sites) { $renameDefault = $true; Write-Step "Default-First-Site-Name -> $SiteA" }
    $unknown = @($sites | Where-Object { $_ -notin $SiteA, $SiteB, 'Default-First-Site-Name' })
    if ($unknown -and $SiteA -notin $sites -and -not $renameDefault) {
        Add-Problem 'Nama site' ($unknown -join ', ') $SiteA "AD Sites and Services > Sites > klik kanan site itu > Rename = $SiteA"
    } elseif ($unknown) {
        Add-Problem 'Site di luar rencana' ($unknown -join ', ') "hanya $SiteA dan $SiteB" "salah ketik? AD Sites and Services > rename ke $SiteB, atau hapus site yang tidak dipakai"
    }
    if ($SiteB -in $sites) { Write-Step "$SiteB sudah ada" }

    # --- subnets
    foreach ($s in $Subnets.Keys) {
        $sub = Get-ADReplicationSubnet -Filter "Name -eq '$s'" -Properties Site
        if ($sub) {
            $onSite = if ($sub.Site) { ($sub.Site -split ',')[0] -replace '^CN=' } else { '(tanpa site)' }
            if ($onSite -ne $Subnets[$s] -and -not ($renameDefault -and $onSite -eq 'Default-First-Site-Name' -and $Subnets[$s] -eq $SiteA)) {
                Add-Problem "Subnet $s" $onSite $Subnets[$s] "AD Sites and Services > Subnets > $s > Properties > Site = $($Subnets[$s])"
            } else { Write-Step "subnet $s -> $($Subnets[$s]) sudah ada" }
        }
    }

    # --- akun
    foreach ($a in $Accounts.Keys) {
        $u = Get-ADUser -Filter "SamAccountName -eq '$a'"
        if ($u -and -not $u.Enabled) {
            Add-Problem "Akun VDC\$a" 'nonaktif' 'aktif' "ADUC > Users > $a > klik kanan > Enable Account"
        } elseif ($u) { Write-Step "akun $a sudah ada (password tidak diubah)" }
    }

    # --- DKM
    $dkmDn = "CN=VMMDKM,$domainDn"
    $dkm = Get-ADObject -Filter "DistinguishedName -eq '$dkmDn'"
    if ($dkm -and $dkm.ObjectClass -ne 'container') {
        Add-Problem 'CN=VMMDKM' $dkm.ObjectClass 'container' 'hapus objek itu di ADSI Edit, lalu jalankan skrip ini lagi'
    }
}

if ($Problems.Count) {
    Write-Host ''
    $Problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki $($Problems.Count) masalah di atas, lalu jalankan skrip ini lagi." -ForegroundColor Yellow
    exit 1
}
Write-Host '  Semua pemeriksaan lulus.' -ForegroundColor Green

# ================================================================= KERJAKAN
$script:Step = 'sites'
Write-Host "`n[1/4] Sites & subnet" -ForegroundColor Cyan
if ($renameDefault) {
    $def = Get-ADReplicationSite -Identity 'Default-First-Site-Name'
    Get-ADObject -Identity $def.DistinguishedName | Rename-ADObject -NewName $SiteA
    Write-Host "  Default-First-Site-Name diganti nama menjadi $SiteA." -ForegroundColor Green
}
if ($SiteB -notin @(Get-ADReplicationSite -Filter * | ForEach-Object Name)) {
    New-ADReplicationSite -Name $SiteB
    Write-Host "  $SiteB dibuat." -ForegroundColor Green
}
foreach ($s in $Subnets.Keys) {
    if (-not (Get-ADReplicationSubnet -Filter "Name -eq '$s'")) {
        New-ADReplicationSubnet -Name $s -Site $Subnets[$s]
        Write-Host "  subnet $s -> $($Subnets[$s]) dibuat." -ForegroundColor Green
    }
}

$script:Step = 'site link'
Write-Host "`n[2/4] DEFAULTIPSITELINK" -ForegroundColor Cyan
$link = Get-ADReplicationSiteLink -Identity 'DEFAULTIPSITELINK' -Properties SitesIncluded, Options
$included = @($link.SitesIncluded | ForEach-Object { ($_ -split ',')[0] -replace '^CN=' })
foreach ($site in $SiteA, $SiteB) {
    if ($site -in $included) { Write-Step "$site sudah ada di site link" }
    else { Set-ADReplicationSiteLink -Identity 'DEFAULTIPSITELINK' -SitesIncluded @{ Add = $site }; Write-Host "  $site ditambahkan ke site link." -ForegroundColor Green }
}
# options bit 1 = USE_NOTIFY (Change Notification antar situs). Bit lain dipertahankan.
$opt = [int]$link.Options
if ($opt -band 1) { Write-Step 'Change Notification sudah aktif' }
else { Set-ADReplicationSiteLink -Identity 'DEFAULTIPSITELINK' -Replace @{ options = ($opt -bor 1) }; Write-Host '  Change Notification diaktifkan.' -ForegroundColor Green }

$script:Step = 'akun SCVMM'
Write-Host "`n[3/4] Akun SCVMM" -ForegroundColor Cyan
foreach ($a in $Accounts.Keys) {
    if (Get-ADUser -Filter "SamAccountName -eq '$a'") { Write-Step "$a sudah ada, dilewati."; continue }
    $pw = Read-Host -AsSecureString "Password untuk VDC\$a"
    New-ADUser -Name $a -SamAccountName $a -AccountPassword $pw -Enabled $true -PasswordNeverExpires $true -Description $Accounts[$a]
    Write-Host "  VDC\$a dibuat." -ForegroundColor Green
}

$script:Step = 'container VMMDKM'
Write-Host "`n[4/4] Container VMMDKM" -ForegroundColor Cyan
if (-not (Get-ADObject -Filter "DistinguishedName -eq '$dkmDn'")) {
    New-ADObject -Name 'VMMDKM' -Type 'container' -Path $domainDn
    Write-Host "  $dkmDn dibuat." -ForegroundColor Green
} else { Write-Step "$dkmDn sudah ada" }
# Full Control (GA) untuk svc-vmm, berlaku ke objek di bawahnya. Menambah izin yang sama dua kali tidak berefek.
& dsacls.exe $dkmDn /G 'VDC\svc-vmm:GA' /I:T | Out-Null
if ($LASTEXITCODE -ne 0) { throw "dsacls gagal memberi izin VDC\svc-vmm pada $dkmDn (kode $LASTEXITCODE)." }
Write-Host '  Izin Full Control untuk VDC\svc-vmm dipastikan.' -ForegroundColor Green

Write-Host "`nSelesai." -ForegroundColor Green
Get-ADReplicationSubnet -Filter * -Properties Site | Format-Table Name, @{ n = 'Site'; e = { ($_.Site -split ',')[0] -replace '^CN=' } }
Write-Host 'Selanjutnya di DC-02: 00-Set-LabIP.ps1 -NewName DC-02, restart, lalu 03-DC02-Add-DomainController.ps1.' -ForegroundColor Yellow
