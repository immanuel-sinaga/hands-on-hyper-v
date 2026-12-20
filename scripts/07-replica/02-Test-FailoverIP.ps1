#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Gladi resik Uji 4: Test Failover VM-APP-01 di HV-DRC-01 dan cek apakah IP failover
    10.20.20.100 benar-benar diterapkan di dalam Alpine (hv_set_ifconfig lewat KVP).

.DESCRIPTION
    Dijalankan dari laptop (L0) lewat PowerShell Direct ke HV-DRC-01. Tidak mengganggu replikasi:
    Test Failover membuat VM uji sementara dari replika, lalu dihapus lagi dengan Stop-VMFailover.

    Langkah:
      1. Pastikan replikasi sehat.
      2. Set switch untuk VM uji (TestReplicaSwitchName = SET-vSwitch), supaya NIC VM uji tersambung.
      3. Start-VMFailover -AsTest, nyalakan VM uji.
      4. Tunggu sampai Hyper-V melaporkan IP VM uji (dibaca dari dalam guest lewat KVP).
      5. Stop-VMFailover (VM uji dihapus), kecuali -Keep.

    LULUS jika IP yang dilaporkan berisi 10.20.20.100.

.NOTES
    Video       : tidak direkam; gladi resik WAJIB sebelum Scene 8.5 (Uji 4)
    Jalankan di : laptop (L0), PowerShell sebagai Administrator. Meminta password lab (VDC\Administrator).
    Sebelumnya  : 07-replica\01-Setup-Replication.ps1 (Failover TCP/IP 10.20.20.100 di HV-DRC-01)
    Sesudahnya  : uji chaos (Test1-Test4)
    Pemulihan   : jika GAGAL, VM uji dibiarkan menyala: buka konsolnya di HV-DRC-01, login root,
                  cat /var/log/hv_set_ifconfig.log; lalu di HV-DRC-01: Stop-VMFailover -VMName VM-APP-01.
                  Siapkan pengalihan IP manual sebagai cadangan untuk rekaman.

    Gladi resik lain sebelum merekam:
      - RAM node 3 GB: cek RAM bebas di node dengan PerfMon counter
        "Hyper-V Dynamic Memory Balancer\Available Memory", bukan Task Manager.
      - Jangan klik di dalam jendela PowerShell saat skrip berjalan: jika QuickEdit Mode aktif, klik memulai
        seleksi (judul jadi "Select ...") dan skrip berhenti sampai Esc ditekan. Matikan lewat klik kanan judul
        jendela > Properties > Options > hapus centang QuickEdit Mode.
#>
param(
    [int]$TimeoutMin = 5,
    [switch]$Keep
)
$ErrorActionPreference = 'Stop'
$cred = [pscredential]::new('VDC\Administrator', (Read-Host -AsSecureString 'Password lab'))

$keepTest = $Keep.IsPresent   # dihitung di sini: '[bool]$Keep' di daftar argumen dibaca sebagai teks, bukan boolean
Invoke-Command -VMName 'HV-DRC-01' -Credential $cred -ArgumentList $TimeoutMin, $keepTest -ScriptBlock {
    param($timeoutMin, $keep)
    $ErrorActionPreference = 'Stop'
    $vm = 'VM-APP-01'

    $r = Get-VMReplication -VMName $vm
    "Replikasi: State=$($r.State) Health=$($r.Health)"
    if ("$($r.Health)" -ne 'Normal') {
        throw ("Replikasi belum Normal (State=$($r.State), Health=$($r.Health)). Perbaiki: di node pemilik VM-APP-01 " +
               "(Get-ClusterGroup VM-APP-01): Resume-VMReplication -VMName VM-APP-01 jika State Error/Suspended, " +
               "atau Resume-VMReplication -VMName VM-APP-01 -Resynchronize jika WaitingForStartResynchronize; tunggu Normal, lalu ulangi.")
    }

    Get-VMNetworkAdapter -VMName $vm | Set-VMNetworkAdapter -TestReplicaSwitchName 'SET-vSwitch'
    Get-VMNetworkAdapterFailoverConfiguration -VMName $vm | Format-List IPv4Address, IPv4SubnetMask, IPv4DefaultGateway, IPv4PreferredDNSServer

    $before = (Get-VM).Name
    Start-VMFailover -VMName $vm -AsTest -Confirm:$false | Out-Null
    $test = Get-VM | Where-Object { $_.Name -notin $before } | Select-Object -First 1
    if (-not $test) { throw 'VM uji tidak ditemukan setelah Start-VMFailover -AsTest.' }
    "VM uji: $($test.Name)"
    Get-VMNetworkAdapter -VMName $test.Name | Where-Object { -not $_.SwitchName } | Connect-VMNetworkAdapter -SwitchName 'SET-vSwitch'
    Start-VM -Name $test.Name

    $deadline = (Get-Date).AddMinutes($timeoutMin); $ips = @()
    while ((Get-Date) -lt $deadline) {
        $ips = @((Get-VMNetworkAdapter -VMName $test.Name).IPAddresses | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' })
        if ($ips -contains '10.20.20.100') { break }
        Start-Sleep 10
    }
    "IP yang dilaporkan VM uji: $(if ($ips) { $ips -join ', ' } else { '(belum ada)' })"
    $pass = $ips -contains '10.20.20.100'
    if ($pass) { 'HASIL: LULUS - IP failover diterapkan di dalam Alpine.' }
    else { "HASIL: GAGAL - IP failover tidak terlihat. VM uji dibiarkan menyala untuk diperiksa: buka konsol '$($test.Name)' di HV-DRC-01, login root, lalu: cat /var/log/hv_set_ifconfig.log" }

    if ($pass -and -not $keep) {
        Stop-VMFailover -VMName $vm
        'Test Failover dihentikan; VM uji dihapus.'
    } else {
        "VM uji dibiarkan (-Keep). Hentikan nanti dengan: Stop-VMFailover -VMName $vm"
    }
}
