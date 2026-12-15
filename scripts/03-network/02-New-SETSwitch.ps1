#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membuat SET-vSwitch (Switch Embedded Teaming) dari Uplink-1 + Uplink-2,
    lalu memberi IP pada vNIC host (vEthernet (SET-vSwitch)).

.EXAMPLE
    # HV-NODE-01
    .\02-New-SETSwitch.ps1 -NewName HV-NODE-01 -IPAddress 10.10.10.21 -Gateway 10.10.10.1 -Dns 10.10.10.10,10.20.20.10
    # HV-NODE-02
    .\02-New-SETSwitch.ps1 -NewName HV-NODE-02 -IPAddress 10.10.10.22 -Gateway 10.10.10.1 -Dns 10.10.10.10,10.20.20.10
    # HV-DRC-01
    .\02-New-SETSwitch.ps1 -NewName HV-DRC-01  -IPAddress 10.20.20.21 -Gateway 10.20.20.1 -Dns 10.20.20.10,10.10.10.10

.NOTES
    Jalankan di: host Hyper-V nested, setelah 01-HyperVHost-Install-Role.ps1 dan restart.
    Koneksi jaringan putus sebentar saat switch dibuat; jalankan dari konsol VM (VMConnect).
#>
param(
    [Parameter(Mandatory)] [string]$NewName,
    [Parameter(Mandatory)] [string]$IPAddress,
    [Parameter(Mandatory)] [string]$Gateway,
    [Parameter(Mandatory)] [string[]]$Dns
)

$ErrorActionPreference = 'Stop'

# Setelah restart role Hyper-V, layanan vmms bisa sudah jalan sebelum antarmuka WMI Hyper-V siap;
# New-VMSwitch lalu gagal ("could not access an expected WMI class"). Tunggu sampai WMI menjawab (maks. 10 menit).
$ready = $false
for ($i = 0; $i -lt 60 -and -not $ready; $i++) {
    try { Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemManagementService -ErrorAction Stop | Out-Null; $ready = $true }
    catch { if ($i -eq 0) { Write-Host 'Menunggu Hyper-V siap...' -ForegroundColor Yellow }; Start-Sleep 10 }
}
if (-not $ready) { throw 'Hyper-V belum siap setelah 10 menit. Restart host ini lalu jalankan lagi.' }

if (-not (Get-VMSwitch -Name 'SET-vSwitch' -ErrorAction SilentlyContinue)) {
    New-VMSwitch -Name 'SET-vSwitch' `
        -NetAdapterName 'Uplink-1', 'Uplink-2' `
        -EnableEmbeddedTeaming $true `
        -AllowManagementOS $true | Out-Null
}

# Mode distribusi: Dynamic. Default SET berbeda antar versi Windows Server, jadi diset eksplisit.
Set-VMSwitchTeam -Name 'SET-vSwitch' -LoadBalancingAlgorithm Dynamic

Get-VMSwitchTeam -Name 'SET-vSwitch' | Format-List Name, NetAdapterInterfaceDescription, TeamingMode, LoadBalancingAlgorithm

& "$PSScriptRoot\..\01-active-directory\00-Set-LabIP.ps1" `
    -NewName $NewName `
    -InterfaceAlias 'vEthernet (SET-vSwitch)' `
    -IPAddress $IPAddress -Gateway $Gateway -Dns $Dns

Write-Host 'Restart, lalu join domain dengan 01-active-directory\04-Join-Domain.ps1.' -ForegroundColor Yellow
