#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Persiapan host Hyper-V setelah join domain.

.DESCRIPTION
    - VDC\svc-vmmhost (Run As SCVMM untuk host) dan VDC\svc-vmm menjadi Local Admin.
      VMM mengelola host dengan svc-vmmhost; svc-vmm tetap admin seperti konfigurasi yang sudah diuji.
    - Server Manager tidak dibuka otomatis saat logon (hemat RAM di node 3 GB).

.NOTES
    Jalankan di: HV-NODE-01, HV-NODE-02, HV-DRC-01 (login sebagai VDC\Administrator).
#>

$ErrorActionPreference = 'Stop'

foreach ($m in 'VDC\svc-vmmhost', 'VDC\svc-vmm') {
    if (-not (Get-LocalGroupMember -Group 'Administrators' | Where-Object Name -eq $m)) {
        Add-LocalGroupMember -Group 'Administrators' -Member $m
    }
}

Get-ScheduledTask -TaskName 'ServerManager' -ErrorAction SilentlyContinue |
    Disable-ScheduledTask | Out-Null

Write-Host "$env:COMPUTERNAME siap dikelola SCVMM." -ForegroundColor Green
