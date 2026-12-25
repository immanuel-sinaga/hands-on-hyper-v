#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Memulihkan lab setelah uji chaos: Site A hidup lagi, VM-APP-01 berjalan di cluster, dan replikasi ke
    HV-DRC-01 kembali Normal.

.DESCRIPTION
    Uji 1-4 dikerjakan manual di video. Script ini hanya untuk di luar kamera, dijalankan dari laptop:
      - setelah Uji 3 (WAJIB sebelum Uji 4): node yang dimatikan dinyalakan, replikasi dipulihkan;
      - setelah gladi Uji 4 yang belum dikunci: failover dibatalkan, lalu Site A dinyalakan lagi.
        Perubahan yang terjadi di salinan Site B selama gladi ikut hilang.

    Langkahnya (yang sudah sesuai dilewati):
      1. Status VM-APP-01 di HV-DRC-01. Failover yang belum dikunci dibatalkan (Stop-VMFailover) SEBELUM
         Site A menyala, supaya tidak ada dua VM-APP-01 yang hidup bersamaan.
      2. Kabel virtual disambung (RTR-01 SiteA, Uplink-1/2 kedua node), DC-01 dinyalakan sampai iSCSI Target
         siap, lalu kedua node. Disk cluster ada di DC-01, jadi DC-01 harus lebih dulu.
      3. Cluster: kedua node Up, VM-APP-01 Online. Node yang mati mendadak 3 kali dalam satu jam dikarantina
         cluster selama 2 jam (terjadi jika gladi diulang-ulang); karantinanya dihapus.
      4. Replikasi: dilanjutkan atau disinkronkan ulang sampai Replicating, Normal.

    Jika Uji 4 SUDAH dikunci (Complete-VMFailover / Remove Recovery Points), failover tidak bisa dibatalkan:
    script berhenti tanpa mengubah apa pun. Cara kembali ke Site A (failback, tidak direkam):
      a. RTR-01 disambung lagi, DC-01 lalu kedua node dinyalakan; matikan VM-APP-01 lama di cluster.
      b. HV-DRC-01 > VM-APP-01 > Replication > Reverse Replication ke CLU-SITEA-RB.vdc.lab, Kerberos port 80.
      c. Di replika sisi cluster: Failover TCP/IP 10.10.10.100, 255.255.255.0, gateway 10.10.10.1,
         DNS 10.10.10.10. Tanpa ini VM tetap memakai 10.20.20.100.
      d. Shut Down VM-APP-01 di HV-DRC-01, lalu Planned Failover ke Site A.

.PARAMETER TimeoutMin
    Batas tunggu untuk setiap langkah (server siap, cluster, replikasi). Default 25 menit.

.NOTES
    Jalankan di : laptop (L0), PowerShell sebagai Administrator, dari folder mana saja
    Sebelumnya  : Uji 3, atau gladi Uji 4
    Sesudahnya  : Uji 4, atau gladi berikutnya
    Password    : password lab yang sama dengan Build-BaseInfra.ps1
    Pemulihan   : aman dijalankan ulang; yang sudah sesuai dilewati
#>
param([ValidateRange(5, 120)][int]$TimeoutMin = 25)

$ErrorActionPreference = 'Stop'
$NetBios = 'VDC'
$AppVM   = 'VM-APP-01'
$Nodes   = 'HV-NODE-01', 'HV-NODE-02'
$Drc     = 'HV-DRC-01'
$SwitchA = 'vSW-SiteA'
$script:Step = 'pemeriksaan'

trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Setelah penyebabnya diperbaiki, jalankan script ini lagi; yang sudah sesuai dilewati.' -ForegroundColor Yellow
    break
}

function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Gray }

$Problems = [System.Collections.Generic.List[string]]::new()
function Add-Problem([string]$What, [string]$Found, [string]$Expected, [string]$Fix) {
    $script:Problems.Add("[GAGAL] ${What}: ditemukan '$Found', seharusnya '$Expected'.`n        Perbaiki: $Fix")
}
function Stop-IfProblems {
    if ($script:Problems.Count -eq 0) { return }
    Write-Host ''
    $script:Problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki $($script:Problems.Count) masalah di atas, lalu jalankan script ini lagi." -ForegroundColor Yellow
    exit 1
}

