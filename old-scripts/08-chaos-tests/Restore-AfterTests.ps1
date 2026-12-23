#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Memulihkan lab setelah uji chaos: Site A disambung dan dinyalakan lagi, lalu Hyper-V Replica dikembalikan
    ke Replicating / Normal. Dijalankan dari laptop.

.DESCRIPTION
    Kapan dipakai:
      - Setelah Uji 3 (node crash), SEBELUM Uji 4: replikasi biasanya perlu dilanjutkan/diresinkronisasi.
      - Setelah gladi Uji 4 yang TIDAK di-commit: failover di HV-DRC-01 dibatalkan (Stop-VMFailover) dan
        VM-APP-01 kembali berjalan dari Site A.
      - Setelah Uji 4 yang SUDAH di-commit: Site B sekarang rumah VM-APP-01. Skrip hanya menyambung dan
        menyalakan Site A; salinan lama di Site A dimatikan HANYA jika -StopSiteACopy diberikan (agar tidak ada
        dua VM-APP-01 hidup bersamaan). Kembali ke Site A (failback) di luar cakupan video: Reverse Replication
        ke CLU-SITEA-RB.vdc.lab (port 80, Kerberos), lalu Planned Failover. Catatan IP: hv_set_ifconfig menulis
        10.20.20.100 secara permanen; saat kembali ke Site A, atur Failover TCP/IP 10.10.10.100 (gateway
        10.10.10.1, DNS 10.10.10.10) pada replika di sisi cluster setelah Reverse Replication.

    Langkah (setiap langkah melapor "sudah sesuai" atau apa yang dikerjakan):
      1. RTR-01: NIC SiteA disambung ke vSW-SiteA jika terputus.
      2. DC-01, HV-NODE-01, HV-NODE-02 dinyalakan jika mati; tunggu kedua node Up di cluster.
      3. Status replika di HV-DRC-01 menentukan jalur (lihat di atas).
      4. Replikasi di node pemilik VM-APP-01, sesuai State:
           Error / Suspended               -> Resume-VMReplication
           WaitingForStartResynchronize    -> Resume-VMReplication -Resynchronize
           Resynchronizing / initial copy  -> tunggu
           Replicating dan Health Normal   -> selesai
         Diulang sampai Normal atau batas waktu (-TimeoutMin). State lain: berhenti dan menjelaskan.

    Semua perintah ke VM lewat PowerShell Direct (password VDC\Administrator diminta di awal).

.NOTES
    Video       : tidak direkam (pemulihan di luar kamera)
    Jalankan di : laptop (L0), PowerShell sebagai Administrator
    Sebelumnya  : Test3-Node-Hard-Crash.ps1 atau Test4-SiteA-Disaster.ps1
    Sesudahnya  : uji berikutnya, atau rekaman ulang
    Pemulihan   : langkah manual yang sama ada di DESCRIPTION
#>
param(
    [switch]$StopSiteACopy,
    [int]$TimeoutMin = 20
)

$ErrorActionPreference = 'Stop'
$script:Step = 'pemeriksaan'
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Setelah penyebabnya diperbaiki, jalankan skrip ini lagi; yang sudah sesuai dilewati.' -ForegroundColor Yellow
    break
}
function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }
function Stop-WithProblem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    Write-Host "`n[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix" -ForegroundColor Red
    exit 1
}
$Vm = 'VM-APP-01'
$SiteA = 'DC-01', 'HV-NODE-01', 'HV-NODE-02'

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
foreach ($n in @('RTR-01', 'HV-DRC-01', 'DC-02') + $SiteA) {
    if (-not (Get-VM -Name $n -ErrorAction SilentlyContinue)) {
        Stop-WithProblem 'VM lab' "$n tidak ada di mesin ini" 'laptop (L0) dengan semua VM lab' 'jalankan skrip ini di laptop'
    }
}
foreach ($n in 'HV-DRC-01', 'DC-02') {
    if ("$((Get-VM -Name $n).State)" -ne 'Running') { Stop-WithProblem $n "$((Get-VM -Name $n).State)" 'Running' "Start-VM -Name $n, tunggu siap, lalu ulangi" }
}
$sec  = Read-Host -AsSecureString 'Password lab (VDC\Administrator)'
$Cred = [pscredential]::new('VDC\Administrator', $sec)
function Invoke-VM([string]$Name, [scriptblock]$Block, [object[]]$Args2 = @()) {
    Invoke-Command -VMName $Name -Credential $script:Cred -ScriptBlock $Block -ArgumentList $Args2 -ErrorAction Stop
}
function Wait-Until([string]$Label, [scriptblock]$Test, [int]$Minutes) {
    $deadline = (Get-Date).AddMinutes($Minutes)
    while ((Get-Date) -lt $deadline) { try { if (& $Test) { return $true } } catch { }; Start-Sleep 15 }
    Write-Warning "$Label belum tercapai setelah $Minutes menit."; $false
}
try { Invoke-VM 'HV-DRC-01' { 1 } | Out-Null }
catch { Stop-WithProblem 'Login PowerShell Direct ke HV-DRC-01' 'gagal' 'berhasil' 'periksa password VDC\Administrator, lalu ulangi' }
Write-Host '  Semua pemeriksaan lulus.' -ForegroundColor Green

