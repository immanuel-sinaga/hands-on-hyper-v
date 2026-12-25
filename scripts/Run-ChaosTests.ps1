#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Menjalankan Uji 1-4 dari laptop (L0) dan memeriksa hasilnya secara otomatis (LULUS/GAGAL).

.DESCRIPTION
    Semua perintah ke VM lewat PowerShell Direct; tidak perlu login ke VM mana pun.
    Pengamat:
      - Uji 1-3: laptop (IP 10.10.10.254 di vSW-SiteA, ditinggalkan oleh Build-Lab.ps1; ditambahkan jika hilang).
      - Uji 4  : SCVMM-01 di Site B (laptop tidak punya rute ke 10.20.20.0/24).

    Uji 1  SET Teaming   : putus Uplink-1 HV-NODE-01 20 dtk, ping 10.10.10.21 dari laptop.
                           LULUS jika ping hilang <= 3 dan ping kembali normal.
    Uji 2  Live Migration: pindahkan VM-APP-01 ke node lain, ping 10.10.10.100.
                           LULUS jika pemilik berganti, ping hilang <= 2, web tetap menjawab.
    Uji 3  Hard Crash    : Turn Off node pemilik VM-APP-01.
                           LULUS jika VM-APP-01 hidup lagi di node lain dan web menjawab (maks 10 mnt).
                           Lalu node dinyalakan lagi dan ditunggu sampai Up.
    Persiapan Uji 4      : replikasi harus Health=Normal (resinkron otomatis jika perlu).
    Uji 4  Site A padam  : putus NIC SiteA RTR-01, Turn Off DC-01 + kedua node, Unplanned Failover di HV-DRC-01.
                           LULUS jika dari SCVMM-01: ping 10.20.20.100 OK dan halaman web menampilkan IP baru.
           Default (gladi): failover DIBATALKAN (Stop-VMFailover), Site A dinyalakan lagi, replikasi dipulihkan.
           -Commit       : failover DIKUNCI (Complete-VMFailover). Tidak bisa dibatalkan; lab tetap di Site B.

.EXAMPLE
    .\Run-ChaosTests.ps1                 # Uji 1-4, gladi (Uji 4 dibatalkan + dipulihkan)
.EXAMPLE
    .\Run-ChaosTests.ps1 -Tests 1,2      # hanya Uji 1 dan 2
.EXAMPLE
    .\Run-ChaosTests.ps1 -Tests 4 -Commit
#>
param(
    [ValidateRange(1, 4)] [int[]]$Tests = @(1, 2, 3, 4),
    [switch]$Commit
)

$ErrorActionPreference = 'Stop'
$sec = Read-Host -AsSecureString 'Password lab'
$Pw  = [Net.NetworkCredential]::new('', $sec).Password
$DomainCred = [pscredential]::new('VDC\Administrator', $sec)
$Nodes = 'HV-NODE-01', 'HV-NODE-02'
$Results = [System.Collections.Generic.List[object]]::new()

# ---------------------------------------------------------------- helper
function Write-Title($t) { Write-Host "`n=== $t ===" -ForegroundColor Cyan }
function Write-Step($t)  { Write-Host "  > $t" -ForegroundColor Gray }
function Add-Result($test, [bool]$pass, $detail) {
    $Results.Add([pscustomobject]@{ Uji = $test; Hasil = $(if ($pass) { 'LULUS' } else { 'GAGAL' }); Rincian = $detail })
    Write-Host "  $(if ($pass) { 'LULUS' } else { 'GAGAL' }): $detail" -ForegroundColor $(if ($pass) { 'Green' } else { 'Red' })
}

function Invoke-VM([string]$VMName, [scriptblock]$ScriptBlock, [object[]]$ArgumentList = @()) {
    Invoke-Command -VMName $VMName -Credential $DomainCred -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -ErrorAction Stop
}

function Wait-VMReady([string]$VMName, [int]$TimeoutMin = 20) {
    Write-Step "menunggu $VMName siap..."
    $deadline = (Get-Date).AddMinutes($TimeoutMin)
    while ((Get-Date) -lt $deadline) {
        try { Invoke-VM $VMName { 1 } | Out-Null; return } catch { Start-Sleep 15 }
    }
    throw "$VMName tidak siap dalam $TimeoutMin menit."
}

