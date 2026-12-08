#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Menggabungkan server ke domain vdc.lab lalu restart.

.NOTES
    Jalankan di: server anggota (HV-NODE-01, HV-NODE-02, HV-DRC-01, SCVMM-01),
    setelah IP & DNS diatur (00-Set-LabIP.ps1).
    Untuk host Hyper-V, setelah restart lanjutkan dengan 05-HyperVHost-PostJoin.ps1.
#>

$ErrorActionPreference = 'Stop'

$cred = Get-Credential -Message 'Akun Domain Admin (VDC\Administrator)'
Add-Computer -DomainName 'vdc.lab' -Credential $cred
Restart-Computer -Force
