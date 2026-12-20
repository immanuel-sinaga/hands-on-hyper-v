#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Langkah pertama di host Hyper-V nested: beri nama NIC sesuai nama di laptop
    (Uplink-1, Uplink-2), lalu instal role Hyper-V (+ restart).

.NOTES
    Jalankan di: HV-NODE-01, HV-NODE-02, HV-DRC-01 (sebelum join domain).
    Syarat dari laptop (00-host/00-Setup-Lab.ps1): nested virtualization, MAC spoofing,
    dan DeviceNaming On pada kedua NIC.
#>

$ErrorActionPreference = 'Stop'

# DeviceNaming membuat nama NIC dari laptop terbaca di properti lanjutan adapter.
foreach ($adapter in Get-NetAdapter -Physical) {
    $hvName = (Get-NetAdapterAdvancedProperty -Name $adapter.Name -DisplayName 'Hyper-V Network Adapter Name' -ErrorAction SilentlyContinue).DisplayValue
    if ($hvName -and $adapter.Name -ne $hvName) {
        Rename-NetAdapter -Name $adapter.Name -NewName $hvName
        Write-Host "$($adapter.Name) -> $hvName"
    }
}

$missing = 'Uplink-1', 'Uplink-2' | Where-Object { -not (Get-NetAdapter -Name $_ -ErrorAction SilentlyContinue) }
if ($missing) {
    throw "Adapter tidak ditemukan: $($missing -join ', '). Cek DeviceNaming di laptop (Set-VMNetworkAdapter -DeviceNaming On)."
}

Install-WindowsFeature Hyper-V -IncludeManagementTools -Restart
