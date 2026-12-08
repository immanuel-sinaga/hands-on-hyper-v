#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Persiapan host Hyper-V setelah join domain.

.DESCRIPTION
    - VDC\svc-vmm menjadi Local Admin (syarat SCVMM).
    - Server Manager tidak dibuka otomatis saat logon (hemat RAM di node 3 GB).

.NOTES
    Jalankan di: HV-NODE-01, HV-NODE-02, HV-DRC-01 (login sebagai VDC\Administrator).
#>

$ErrorActionPreference = 'Stop'

if (-not (Get-LocalGroupMember -Group 'Administrators' | Where-Object Name -eq 'VDC\svc-vmm')) {
    Add-LocalGroupMember -Group 'Administrators' -Member 'VDC\svc-vmm'
}

Get-ScheduledTask -TaskName 'ServerManager' -ErrorAction SilentlyContinue |
    Disable-ScheduledTask | Out-Null

Write-Host "$env:COMPUTERNAME siap dikelola SCVMM." -ForegroundColor Green
