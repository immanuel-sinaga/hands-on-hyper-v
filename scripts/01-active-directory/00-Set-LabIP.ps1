#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Memberi IP statis, gateway, DNS, dan nama komputer pada VM Windows di lab.

.EXAMPLE
    # Di DC-01 (DNS sementara ke dirinya sendiri sebelum forest dibuat):
    .\00-Set-LabIP.ps1 -NewName DC-01 -IPAddress 10.10.10.10 -Gateway 10.10.10.1 -Dns 127.0.0.1

.EXAMPLE
    # Di host Hyper-V SETELAH SET-vSwitch dibuat (IP dipasang di vNIC host):
    .\00-Set-LabIP.ps1 -NewName HV-NODE-01 -InterfaceAlias 'vEthernet (SET-vSwitch)' `
        -IPAddress 10.10.10.21 -Gateway 10.10.10.1 -Dns 10.10.10.10,10.20.20.10

.NOTES
    Jalankan di: VM yang dikonfigurasi. Lihat docs/ip-plan.md untuk semua nilai.
#>
param(
    [Parameter(Mandatory)] [string]$IPAddress,
    [Parameter(Mandatory)] [string]$Gateway,
    [Parameter(Mandatory)] [string[]]$Dns,
    [int]$PrefixLength = 24,
    [string]$InterfaceAlias,      # kosong = adapter fisik pertama yang Up
    [string]$NewName              # kosong = nama tidak diubah
)

$ErrorActionPreference = 'Stop'

if (-not $InterfaceAlias) {
    $InterfaceAlias = (Get-NetAdapter | Where-Object Status -eq 'Up' | Sort-Object ifIndex | Select-Object -First 1).Name
}
Write-Host "Mengatur $InterfaceAlias -> $IPAddress/$PrefixLength" -ForegroundColor Cyan

Set-NetIPInterface -InterfaceAlias $InterfaceAlias -Dhcp Disabled
Get-NetIPAddress -InterfaceAlias $InterfaceAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Remove-NetIPAddress -Confirm:$false
Get-NetRoute -InterfaceAlias $InterfaceAlias -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
    Remove-NetRoute -Confirm:$false

New-NetIPAddress -InterfaceAlias $InterfaceAlias -IPAddress $IPAddress -PrefixLength $PrefixLength -DefaultGateway $Gateway | Out-Null
Set-DnsClientServerAddress -InterfaceAlias $InterfaceAlias -ServerAddresses $Dns

if ($NewName -and $env:COMPUTERNAME -ne $NewName) {
    Rename-Computer -NewName $NewName -Force
    Write-Host "Nama diganti ke $NewName. Restart diperlukan." -ForegroundColor Yellow
}
