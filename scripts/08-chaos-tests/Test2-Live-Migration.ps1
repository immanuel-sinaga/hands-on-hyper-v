#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Uji 2 - Live Migration: pindahkan VM-APP-01 ke node lain saat berjalan.

.DESCRIPTION
    Sebelum menjalankan: dari DC-01 jalankan  ping -t 10.10.10.100  dan buka
    http://10.10.10.100 di browser DC-01.
    Hasil yang diharapkan: ping dan web tetap jalan. Di akhir migrasi VM dijeda sesaat
    (blackout) saat sisa memori disalin, jadi 0-1 ping bisa hilang; koneksi TCP bertahan.

.NOTES
    Jalankan di: HV-NODE-01 atau HV-NODE-02 sebagai VDC\Administrator.
    Tanpa -TargetNode, VM dipindah ke node yang saat ini BUKAN pemiliknya.
#>
param(
    [string]$TargetNode
)

$ErrorActionPreference = 'Stop'
# Cluster lokal (node ini anggotanya): tidak bergantung pada DNS untuk nama CLU-SITEA.
$group = Get-ClusterGroup -Name 'VM-APP-01'

if (-not $TargetNode) {
    $TargetNode = (Get-ClusterNode | Where-Object Name -ne $group.OwnerNode.Name | Select-Object -First 1).Name
}

Write-Host "VM-APP-01: $($group.OwnerNode.Name) -> $TargetNode (Live)" -ForegroundColor Cyan
Move-ClusterVirtualMachineRole -Name 'VM-APP-01' -Node $TargetNode -MigrationType Live

Get-ClusterGroup -Name 'VM-APP-01' | Format-Table Name, OwnerNode, State
