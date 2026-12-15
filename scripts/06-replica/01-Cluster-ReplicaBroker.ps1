#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membuat peran Hyper-V Replica Broker CLU-SITEA-RB (10.10.10.31) di cluster CLU-SITEA.

.DESCRIPTION
    VM di cluster bisa berpindah node. Broker memberi satu nama tetap bagi cluster dalam
    hubungan replikasi, sehingga replikasi tidak putus saat VM-APP-01 dimigrasi.

.NOTES
    Jalankan di: HV-NODE-01 sebagai VDC\Administrator.
#>

$ErrorActionPreference = 'Stop'
$cluster = 'CLU-SITEA'   # hanya untuk keterangan; perintah memakai cluster lokal (tidak bergantung DNS)
$broker  = 'CLU-SITEA-RB'

if (-not (Get-ClusterGroup -Name $broker -ErrorAction SilentlyContinue)) {
    Add-ClusterServerRole -Name $broker -StaticAddress '10.10.10.31' | Out-Null

    Add-ClusterResource -Name 'Virtual Machine Replication Broker' `
        -Type 'Virtual Machine Replication Broker' -Group $broker | Out-Null
    Add-ClusterResourceDependency -Resource 'Virtual Machine Replication Broker' -Provider $broker | Out-Null
}

Start-ClusterGroup -Name $broker | Out-Null
Get-ClusterGroup -Name $broker | Format-Table Name, State, OwnerNode
