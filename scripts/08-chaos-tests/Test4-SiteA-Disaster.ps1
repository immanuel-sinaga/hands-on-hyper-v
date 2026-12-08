#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Uji 4 - Bencana total Site A + Unplanned Failover ke HV-DRC-01.

.DESCRIPTION
    Dua bagian, dijalankan di mesin berbeda:

    Bagian 1 (laptop L0):  -Step Isolate
        Putus NIC Site A di RTR-01 (Site A terisolasi). Opsional: -PowerOffSiteA
        untuk mematikan DC-01, HV-NODE-01, HV-NODE-02 sekaligus.

    Bagian 2 (HV-DRC-01):   -Step Failover
        Start-VMFailover + Start-VM pada replika VM-APP-01. VM boot di Site B dan,
        jika hv_set_ifconfig bekerja, memakai 10.20.20.100.

    Setelah yakin VM berjalan baik:  -Step Commit  (di HV-DRC-01) untuk Complete-VMFailover.

    Selama uji, SCVMM-01 dan DC-02 di Site B tetap hidup.
#>
param(
    [Parameter(Mandatory)]
    [ValidateSet('Isolate', 'Failover', 'Commit')]
    [string]$Step,
    [switch]$PowerOffSiteA
)

$ErrorActionPreference = 'Stop'
$vm = 'VM-APP-01'

switch ($Step) {
    'Isolate' {
        Write-Host 'Memutus NIC SiteA di RTR-01...' -ForegroundColor Red
        Disconnect-VMNetworkAdapter -VMName 'RTR-01' -Name 'SiteA'
        if ($PowerOffSiteA) {
            'HV-NODE-01', 'HV-NODE-02', 'DC-01' | ForEach-Object { Stop-VM -Name $_ -TurnOff -Force }
        }
        Write-Host 'Site A terputus. Lanjutkan -Step Failover di HV-DRC-01.' -ForegroundColor Yellow
        Write-Host "Pulihkan nanti: Connect-VMNetworkAdapter -VMName RTR-01 -Name SiteA -SwitchName vSW-SiteA"
    }
    'Failover' {
        Write-Host "Unplanned Failover $vm di $env:COMPUTERNAME..." -ForegroundColor Red
        Start-VMFailover -VMName $vm -Confirm:$false
        Start-VM -Name $vm
        Write-Host 'Cek dari SCVMM-01 atau DC-02: ping 10.20.20.100 dan http://10.20.20.100' -ForegroundColor Green
    }
    'Commit' {
        Complete-VMFailover -VMName $vm -Confirm:$false
        Write-Host 'Failover dikonfirmasi. Titik pemulihan lain dihapus.' -ForegroundColor Green
    }
}