# ---------------------------------------------------------------- PowerShell Direct
function Invoke-VM {
    param([string]$VMName, [pscredential]$Cred, [scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
    Invoke-Command -VMName $VMName -Credential $Cred -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -ErrorAction Stop
}

# Menjalankan perintah di dalam VM sebagai VDC\Administrator lewat tugas terjadwal (token logon penuh),
# untuk perintah cluster dan replikasi yang menghubungi server lain (sesi remote biasa tidak meneruskan login).
function Invoke-VMAsDomainAdmin {
    param([string]$VMName, [string]$Body, [int]$TimeoutMin = 60)
    $sb = {
        param($body, $pw, $timeoutMin)
        $dir = 'C:\LabTmp'; New-Item $dir -ItemType Directory -Force | Out-Null
        $id  = [guid]::NewGuid().ToString('N').Substring(0, 8)
        $ps  = "$dir\task-$id.ps1"; $log = "$dir\task-$id.log"
        $wrapped = @"
`$ErrorActionPreference = 'Stop'
try {
    & {
$body
    } *>&1 | Out-String -Stream -Width 220 | Add-Content -Path '$log'
    exit 0
} catch {
    (`$_ | Out-String -Width 220) | Add-Content -Path '$log'
    exit 1
}
"@
        Set-Content -Path $ps -Value $wrapped -Encoding UTF8
        try {
            $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$ps`""
            Register-ScheduledTask -TaskName "Lab-$id" -Action $act -User 'VDC\Administrator' -Password $pw -RunLevel Highest | Out-Null
            Start-ScheduledTask -TaskName "Lab-$id"
            Start-Sleep -Seconds 5
            $deadline = (Get-Date).AddMinutes($timeoutMin)
            while ((Get-ScheduledTask -TaskName "Lab-$id").State -in 'Running', 'Queued') {
                if ((Get-Date) -gt $deadline) { Stop-ScheduledTask -TaskName "Lab-$id"; break }
                Start-Sleep -Seconds 5
            }
            $res = (Get-ScheduledTaskInfo -TaskName "Lab-$id").LastTaskResult
            Unregister-ScheduledTask -TaskName "Lab-$id" -Confirm:$false
        } finally {
            Remove-Item $ps -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path $log) { Get-Content $log; Remove-Item $log -Force }
        if ($res -ne 0) { throw "Tugas gagal (kode $res). Lihat output di atas." }
    }
    Invoke-VM -VMName $VMName -Cred $DomainCred -ScriptBlock $sb -ArgumentList $Body, $Pw, $TimeoutMin
}

function Wait-VMReady([string]$VMName, [scriptblock]$Test = { $true }, [int]$Minutes = $TimeoutMin) {
    $deadline = (Get-Date).AddMinutes($Minutes); $said = $false; $last = ''
    while ($true) {
        try { if (Invoke-VM $VMName $DomainCred $Test) { return }; $last = 'layanannya belum siap' } catch { $last = $_.Exception.Message }
        if ((Get-Date) -gt $deadline) { throw "$VMName belum siap setelah $Minutes menit: $last" }
        if (-not $said) { Write-Step "menunggu $VMName siap..."; $said = $true }
        Start-Sleep 10
    }
}

# ================================================================= PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
if (-not (Get-Module -ListAvailable -Name Hyper-V)) {
    Add-Problem 'Hyper-V di laptop' 'tidak aktif' 'aktif' 'jalankan script ini di laptop yang dipakai Build-BaseInfra.ps1'
    Stop-IfProblems
}
foreach ($n in @('DC-01') + $Nodes) {
    if (-not (Get-VM -Name $n -ErrorAction SilentlyContinue)) { Add-Problem "VM $n" 'tidak ada' 'ada' 'jalankan Build-BaseInfra.ps1' }
}
foreach ($n in 'RTR-01', 'DC-02', $Drc) {   # tidak pernah dimatikan dalam uji
    $vm = Get-VM -Name $n -ErrorAction SilentlyContinue
    if (-not $vm) { Add-Problem "VM $n" 'tidak ada' 'ada' 'jalankan Build-BaseInfra.ps1' }
    elseif ("$($vm.State)" -ne 'Running') { Add-Problem "VM $n" "$($vm.State)" 'Running' "Hyper-V Manager > $n > Start" }
}
Stop-IfProblems

$sec = Read-Host -AsSecureString 'Password lab (sama dengan saat Build-BaseInfra.ps1)'
$Pw  = [Net.NetworkCredential]::new('', $sec).Password
$DomainCred = [pscredential]::new("$NetBios\Administrator", $sec)
try { Wait-VMReady $Drc -Minutes 2 }
catch {
    Add-Problem $Drc 'tidak bisa login lewat PowerShell Direct' "$NetBios\Administrator dengan password lab" `
        'cek password yang diketik, atau tunggu sampai VM selesai boot'
}
Stop-IfProblems

# ================================================================= 1. VM-APP-01 DI SITE B
Write-Host "`n[1/4] $AppVM di $Drc" -ForegroundColor Cyan
$script:Step = "status $AppVM di $Drc"
$d = Invoke-VM $Drc $DomainCred {
    param($vm)
    $v = Get-VM -Name $vm -ErrorAction SilentlyContinue
    $r = Get-VMReplication -VMName $vm -ErrorAction SilentlyContinue
    if ($v -and $r) { [pscustomobject]@{ Vm = "$($v.State)"; State = "$($r.State)"; Mode = "$($r.Mode)" } }
} -ArgumentList $AppVM
if (-not $d) {
    Add-Problem "Replika $AppVM di $Drc" 'tidak ada' 'ada' "aktifkan replikasi $AppVM lagi (Failover Cluster Manager > Roles > $AppVM > Replication > Enable Replication)"
    Stop-IfProblems
}
if ($d.State -match '^Fail(ed)?OverWaitingCompletion$') {
    $script:Step = 'membatalkan failover'
    Invoke-VM $Drc $DomainCred {
        param($vm)
        $ErrorActionPreference = 'Stop'
        if ("$((Get-VM -Name $vm).State)" -ne 'Off') { Stop-VM -Name $vm -TurnOff -Force }
        Stop-VMFailover -VMName $vm -Confirm:$false
    } -ArgumentList $AppVM
    Write-Host '  Failover yang belum dikunci dibatalkan; replika kembali menunggu.' -ForegroundColor Green
} elseif ($d.State -eq 'FailedOver' -or $d.Mode -eq 'Primary' -or $d.Vm -eq 'Running') {
    Add-Problem "$AppVM di $Drc" "failover sudah dikunci (VM $($d.Vm), replikasi $($d.State))" 'replika yang menunggu' `
        "tidak bisa dibatalkan: $AppVM sekarang tinggal di Site B. Langkah kembali ke Site A ada di DESCRIPTION (Get-Help <script ini> -Full)"
    Stop-IfProblems
} else { Write-Step 'tidak ada failover yang berjalan.' }

# ================================================================= 2. SITE A
Write-Host "`n[2/4] Site A" -ForegroundColor Cyan
$script:Step = 'menyambung kabel virtual'
foreach ($c in @(, @('RTR-01', 'SiteA')) + @(foreach ($n in $Nodes) { , @($n, 'Uplink-1'); , @($n, 'Uplink-2') })) {
    if ((Get-VMNetworkAdapter -VMName $c[0] -Name $c[1]).SwitchName -ne $SwitchA) {
        Connect-VMNetworkAdapter -VMName $c[0] -Name $c[1] -SwitchName $SwitchA
        Write-Host "  $($c[0]): $($c[1]) disambung ke $SwitchA." -ForegroundColor Green
    }
}
foreach ($n in @('DC-01') + $Nodes) {
    $script:Step = "menyalakan $n"
    if ("$((Get-VM -Name $n).State)" -ne 'Running') { Start-VM -Name $n; Write-Host "  $n dinyalakan." -ForegroundColor Green }
    # Kedua node membutuhkan disk dari DC-01, jadi iSCSI Target ditunggu sebelum node dinyalakan.
    if ($n -eq 'DC-01') { Wait-VMReady $n { "$((Get-Service WinTarget).Status)" -eq 'Running' } }
}
foreach ($n in $Nodes) { $script:Step = "menunggu $n"; Wait-VMReady $n }
Write-Step 'DC-01 dan kedua node siap.'

# ================================================================= 3. CLUSTER
Write-Host "`n[3/4] Cluster" -ForegroundColor Cyan
$script:Step = 'cluster'
$body = @'
foreach ($n in Get-ClusterNode) {
    if ("$($n.State)" -ne 'Up' -and "$($n.State) $($n.StatusInformation)" -match 'Quarantine') {
        Start-ClusterNode -Name $n.Name -ClearQuarantine | Out-Null
        "KARANTINA=$($n.Name)"
    }
}
$up = @(Get-ClusterNode | Where-Object { "$($_.State)" -eq 'Up' }).Count
$g  = Get-ClusterGroup -Name 'VM-APP-01'
if ($up -eq 2 -and "$($g.State)" -in 'Offline', 'Failed', 'PartialOnline') {
    try { Start-ClusterGroup -Name 'VM-APP-01' | Out-Null } catch { "MULAI=$($_.Exception.Message)" }
    $g = Get-ClusterGroup -Name 'VM-APP-01'
}
"UP=$up APP=$($g.State) OWNER=$($g.OwnerNode.Name)"
'@
$deadline = (Get-Date).AddMinutes($TimeoutMin); $owner = $null; $last = ''
while (-not $owner) {
    $now = 'layanan cluster belum menjawab'
    foreach ($via in $Nodes) {   # node yang masih terpisah tidak bisa menjawab; coba node satunya
        try { $o = @(Invoke-VMAsDomainAdmin -VMName $via -Body $body -TimeoutMin 5) -join "`n" } catch { continue }
        foreach ($m in [regex]::Matches($o, 'KARANTINA=(\S+)')) { Write-Host "  Karantina $($m.Groups[1].Value) dihapus." -ForegroundColor Green }
        if ($o -match 'UP=(\d) APP=(\S*) OWNER=(\S*)') {
            $now = "$($Matches[1]) dari 2 node Up, $AppVM $($Matches[2])"
            if ($Matches[1] -eq '2' -and $Matches[2] -eq 'Online') { $owner = $Matches[3] }
            if ($o -match 'MULAI=(.+)') { $now += " ($($Matches[1].Trim()))" }
            break
        }
    }
    if ($owner) { break }
    if ($now -ne $last) { Write-Step "$now..."; $last = $now }
    if ((Get-Date) -gt $deadline) { throw "cluster belum pulih setelah $TimeoutMin menit: $now. Buka Failover Cluster Manager di HV-NODE-01: Nodes, Storage > Disks, Roles." }
    Start-Sleep 15
}
Write-Step "kedua node Up, $AppVM Online di $owner."

# ================================================================= 4. REPLIKASI
Write-Host "`n[4/4] Replikasi" -ForegroundColor Cyan
$script:Step = 'replikasi'
$deadline = (Get-Date).AddMinutes($TimeoutMin); $last = ''; $sick = 0
while ($true) {
    $r = Invoke-VM $owner $DomainCred {
        param($vm)
        $x = Get-VMReplication -VMName $vm -ErrorAction SilentlyContinue
        if ($x) { [pscustomobject]@{ State = "$($x.State)"; Health = "$($x.Health)" } }
    } -ArgumentList $AppVM
    if (-not $r) { throw "$AppVM di $owner tidak direplikasi. Aktifkan lagi seperti di docs/membangun-lab.md (Enable Replication ke $Drc.vdc.lab)." }
    $now = "$($r.State), $($r.Health)"
    if ($now -ne $last) { Write-Step $now; $last = $now }
    if ($r.State -eq 'Replicating' -and $r.Health -eq 'Normal') { break }

    $do = ''
    switch ($r.State) {
        'WaitingForStartResynchronize' { $do = 'resync' }
        { $_ -in 'Error', 'Suspended', 'ResynchronizeSuspended' } { $do = 'resume' }
        # Sudah berjalan lagi, tetapi statistiknya masih menghitung siklus yang gagal selama Site A padam.
        'Replicating' { $sick++; if ($sick % 4 -eq 0) { $do = 'reset' } }
    }
    if ($do) {
        $err = Invoke-VM $owner $DomainCred {
            param($vm, $do)
            $ErrorActionPreference = 'Stop'
            try {
                switch ($do) {
                    'resync' { Resume-VMReplication -VMName $vm -Resynchronize }
                    'resume' { Resume-VMReplication -VMName $vm }
                    'reset'  { Reset-VMReplicationStatistics -VMName $vm }
                }
            } catch { $_.Exception.Message }
        } -ArgumentList $AppVM, $do
        if ($err) { Write-Step "belum berhasil, dicoba lagi: $err" }
        else {
            $text = @{ resync = 'sinkronisasi ulang dimulai'; resume = 'replikasi dilanjutkan'; reset = 'replikasi berjalan; statistik lama direset' }[$do]
            Write-Host "  $text." -ForegroundColor Green
        }
    }
    if ((Get-Date) -gt $deadline) {
        throw "belum Normal setelah $TimeoutMin menit ($now). Lihat Failover Cluster Manager > Roles > $AppVM > Replication > View Replication Health."
    }
    Start-Sleep 15
}

$script:Step = 'halaman web'
Wait-VMReady 'DC-01' {
    try { (Invoke-WebRequest 'http://10.10.10.100' -UseBasicParsing -TimeoutSec 5).Content -match 'masih hidup' } catch { $false }
} -Minutes 5
Write-Host "`nLab pulih: $AppVM berjalan di $owner, http://10.10.10.100 menjawab, replikasi Normal." -ForegroundColor Green
