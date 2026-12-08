#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Mengatur IP failover VM-APP-01 di Site B (10.20.20.100) pada VM replika.

.DESCRIPTION
    Saat failover, Hyper-V mengirim pengaturan ini ke guest lewat KVP.
    Alpine TIDAK menerapkannya sendiri: VM-APP-01 butuh skrip hv_set_ifconfig
    (scripts/07-alpine/hv_set_ifconfig). Uji sebelum merekam.

.NOTES
    Jalankan di: HV-DRC-01, setelah replikasi awal selesai (VM replika sudah ada).
#>

$ErrorActionPreference = 'Stop'
$vm = 'VM-APP-01'

# Pastikan NIC VM replika terhubung ke switch di HV-DRC-01.
Get-VMNetworkAdapter -VMName $vm | Where-Object { -not $_.SwitchName } |
    Connect-VMNetworkAdapter -SwitchName 'SET-vSwitch'

Set-VMNetworkAdapterFailoverConfiguration -VMName $vm `
    -IPv4Address '10.20.20.100' `
    -IPv4SubnetMask '255.255.255.0' `
    -IPv4DefaultGateway '10.20.20.1' `
    -IPv4PreferredDNSServer '10.20.20.10'

Get-VMNetworkAdapterFailoverConfiguration -VMName $vm