# ================================================================= 1-2. SITE A
$script:Step = 'menyambung dan menyalakan Site A'
Write-Host "`n[1/4] Site A" -ForegroundColor Cyan
$nic = Get-VMNetworkAdapter -VMName 'RTR-01' -Name 'SiteA'
if ($nic.SwitchName -eq 'vSW-SiteA') { Write-Step 'NIC SiteA di RTR-01 sudah terhubung' }
else { Connect-VMNetworkAdapter -VMName 'RTR-01' -Name 'SiteA' -SwitchName 'vSW-SiteA'; Write-Host '  NIC SiteA di RTR-01 disambung ke vSW-SiteA.' -ForegroundColor Green }
foreach ($n in $SiteA) {
    if ("$((Get-VM -Name $n).State)" -eq 'Running') { Write-Step "$n sudah berjalan" }
    else { Start-VM -Name $n; Write-Host "  $n dinyalakan." -ForegroundColor Green }
}
Write-Host '  Menunggu kedua node Up di cluster...' -ForegroundColor Gray
$up = Wait-Until 'Kedua node Up' {
    $states = Invoke-VM 'HV-NODE-01' { Get-ClusterNode | ForEach-Object { "$($_.State)" } }
    @($states | Where-Object { $_ -ne 'Up' }).Count -eq 0 -and @($states).Count -eq 2
} $TimeoutMin
if (-not $up) { Stop-WithProblem 'Node cluster' 'belum Up' 'kedua node Up' 'cek Failover Cluster Manager; nyalakan node yang belum Up, lalu jalankan skrip ini lagi' }
Write-Step 'kedua node Up'

# ================================================================= 3. STATUS REPLIKA DI SITE B
$script:Step = 'status replika di HV-DRC-01'
Write-Host "`n[2/4] Status replika di HV-DRC-01" -ForegroundColor Cyan
$drc = Invoke-VM 'HV-DRC-01' { param($v) $r = Get-VMReplication -VMName $v -ErrorAction SilentlyContinue; $m = Get-VM -Name $v -ErrorAction SilentlyContinue
    [pscustomobject]@{ State = "$($r.State)"; Mode = "$($r.Mode)"; VmState = "$($m.State)" } } @($Vm)
Write-Step "replika: State $($drc.State), Mode $($drc.Mode), VM $($drc.VmState)"
$group = Invoke-VM 'HV-NODE-01' { param($v) $g = Get-ClusterGroup -Name $v; [pscustomobject]@{ State = "$($g.State)"; Owner = "$($g.OwnerNode.Name)" } } @($Vm)

