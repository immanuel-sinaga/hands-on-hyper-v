#Requires -RunAsAdministrator
#Requires -Modules ActiveDirectory
<#
.SYNOPSIS
    Menyiapkan AD Sites & Subnets, akun layanan SCVMM, dan container DKM.

.DESCRIPTION
    - Default-First-Site-Name -> Site-A-DC, tambah Site-B-DRC.
    - Subnet 10.10.10.0/24 -> Site-A-DC, 10.20.20.0/24 -> Site-B-DRC.
    - DEFAULTIPSITELINK mencakup kedua situs + Change Notification (sinkron cepat di lab).
    - Akun VDC\svc-vmm: akun layanan SCVMM (password diminta saat dijalankan).
    - Akun VDC\svc-vmmhost: Run As untuk mengelola host Hyper-V. Harus BERBEDA dari akun layanan:
      VMM menolak akun layanannya sendiri untuk host (Error ID 10421).
    - Container CN=VMMDKM,DC=vdc,DC=lab dengan Full Control untuk svc-vmm.

.NOTES
    Jalankan di: DC-01, setelah forest dibuat dan SEBELUM DC-02 dipromosikan
    (DC-02 harus masuk ke Site-B-DRC).
#>

$ErrorActionPreference = 'Stop'
$domainDn = (Get-ADDomain).DistinguishedName   # DC=vdc,DC=lab

# --- Sites & subnets ---
$defaultSite = Get-ADReplicationSite -Filter "Name -eq 'Default-First-Site-Name'"
if ($defaultSite) {
    Get-ADObject -Identity $defaultSite.DistinguishedName | Rename-ADObject -NewName 'Site-A-DC'
}
if (-not (Get-ADReplicationSite -Filter "Name -eq 'Site-B-DRC'")) {
    New-ADReplicationSite -Name 'Site-B-DRC'
}

New-ADReplicationSubnet -Name '10.10.10.0/24' -Site 'Site-A-DC'  -ErrorAction SilentlyContinue
New-ADReplicationSubnet -Name '10.20.20.0/24' -Site 'Site-B-DRC' -ErrorAction SilentlyContinue

Set-ADReplicationSiteLink -Identity 'DEFAULTIPSITELINK' -SitesIncluded @{ Add = 'Site-B-DRC' }
# options=1 = USE_NOTIFY (Change Notification antar situs)
Set-ADReplicationSiteLink -Identity 'DEFAULTIPSITELINK' -Replace @{ options = 1 }

# --- Akun layanan SCVMM ---
if (-not (Get-ADUser -Filter "SamAccountName -eq 'svc-vmm'")) {
    $pw = Read-Host -AsSecureString 'Password untuk VDC\svc-vmm'
    New-ADUser -Name 'svc-vmm' -SamAccountName 'svc-vmm' -AccountPassword $pw `
        -Enabled $true -PasswordNeverExpires $true -Description 'Akun layanan SCVMM'
}
if (-not (Get-ADUser -Filter "SamAccountName -eq 'svc-vmmhost'")) {
    $pw = Read-Host -AsSecureString 'Password untuk VDC\svc-vmmhost'
    New-ADUser -Name 'svc-vmmhost' -SamAccountName 'svc-vmmhost' -AccountPassword $pw `
        -Enabled $true -PasswordNeverExpires $true -Description 'Run As SCVMM untuk host Hyper-V'
}

# --- Container DKM ---
$dkmDn = "CN=VMMDKM,$domainDn"
if (-not (Get-ADObject -Filter "DistinguishedName -eq '$dkmDn'")) {
    New-ADObject -Name 'VMMDKM' -Type 'container' -Path $domainDn
}
dsacls $dkmDn /G 'VDC\svc-vmm:GA' /I:T | Out-Null

Write-Host 'Sites, subnet, svc-vmm, svc-vmmhost, dan VMMDKM siap.' -ForegroundColor Green
Get-ADReplicationSubnet -Filter * | Format-Table Name, Site
