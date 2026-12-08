#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Mengaktifkan replikasi asinkron VM-APP-01 dari CLU-SITEA ke HV-DRC-01 (interval 30 detik).

.NOTES
    Jalankan di: HV-NODE-01 sebagai VDC\Administrator, setelah broker dan replica server siap.
    Interval yang tersedia di Hyper-V Replica: 30, 300, atau 900 detik.
#>
param(
    [ValidateSet(30, 300, 900)] [int]$FrequencySec = 30
)

$ErrorActionPreference = 'Stop'
$vm    = 'VM-APP-01'
$owner = (Get-ClusterGroup -Cluster 'CLU-SITEA' -Name $vm).OwnerNode.Name

Enable-VMReplication -ComputerName $owner -VMName $vm `
    -ReplicaServerName 'HV-DRC-01.vdc.lab' `
    -ReplicaServerPort 80 `
    -AuthenticationType Kerberos `
    -ReplicationFrequencySec $FrequencySec

Start-VMInitialReplication -ComputerName $owner -VMName $vm

Get-VMReplication -ComputerName $owner -VMName $vm
