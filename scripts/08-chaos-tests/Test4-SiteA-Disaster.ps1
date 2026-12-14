#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Uji 4 - Bencana total Site A + Unplanned Failover ke HV-DRC-01.

.DESCRIPTION
    Tiga bagian, dijalankan di mesin berbeda:

    Bagian 1 (laptop L0):  -Step Isolate
        Simulasi "Site A padam": putus NIC Site A di RTR-01 LALU matikan paksa (Turn Off)
        DC-01, HV-NODE-01, HV-NODE-02. Dengan begitu VM-APP-01 asli di Site A benar-benar
        mati, sehingga tidak ada dua salinan VM yang hidup bersamaan, dan RAM laptop lega.
        Pakai -KeepSiteARunning jika hanya ingin mensimulasikan putusnya link antar situs
        (VM asli tetap hidup di Site A; narasikan sebagai "WAN putus", bukan "Site A padam").

    Bagian 2 (HV-DRC-01):   -Step Failover
        Start-VMFailover + Start-VM pada replika VM-APP-01. VM boot di Site B dan
        hv_set_ifconfig menerapkan IP failover 10.20.20.100 (dari 04-DRC-FailoverIP.ps1).

    Bagian 3 (HV-DRC-01):   -Step Commit
        Complete-VMFailover: mengunci hasil failover (recovery point lain dihapus).

    Selama uji, SCVMM-01 dan DC-02 di Site B tetap hidup.
#>
param(
    [Parameter(Mandatory)]
    [ValidateSet('Isolate', 'Failover', 'Commit')]
    [string]$Step,
    [switch]$KeepSiteARunning
)

$ErrorActionPreference = 'Stop'
$vm = 'VM-APP-01'
$siteA = 'HV-NODE-01', 'HV-NODE-02', 'DC-01'

switch ($Step) {
    'Isolate' {
        Write-Host 'Memutus NIC SiteA di RTR-01...' -ForegroundColor Red
        Disconnect-VMNetworkAdapter -VMName 'RTR-01' -Name 'SiteA'
        if (-not $KeepSiteARunning) {
            Write-Host "Mematikan paksa Site A: $($siteA -join ', ')..." -ForegroundColor Red
            # Lewati VM yang sudah mati (mis. HV-NODE-02 setelah Uji 3) agar DC-01 tetap ikut dimatikan.
            foreach ($name in $siteA) {
                if ((Get-VM -Name $name).State -eq 'Off') {
                    Write-Host "$name sudah mati, dilewati." -ForegroundColor DarkGray
                } else {
                    Stop-VM -Name $name -TurnOff -Force
                }
            }
        }
        $state = if ($KeepSiteARunning) { 'Link antar situs putus (Site A masih hidup)' } else { 'Site A padam' }
        Write-Host "$state. Lanjutkan -Step Failover di HV-DRC-01." -ForegroundColor Yellow
        Write-Host 'Pulihkan nanti: lihat "Pemulihan setelah uji" di docs/chaos-tests.md'
    }
    'Failover' {
        Write-Host "Unplanned Failover $vm di $env:COMPUTERNAME..." -ForegroundColor Red
        Start-VMFailover -VMName $vm -Confirm:$false
        Start-VM -Name $vm
        Write-Host 'Cek dari SCVMM-01 atau DC-02: ping 10.20.20.100 dan http://10.20.20.100' -ForegroundColor Green
        Write-Host 'Jika sudah benar, jalankan -Step Commit.' -ForegroundColor Yellow
    }
    'Commit' {
        Complete-VMFailover -VMName $vm -Confirm:$false
        Write-Host 'Failover dikonfirmasi. Titik pemulihan lain dihapus.' -ForegroundColor Green
    }
}
