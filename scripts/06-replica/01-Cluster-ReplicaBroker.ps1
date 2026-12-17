#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membuat peran Hyper-V Replica Broker CLU-SITEA-RB (10.10.10.31) di cluster CLU-SITEA dan
    menjadikan cluster Replica Server (arah balik: HV-DRC-01 -> CLU-SITEA).

.DESCRIPTION
    VM di cluster bisa berpindah node. Broker memberi satu nama tetap bagi cluster dalam
    hubungan replikasi, sehingga replikasi tidak putus saat VM-APP-01 dimigrasi.

    Cluster juga dijadikan Replica Server (Kerberos/HTTP port 80, simpan di CSV, terima dari server
    terautentikasi mana pun) dengan aturan firewall di kedua node. Dengan begitu replikasi bisa dua arah:
    setelah failover ke HV-DRC-01, Reverse Replication bisa mengarah ke CLU-SITEA-RB.vdc.lab untuk failback.
    Microsoft: untuk failback, primary dan replica sama-sama harus dikonfigurasi untuk replikasi.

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

# --- Cluster sebagai Replica Server (arah balik) ---
# Penyimpanan replika harus bisa diakses semua node: CSV.
$store = 'C:\ClusterStorage\Volume1\Replica'
New-Item -ItemType Directory -Path $store -Force | Out-Null
$settings = @{
    ReplicationEnabled              = $true
    AllowedAuthenticationType       = 'Kerberos'
    KerberosAuthenticationPort      = 80
    ReplicationAllowedFromAnyServer = $true
    DefaultStorageLocation          = $store
}
Set-VMReplicationServer @settings
foreach ($n in (Get-ClusterNode).Name) {
    Invoke-Command -ComputerName $n { Enable-NetFirewallRule -DisplayName 'Hyper-V Replica HTTP Listener (TCP-In)' }
    # Cek di setiap node; jika belum aktif di node itu, atur langsung di node tersebut.
    $s = Get-VMReplicationServer -ComputerName $n
    if (-not $s.ReplicationEnabled) { Set-VMReplicationServer -ComputerName $n @settings; $s = Get-VMReplicationServer -ComputerName $n }
    '{0}: ReplicationEnabled={1}, Auth={2}, Port={3}, AnyServer={4}, Store={5}' -f $n, $s.ReplicationEnabled,
        $s.AllowedAuthenticationType, $s.KerberosAuthenticationPort, $s.ReplicationAllowedFromAnyServer, $s.DefaultStorageLocation
}