# Perintah cluster dijalankan sebagai tugas terjadwal VDC\Administrator di node (token penuh),
# memakai cluster lokal node tersebut. Output tugas dikembalikan sebagai teks.
function Invoke-Cluster([string]$Node, [string]$Body, [int]$TimeoutMin = 20) {
    Invoke-VM $Node {
        param($body, $pw, $timeoutMin)
        $dir = 'C:\LabTmp'; New-Item $dir -ItemType Directory -Force | Out-Null
        $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
        $ps = "$dir\chaos-$id.ps1"; $log = "$dir\chaos-$id.log"
        $wrapped = @"
`$ErrorActionPreference = 'Stop'
try { & {
$body
} *>&1 | Out-String -Stream -Width 220 | Add-Content -Path '$log'; exit 0 }
catch { (`$_ | Out-String -Width 220) | Add-Content -Path '$log'; exit 1 }
"@
        Set-Content $ps $wrapped -Encoding UTF8
        $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$ps`""
        Register-ScheduledTask -TaskName "Chaos-$id" -Action $act -User 'VDC\Administrator' -Password $pw -RunLevel Highest | Out-Null
        Start-ScheduledTask -TaskName "Chaos-$id"; Start-Sleep 3
        $deadline = (Get-Date).AddMinutes($timeoutMin)
        while ((Get-ScheduledTask -TaskName "Chaos-$id").State -in 'Running', 'Queued') {
            if ((Get-Date) -gt $deadline) { Stop-ScheduledTask -TaskName "Chaos-$id"; break }
            Start-Sleep 3
        }
        $res = (Get-ScheduledTaskInfo -TaskName "Chaos-$id").LastTaskResult
        Unregister-ScheduledTask -TaskName "Chaos-$id" -Confirm:$false
        $out = if (Test-Path $log) { Get-Content $log -Raw } else { '' }
        Remove-Item $ps, $log -Force -ErrorAction SilentlyContinue
        if ($res -ne 0) { throw "Tugas cluster gagal (kode $res): $out" }
        $out
    } -ArgumentList $Body, $Pw, $TimeoutMin
}

function Get-AppOwner([string]$ViaNode) {
    $out = Invoke-Cluster $ViaNode "'OWNER=' + (Get-ClusterGroup -Name 'VM-APP-01').OwnerNode.Name; 'STATE=' + (Get-ClusterGroup -Name 'VM-APP-01').State"
    [pscustomobject]@{
        Owner = ([regex]::Match($out, 'OWNER=(\S+)')).Groups[1].Value
        State = ([regex]::Match($out, 'STATE=(\S+)')).Groups[1].Value
    }
}

# Dijalankan DI DALAM node pemilik. Hanya bertindak pada status yang memang butuh tindakan;
# saat sedang berjalan (Resynchronizing, InitialReplicationInProgress) cukup ditunggu.
function Repair-Replication {
    $r = Get-VMReplication -VMName 'VM-APP-01'
    $state = "$($r.State)"
    try {
        switch -Regex ($state) {
            '^WaitingForStartResynchronize$' { Resume-VMReplication -VMName 'VM-APP-01' -Resynchronize; "resinkronisasi dimulai" }
            '^(Suspended|Error|ResynchronizeSuspended)$' { Resume-VMReplication -VMName 'VM-APP-01'; "replikasi dilanjutkan dari $state" }
            # Sudah berjalan lagi, tetapi statistiknya masih menghitung siklus yang gagal selama node atau Site A mati.
            '^Replicating$' { Reset-VMReplicationStatistics -VMName 'VM-APP-01'; "replikasi berjalan; statistik lama direset" }
            default { "menunggu ($state)" }
        }
    } catch { "tindakan untuk $state gagal, dicoba lagi nanti: $($_.Exception.Message)" }
}

function Get-RunningNode { $Nodes | Where-Object { (Get-VM -Name $_).State -eq 'Running' } | Select-Object -First 1 }

# Ping dari laptop di latar belakang: satu ping per detik, timeout 1 dtk.
function Start-Pinger([string]$Ip, [int]$Seconds) {
    Start-Job -ArgumentList $Ip, $Seconds -ScriptBlock {
        param($ip, $seconds)
        $p = [System.Net.NetworkInformation.Ping]::new()
        for ($i = 0; $i -lt $seconds; $i++) {
            $t = Get-Date
            $ok = try { $p.Send($ip, 1000).Status -eq 'Success' } catch { $false }
            [pscustomobject]@{ T = $t; Ok = $ok }
            $rest = 1000 - ((Get-Date) - $t).TotalMilliseconds
            if ($rest -gt 0) { Start-Sleep -Milliseconds $rest }
        }
    }
}
function Receive-Pinger($job) {
    $r = @(Receive-Job $job -Wait -AutoRemoveJob)
    [pscustomobject]@{ Sent = $r.Count; Lost = @($r | Where-Object { -not $_.Ok }).Count; LastOk = [bool]($r | Select-Object -Last 3 | Where-Object Ok) ; Samples = $r }
}

function Test-Web([string]$Url, [string]$Expect = 'masih hidup') {
    try { (Invoke-WebRequest $Url -UseBasicParsing -TimeoutSec 5).Content -match [regex]::Escape($Expect) } catch { $false }
}

# ---------------------------------------------------------------- persiapan
Write-Title 'Persiapan'
$ifA = 'vEthernet (vSW-SiteA)'
if (-not (Get-NetIPAddress -InterfaceAlias $ifA -IPAddress 10.10.10.254 -ErrorAction SilentlyContinue)) {
    New-NetIPAddress -InterfaceAlias $ifA -IPAddress 10.10.10.254 -PrefixLength 24 | Out-Null
    Write-Step 'IP laptop 10.10.10.254 ditambahkan (pengamat Uji 1-3).'
}
foreach ($v in 'RTR-01', 'DC-01', 'DC-02', 'SCVMM-01', 'HV-DRC-01' + $Nodes) {
    if ((Get-VM -Name $v).State -ne 'Running') { throw "$v tidak Running. Nyalakan dulu semua VM lab." }
}
# Sisa Test Failover dari Test-Replica.ps1 (VM 'VM-APP-01 - Test') di HV-DRC-01: hentikan dulu.
$leftover = Invoke-VM 'HV-DRC-01' { @(Get-VM | Where-Object Name -like 'VM-APP-01*Test*').Name }
if ($leftover) {
    Write-Step "menghentikan Test Failover yang tersisa: $($leftover -join ', ')"
    Invoke-VM 'HV-DRC-01' { Stop-VMFailover -VMName 'VM-APP-01' }
}
if (-not (Test-Web 'http://10.10.10.100')) { throw 'Halaman http://10.10.10.100 tidak menjawab dari laptop. Lab belum sehat.' }
$st = Get-AppOwner $Nodes[0]
Write-Step "VM-APP-01: pemilik $($st.Owner), status $($st.State). Web menjawab."

# ---------------------------------------------------------------- Uji 1
if (1 -in $Tests) {
    Write-Title 'Uji 1 - SET Teaming HA'
    $job = Start-Pinger '10.10.10.21' 50
    Start-Sleep 8
    Write-Step 'putus Uplink-1 HV-NODE-01 (20 detik)...'
    Disconnect-VMNetworkAdapter -VMName 'HV-NODE-01' -Name 'Uplink-1'
    Start-Sleep 20
    Connect-VMNetworkAdapter -VMName 'HV-NODE-01' -Name 'Uplink-1' -SwitchName 'vSW-SiteA'
    Write-Step 'Uplink-1 disambung lagi.'
    $r = Receive-Pinger $job
    Add-Result 'Uji 1 SET' ($r.Lost -le 3 -and $r.LastOk) "ping 10.10.10.21: $($r.Lost) hilang dari $($r.Sent)"
}

# ---------------------------------------------------------------- Uji 2
if (2 -in $Tests) {
    Write-Title 'Uji 2 - Live Migration'
    $before = (Get-AppOwner $Nodes[0]).Owner
    $target = $Nodes | Where-Object { $_ -ne $before } | Select-Object -First 1
    $job = Start-Pinger '10.10.10.100' 90
    Start-Sleep 5
    Write-Step "Live Migration VM-APP-01: $before -> $target"
    $t0 = Get-Date
    Invoke-Cluster $before "Move-ClusterVirtualMachineRole -Name 'VM-APP-01' -Node '$target' -MigrationType Live | Out-Null" | Out-Null
    $dur = [int]((Get-Date) - $t0).TotalSeconds
    $web = Test-Web 'http://10.10.10.100'
    $r = Receive-Pinger $job
    $after = (Get-AppOwner $target).Owner
    Add-Result 'Uji 2 Live Migration' ($after -eq $target -and $r.Lost -le 2 -and $web) "pemilik $before -> $after dalam $dur dtk; ping hilang $($r.Lost) dari $($r.Sent); web: $web"
}

# ---------------------------------------------------------------- Uji 3
if (3 -in $Tests) {
    Write-Title 'Uji 3 - Node Hard Crash'
    $owner = (Get-AppOwner (Get-RunningNode)).Owner
    $survivor = $Nodes | Where-Object { $_ -ne $owner } | Select-Object -First 1
    Write-Step "Turn Off $owner (pemilik VM-APP-01)..."
    $t0 = Get-Date
    Stop-VM -Name $owner -TurnOff -Force
    $back = $false
    while (-not $back -and ((Get-Date) - $t0).TotalMinutes -lt 10) { Start-Sleep 5; $back = Test-Web 'http://10.10.10.100' }
    $down = [int]((Get-Date) - $t0).TotalSeconds
    $now = if ($back) { (Get-AppOwner $survivor).Owner } else { '?' }
    Add-Result 'Uji 3 Hard Crash' ($back -and $now -eq $survivor) "VM-APP-01 kembali di $now setelah $down dtk (web: $back)"

    Write-Step "menyalakan $owner lagi..."
    Start-VM -Name $owner
    Wait-VMReady $owner
    $up = $false; $t1 = Get-Date
    while (-not $up -and ((Get-Date) - $t1).TotalMinutes -lt 15) {
        $o = Invoke-Cluster $survivor "'NODE=' + (Get-ClusterNode -Name '$owner').State"
        $up = $o -match 'NODE=Up'; if (-not $up) { Start-Sleep 15 }
    }
    if (-not $up) { throw "$owner tidak kembali Up di cluster dalam 15 menit." }
    Write-Step "$owner kembali Up di cluster."
}

# ---------------------------------------------------------------- Uji 4
if (4 -in $Tests) {
    Write-Title 'Persiapan Uji 4 - kesehatan replikasi'
    $owner = (Get-AppOwner (Get-RunningNode)).Owner
    $healthy = $false; $t0 = Get-Date
    while (-not $healthy -and ((Get-Date) - $t0).TotalMinutes -lt 25) {
        $rep = Invoke-VM $owner { Get-VMReplication -VMName 'VM-APP-01' | Select-Object @{n='State';e={"$($_.State)"}}, @{n='Health';e={"$($_.Health)"}} }
        Write-Step "replikasi di ${owner}: State=$($rep.State) Health=$($rep.Health)"
        if ("$($rep.Health)" -eq 'Normal' -and "$($rep.State)" -eq 'Replicating') { $healthy = $true; break }
        Invoke-VM $owner ${function:Repair-Replication} | ForEach-Object { Write-Step "  $_" }
        Start-Sleep 30
    }
    if (-not $healthy) { throw 'Replikasi tidak kembali Normal dalam 25 menit; Uji 4 tidak dijalankan.' }
    Start-Sleep 45   # beri waktu satu siklus replikasi (30 dtk) setelah sehat
    # (State/Health diubah ke teks di dalam VM; lewat PowerShell Direct nilai enum tiba sebagai angka)

    Write-Title "Uji 4 - Site A padam ($(if ($Commit) { 'COMMIT' } else { 'gladi: dibatalkan + dipulihkan' }))"
    Write-Step 'putus NIC SiteA RTR-01; Turn Off DC-01, HV-NODE-01, HV-NODE-02...'
    Disconnect-VMNetworkAdapter -VMName 'RTR-01' -Name 'SiteA'
    foreach ($v in 'HV-NODE-01', 'HV-NODE-02', 'DC-01') { if ((Get-VM -Name $v).State -ne 'Off') { Stop-VM -Name $v -TurnOff -Force } }

    Write-Step 'Unplanned Failover di HV-DRC-01...'
    Invoke-VM 'HV-DRC-01' { Start-VMFailover -VMName 'VM-APP-01' -Confirm:$false; Start-VM -Name 'VM-APP-01' }
    $t0 = Get-Date; $ping = $false; $page = $false; $dc2 = $false
    while (-not ($ping -and $page) -and ((Get-Date) - $t0).TotalMinutes -lt 6) {
        Start-Sleep 10
        $o = Invoke-VM 'SCVMM-01' {
            $p = Test-Connection 10.20.20.100 -Count 1 -Quiet
            $w = try { (Invoke-WebRequest 'http://10.20.20.100' -UseBasicParsing -TimeoutSec 5).Content -match '10\.20\.20\.100' } catch { $false }
            $d = (Test-NetConnection 10.20.20.10 -Port 389 -WarningAction SilentlyContinue).TcpTestSucceeded
            [pscustomobject]@{ Ping = $p; Page = $w; Dc2 = $d }
        }
        $ping = $o.Ping; $page = $o.Page; $dc2 = $o.Dc2
    }
    $secs = [int]((Get-Date) - $t0).TotalSeconds
    Add-Result 'Uji 4 Site A padam' ($ping -and $page -and $dc2) "dari SCVMM-01 setelah $secs dtk: ping 10.20.20.100=$ping, web menampilkan IP baru=$page, DC-02 hidup=$dc2"

    if ($Commit) {
        Invoke-VM 'HV-DRC-01' { Complete-VMFailover -VMName 'VM-APP-01' -Confirm:$false }
        Write-Host '  Failover DIKUNCI. VM-APP-01 kini berjalan di HV-DRC-01; Site A tetap padam.' -ForegroundColor Yellow
        Write-Host '  Cara kembali ke Site A: DESCRIPTION di Restore-AfterTests.ps1.' -ForegroundColor Yellow
    } else {
        Write-Title 'Pemulihan setelah gladi Uji 4'
        Write-Step 'batalkan failover (Stop-VMFailover)...'
        Invoke-VM 'HV-DRC-01' { Stop-VMFailover -VMName 'VM-APP-01' -Confirm:$false; Get-VM -Name 'VM-APP-01' | Select-Object Name, State }
        Write-Step 'sambung lagi NIC SiteA RTR-01; nyalakan DC-01, HV-NODE-01, HV-NODE-02...'
        Connect-VMNetworkAdapter -VMName 'RTR-01' -Name 'SiteA' -SwitchName 'vSW-SiteA'
        Start-VM -Name 'DC-01', 'HV-NODE-01', 'HV-NODE-02'
        foreach ($v in 'DC-01', 'HV-NODE-01', 'HV-NODE-02') { Wait-VMReady $v }
        $ok = $false; $t1 = Get-Date
        while (-not $ok -and ((Get-Date) - $t1).TotalMinutes -lt 15) {
            try {
                $o = Invoke-Cluster 'HV-NODE-01' @'
$n = @(Get-ClusterNode | Where-Object State -eq 'Up').Count
$g = Get-ClusterGroup -Name 'VM-APP-01'
if ($n -eq 2 -and "$($g.State)" -ne 'Online') { Start-ClusterGroup -Name 'VM-APP-01' | Out-Null; $g = Get-ClusterGroup -Name 'VM-APP-01' }
"UP=$n APP=$($g.State) OWNER=$($g.OwnerNode.Name)"
'@
                $ok = $o -match 'UP=2 APP=Online'
            } catch { }
            if (-not $ok) { Start-Sleep 20 }
        }
        $web = $false; $t2 = Get-Date
        while (-not $web -and ((Get-Date) - $t2).TotalMinutes -lt 5) { $web = Test-Web 'http://10.10.10.100'; if (-not $web) { Start-Sleep 10 } }
        $owner = (Get-AppOwner 'HV-NODE-01').Owner
        $healthy = $false; $t3 = Get-Date
        while (-not $healthy -and ((Get-Date) - $t3).TotalMinutes -lt 25) {
            $rep = Invoke-VM $owner { Get-VMReplication -VMName 'VM-APP-01' | Select-Object @{n='State';e={"$($_.State)"}}, @{n='Health';e={"$($_.Health)"}} }
            if ("$($rep.Health)" -eq 'Normal' -and "$($rep.State)" -eq 'Replicating') { $healthy = $true; break }
            Invoke-VM $owner ${function:Repair-Replication} | ForEach-Object { Write-Step "  $_" }
            Start-Sleep 30
        }
        Add-Result 'Pemulihan Site A' ($ok -and $web -and $healthy) "cluster 2 node Up + VM-APP-01 Online: $ok; web 10.10.10.100: $web; replikasi Normal: $healthy"
    }
}

# ---------------------------------------------------------------- ringkasan
Write-Title 'Ringkasan'
$Results | Format-Table -AutoSize -Wrap
if (@($Results | Where-Object Hasil -eq 'GAGAL').Count) { Write-Host 'Ada uji yang GAGAL. Penyebabnya ada di kolom Rincian.' -ForegroundColor Red }
else { Write-Host 'Semua uji LULUS.' -ForegroundColor Green }
