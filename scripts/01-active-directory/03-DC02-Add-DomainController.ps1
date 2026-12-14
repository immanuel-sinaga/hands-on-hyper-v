#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Mempromosikan DC-02 sebagai domain controller tambahan vdc.lab di Site-B-DRC.

.NOTES
    Jalankan di: DC-02, setelah:
      .\00-Set-LabIP.ps1 -NewName DC-02 -IPAddress 10.20.20.10 -Gateway 10.20.20.1 -Dns 10.10.10.10
    dan restart. RTR-01 harus sudah meneruskan trafik antar situs (ping 10.10.10.10 harus berhasil).
    Kredensial VDC\Administrator dan password DSRM diminta saat dijalankan.
#>

$ErrorActionPreference = 'Stop'

Install-WindowsFeature AD-Domain-Services, DNS -IncludeManagementTools

$cred = Get-Credential -Message 'Akun Domain Admin (VDC\Administrator)'
$dsrm = Read-Host -AsSecureString 'Password DSRM (Safe Mode)'

Install-ADDSDomainController `
    -DomainName 'vdc.lab' `
    -SiteName 'Site-B-DRC' `
    -InstallDns `
    -Credential $cred `
    -SafeModeAdministratorPassword $dsrm `
    -Force

# Setelah DC-02 restart, atur DNS kedua DC (lihat docs/ip-plan.md):
#   Di DC-02: Set-DnsClientServerAddress -InterfaceAlias <nic> -ServerAddresses 10.20.20.10,10.10.10.10
#   Di DC-01: Set-DnsClientServerAddress -InterfaceAlias <nic> -ServerAddresses 10.10.10.10,10.20.20.10
