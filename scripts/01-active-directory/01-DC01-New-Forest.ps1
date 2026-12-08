#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membuat forest baru vdc.lab di DC-01 (AD DS + DNS).

.NOTES
    Jalankan di: DC-01, setelah 00-Set-LabIP.ps1 (IP 10.10.10.10, DNS 127.0.0.1) dan restart.
    Password DSRM diminta saat dijalankan; tidak pernah disimpan di skrip.
    Server restart otomatis setelah promosi.
#>

$ErrorActionPreference = 'Stop'

Install-WindowsFeature AD-Domain-Services, DNS -IncludeManagementTools

$dsrm = Read-Host -AsSecureString 'Password DSRM (Safe Mode)'

Install-ADDSForest `
    -DomainName 'vdc.lab' `
    -DomainNetbiosName 'VDC' `
    -InstallDns `
    -SafeModeAdministratorPassword $dsrm `
    -Force