if ($drc.State -eq 'FailedOverWaitingCompletion') {
    # Uji 4 belum di-commit (gladi): batalkan failover, Site A kembali menjadi rumah VM-APP-01.
    $script:Step = 'membatalkan failover (gladi)'
    Invoke-VM 'HV-DRC-01' { param($v) if ((Get-VM -Name $v).State -ne 'Off') { Stop-VM -Name $v -TurnOff -Force }; Stop-VMFailover -VMName $v -Confirm:$false } @($Vm)
    Write-Host '  Failover di HV-DRC-01 dibatalkan (Stop-VMFailover); replika kembali menunggu.' -ForegroundColor Green
} elseif ($drc.VmState -eq 'Running' -and $drc.State -ne 'Replicating') {
    # Uji 4 sudah di-commit: VM-APP-01 hidup di Site B.
    Write-Host '  Uji 4 sudah di-commit: VM-APP-01 sekarang berjalan di HV-DRC-01 (Site B).' -ForegroundColor Yellow
    if ($group.State -eq 'Online') {
        if ($StopSiteACopy) {
            Invoke-VM 'HV-NODE-01' { param($v) Stop-ClusterGroup -Name $v | Out-Null } @($Vm)
            Write-Host '  Salinan lama VM-APP-01 di Site A dimatikan (Stop-ClusterGroup).' -ForegroundColor Green
        } else {
            Stop-WithProblem 'Salinan VM-APP-01 di Site A' 'Online (dua VM-APP-01 hidup bersamaan)' 'mati' `
                'jalankan lagi dengan -StopSiteACopy, atau di node: Stop-ClusterGroup VM-APP-01'
        }
    }
    Write-Host '  Failback (kembali ke Site A) di luar cakupan video: Reverse Replication ke CLU-SITEA-RB.vdc.lab, lalu Planned Failover.' -ForegroundColor Yellow
    Write-Host '  Lihat DESCRIPTION skrip ini untuk catatan IP saat failback.' -ForegroundColor Yellow
    exit 0
} else { Write-Step 'tidak ada failover aktif' }

# ================================================================= 4. REPLIKASI DI NODE PEMILIK
$script:Step = 'memulihkan replikasi'
Write-Host "`n[3/4] Peran VM-APP-01 di cluster" -ForegroundColor Cyan
$group = Invoke-VM 'HV-NODE-01' { param($v) $g = Get-ClusterGroup -Name $v; if ($g.State -ne 'Online') { Start-ClusterGroup -Name $v | Out-Null; $g = Get-ClusterGroup -Name $v; $started = $true }
    [pscustomobject]@{ State = "$($g.State)"; Owner = "$($g.OwnerNode.Name)"; Started = [bool]$started } } @($Vm)
if ($group.Started) { Write-Host "  VM-APP-01 dinyalakan di $($group.Owner)." -ForegroundColor Green } else { Write-Step "VM-APP-01 Online di $($group.Owner)" }

Write-Host "`n[4/4] Replikasi di $($group.Owner)" -ForegroundColor Cyan
$deadline = (Get-Date).AddMinutes($TimeoutMin)
do {
    $r = Invoke-VM $group.Owner { param($v) $x = Get-VMReplication -VMName $v; [pscustomobject]@{ State = "$($x.State)"; Health = "$($x.Health)" } } @($Vm)
    Write-Step "State $($r.State), Health $($r.Health)"
    switch ($r.State) {
        { $_ -in 'Error', 'Suspended' } {
            Invoke-VM $group.Owner { param($v) Resume-VMReplication -VMName $v } @($Vm)
            Write-Host '  Resume-VMReplication.' -ForegroundColor Green
        }
        'WaitingForStartResynchronize' {
            Invoke-VM $group.Owner { param($v) Resume-VMReplication -VMName $v -Resynchronize } @($Vm)
            Write-Host '  Resume-VMReplication -Resynchronize.' -ForegroundColor Green
        }
        { $_ -in 'Resynchronizing', 'InitialReplicationInProgress', 'ReadyForInitialReplication', 'Replicating' } { }
        default {
            Stop-WithProblem "Replikasi $Vm" $r.State 'Replicating / Normal' 'periksa di Hyper-V Manager node pemilik > VM-APP-01 > Replication > View Replication Health'
        }
    }
    if ($r.State -eq 'Replicating' -and $r.Health -eq 'Normal') { break }
    Start-Sleep 30
} while ((Get-Date) -lt $deadline)

if ($r.State -eq 'Replicating' -and $r.Health -eq 'Normal') {
    Write-Host "`nLab pulih: Site A hidup, replikasi $Vm Replicating / Normal." -ForegroundColor Green
} else {
    Write-Warning "Replikasi belum Normal setelah $TimeoutMin menit (State $($r.State), Health $($r.Health)). Jalankan skrip ini lagi, atau cek Hyper-V Manager > VM-APP-01 > Replication > View Replication Health."
}
