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
$cluster = 'CLU-SITEA'
$broker  = 'CLU-SITEA-RB'

if (-not (Get-ClusterGroup -Cluster $cluster -Name $broker -ErrorAction SilentlyContinue)) {
    Add-ClusterServerRole -Cluster $cluster -Name $broker -StaticAddress '10.10.10.31' | Out-Null

    Add-ClusterResource -Cluster $cluster -Name 'Virtual Machine Replication Broker' `
        -Type 'Virtual Machine Replication Broker' -Group $broker | Out-Null
    Add-ClusterResourceDependency -Cluster $cluster -Resource 'Virtual Machine Replication Broker' -Provider $broker | Out-Null
}

Start-ClusterGroup -Cluster $cluster -Name $broker | Out-Null
Get-ClusterGroup -Cluster $cluster -Name $broker | Format-Table Name, State, OwnerNode
