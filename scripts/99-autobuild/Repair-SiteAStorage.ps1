#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Pemulihan Site A setelah disk iSCSI (CSV01 + Quorum) macet: tulisan gagal terus (NTFS 140,
    CSV 5120 STATUS_DEVICE_BUSY / 5142), CSV Unavailable di HV-NODE-01, VM-APP-01 PausedCritical.

.DESCRIPTION
    Dijalankan di laptop (L0), lewat PowerShell Direct, seperti Build-Lab.ps1.
      1  Simpan bukti: cluster log + System log -LogMinutes (90) menit terakhir dari HV-NODE-01/02 -> laptop (C:\HyperV-Media\ClusterLogs-<waktu>)
      2  Cek keadaan + amati 2 menit. Node bermasalah (error disk baru atau CSV tidak Direct) di-restart
         satu per satu (jika macet saat shutdown: Turn Off + Start); VM-APP-01 dinyalakan cluster di node lain.
      3  Diulang sampai sehat; node yang sudah di-restart tapi masih bermasalah -> berhenti.
      4  Pastikan VM-APP-01 Running dan web http://10.10.10.100 menjawab dari laptop.
      5  Scan (tanpa perbaikan) volume CSV01 dan Quorum di node pemiliknya.
      6  Lanjutkan replikasi VM-APP-01 ke HV-DRC-01 (resinkron jika diminta).

    VM-APP-01 dimatikan paksa saat node pemiliknya di-restart (sudah beku sejak disk macet).
    -StartStep 2 melewati penyimpanan log; -StartStep 4 melewati log dan restart (langsung VM, scan, replikasi).
#>
param([int]$ObserveSec = 120, [int]$LogMinutes = 90, [ValidateSet(1, 2, 4)] [int]$StartStep = 1)

$ErrorActionPreference = 'Stop'
$Nodes = 'HV-NODE-01', 'HV-NODE-02'
$sec = Read-Host -AsSecureString 'Password lab'
$Pw  = [Net.NetworkCredential]::new('', $sec).Password
$DomainCred = [pscredential]::new('VDC\Administrator', $sec)

function Write-Phase($n, $text) { Write-Host "`n=== Langkah $n - $text ===" -ForegroundColor Cyan }
function Write-Step($text)      { Write-Host "  > $text" -ForegroundColor Gray }

function Invoke-VM {
    param([string]$VMName, [scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
    Invoke-Command -VMName $VMName -Credential $DomainCred -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -ErrorAction Stop
}

function Wait-VMReady {
    param([string]$VMName, [int]$TimeoutMin = 20)
    $deadline = (Get-Date).AddMinutes($TimeoutMin)
    while ((Get-Date) -lt $deadline) {
        try { Invoke-VM $VMName { $env:COMPUTERNAME } | Out-Null; return } catch { Start-Sleep 15 }
    }
    throw "$VMName tidak bisa dihubungi dalam $TimeoutMin menit."
}

# Dari Build-Lab: perintah cluster yang mengubah keadaan dijalankan sebagai tugas terjadwal VDC\Administrator (tanpa double hop).
function Invoke-VMAsDomainAdmin {
    param([string]$VMName, [string]$Body, [int]$TimeoutMin = 30)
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
        } finally { Remove-Item $ps -Force -ErrorAction SilentlyContinue }
        if (Test-Path $log) { Get-Content $log; Remove-Item $log -Force }
        if ($res -ne 0) { throw "Tugas gagal (kode $res). Lihat output di atas." }
    }
    Invoke-VM -VMName $VMName -ScriptBlock $sb -ArgumentList $Body, $Pw, $TimeoutMin
}

# Keadaan cluster dibaca dari satu node (baca saja, lokal). Enum diubah ke teks di dalam VM.
function Get-SiteAState([string]$From) {
    Invoke-VM $From {
        $g = Get-ClusterGroup -Name 'VM-APP-01'
        [pscustomobject]@{
            Nodes    = @(Get-ClusterNode | ForEach-Object { "$($_.Name)=$($_.State)" })
            VmGroup  = "$($g.State)"
            VmOwner  = "$($g.OwnerNode)"
            Csv      = @(Get-ClusterSharedVolumeState | ForEach-Object { "$($_.Node)=$($_.StateInfo)" })
            QuorumOwner = "$((Get-ClusterResource -Name 'Disk-Quorum').OwnerNode)"
            CsvOwner = "$(@(Get-ClusterSharedVolume)[0].OwnerNode)"
        }
    }
}

function Restart-Node([string]$Node, [string]$Other) {
    $boot = Invoke-VM $Node { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime }
    Write-Step "restart $Node (boot terakhir $boot)"
    try { Invoke-VM $Node { Restart-Computer -Force } } catch {}
    $deadline = (Get-Date).AddMinutes(6); $done = $false
    while (-not $done -and (Get-Date) -lt $deadline) {
        Start-Sleep 20
        try { $now = Invoke-VM $Node { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime }; $done = $now -gt $boot } catch {}
    }
    if (-not $done) {
        Write-Warning "$Node belum restart setelah 6 menit (shutdown macet karena I/O disk?). Turn Off + Start dari Hyper-V."
        Stop-VM -Name $Node -TurnOff -Force
        Start-Sleep 5
        Start-VM -Name $Node
    }
    Wait-VMReady $Node
    Write-Step "$Node hidup lagi; menunggu node Up di cluster, CSV Direct di semua node, VM-APP-01 Online..."
    $deadline = (Get-Date).AddMinutes(12); $s = $null; $ok = $false
    while (-not $ok -and (Get-Date) -lt $deadline) {
        Start-Sleep 20
        try {
            $s = Get-SiteAState $Other
            $ok = -not ($s.Nodes | Where-Object { $_ -notmatch '=Up$' }) -and -not ($s.Csv | Where-Object { $_ -notmatch '=Direct$' }) -and $s.VmGroup -eq 'Online'
        } catch {}
    }
    if ($s) { Write-Step ("node: {0} | CSV: {1} | VM-APP-01: {2} di {3}" -f ($s.Nodes -join ', '), ($s.Csv -join ', '), $s.VmGroup, $s.VmOwner) }
    $ok
}

# Error disk baru (NTFS 140, CSV 5120/5142) di kedua node selama $ObserveSec detik.
function Test-NewDiskErrors {
    $marks = @{}
    foreach ($n in $Nodes) { $marks[$n] = Invoke-VM $n { Get-Date } }
    Write-Step "mengamati error disk baru selama $ObserveSec detik..."
    Start-Sleep $ObserveSec
    $found = @()
    foreach ($n in $Nodes) {
        $c = Invoke-VM $n { param($t) @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 140, 5120, 5142; StartTime = $t } -ErrorAction SilentlyContinue).Count } -ArgumentList $marks[$n]
        Write-Step "${n}: $c error disk baru"
        if ($c -gt 0) { $found += $n }
    }
    $found
}

$dest = '(tidak disimpan pada run ini)'; $bad = @()
try { Invoke-VM 'DC-01' { 1 } | Out-Null } catch { throw "Login VDC\Administrator gagal (password salah?): $($_.Exception.Message)" }
# ================================================================= 1
if ($StartStep -le 1) {
Write-Phase 1 "Simpan cluster log + System log $LogMinutes menit terakhir (bukti) ke laptop"
$dest = "C:\HyperV-Media\ClusterLogs-$(Get-Date -Format yyyyMMdd-HHmm)"
New-Item $dest -ItemType Directory -Force | Out-Null
foreach ($n in $Nodes) {
    try {
        $f = Invoke-VM $n {
            param($LogMinutes)
            New-Item C:\LabTmp -ItemType Directory -Force | Out-Null
            @(Get-ClusterLog -Node $env:COMPUTERNAME -Destination C:\LabTmp -TimeSpan $LogMinutes -UseLocalTime)[0].FullName
        } -ArgumentList $LogMinutes
        $s = New-PSSession -VMName $n -Credential $DomainCred
        try { Copy-Item -FromSession $s -Path $f -Destination (Join-Path $dest "$n-cluster.log") } finally { Remove-PSSession $s }
        Invoke-VM $n -ArgumentList $LogMinutes -ScriptBlock { param($m) Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = (Get-Date).AddMinutes(-$m) } -ErrorAction SilentlyContinue |
            Sort-Object TimeCreated | ForEach-Object { "[{0:HH:mm:ss}] {1} {2} {3}: {4}" -f $_.TimeCreated, $_.LevelDisplayName, $_.ProviderName, $_.Id, (($_.Message -split "`n")[0]).Trim() } } |
            Set-Content (Join-Path $dest "$n-system.txt") -Encoding ASCII
        Write-Step "${n}: cluster log + System log disimpan"
    } catch { Write-Warning "${n}: log tidak bisa disimpan ($($_.Exception.Message)). Lanjut." }
}
Write-Step "bukti: $dest"
}

# ================================================================= 2-3
if ($StartStep -le 2) {
Write-Phase 2 'Cek keadaan sekarang; restart HANYA node yang bermasalah'
function Test-Healthy($st) { $st -and -not ($st.Nodes | Where-Object { $_ -notmatch '=Up$' }) -and -not ($st.Csv | Where-Object { $_ -notmatch '=Direct$' }) -and $st.VmGroup -eq 'Online' }
# Node bermasalah = ada error disk baru ATAU CSV di node itu tidak Direct.
function Get-ProblemNodes($st, $errNodes) {
    $csvBad = @($st.Csv | Where-Object { $_ -notmatch '=Direct$' } | ForEach-Object { ($_ -split '=')[0] })
    @($Nodes | Where-Object { $csvBad -contains $_ -or $errNodes -contains $_ })
}
$s = Get-SiteAState 'HV-NODE-02'
Write-Step ("node: {0} | CSV: {1} | VM-APP-01: {2} di {3}" -f ($s.Nodes -join ', '), ($s.Csv -join ', '), $s.VmGroup, $s.VmOwner)
$bad = @(Test-NewDiskErrors)
$todo = @(Get-ProblemNodes $s $bad)
if ((Test-Healthy $s) -and -not $todo) { Write-Step 'sehat dan tidak ada error disk baru: restart dilewati.' }
$done = @()
while ($todo) {
    $n = $todo[0]
    if ($done -contains $n) { throw "Disk masih bermasalah di $n setelah restart (error baru di: $($bad -join ', ')). Berhenti; kirim output + folder $dest." }
    $other = if ($n -eq 'HV-NODE-01') { 'HV-NODE-02' } else { 'HV-NODE-01' }
    Write-Phase 3 "Node bermasalah: $($todo -join ', ') -> restart $n"
    $ok = Restart-Node $n $other
    $done += $n
    $s = $null; try { $s = Get-SiteAState $other } catch {}
    $bad = @(Test-NewDiskErrors)
    $todo = if ($s) { @(Get-ProblemNodes $s $bad) } else { @($n) }
    if (-not $ok -and -not $todo) { $todo = @($n) }
}
}

# ================================================================= 4
Write-Phase 4 'VM-APP-01 Running + web'
$s = Get-SiteAState 'HV-NODE-01'
$vmState = Invoke-VM $s.VmOwner { "$((Get-VM -Name 'VM-APP-01').State)" }
Write-Step "VM-APP-01 di $($s.VmOwner): $vmState"
if ($vmState -ne 'Running') {
    Write-Step 'grup VM-APP-01 dimulai ulang (Stop/Start-ClusterGroup)...'
    Invoke-VMAsDomainAdmin -VMName $s.VmOwner -Body @'
Stop-ClusterGroup -Name 'VM-APP-01' -ErrorAction SilentlyContinue | Out-Null
Start-ClusterGroup -Name 'VM-APP-01' | Out-Null
Get-ClusterGroup -Name 'VM-APP-01' | ForEach-Object { "VM-APP-01: $($_.State) di $($_.OwnerNode)" }
'@
}
$deadline = (Get-Date).AddMinutes(6); $web = $false
while (-not $web -and (Get-Date) -lt $deadline) {
    try { $web = (Invoke-WebRequest 'http://10.10.10.100' -UseBasicParsing -TimeoutSec 5).Content -match 'masih hidup' } catch { Start-Sleep 10 }
}
Write-Step "web http://10.10.10.100 dari laptop: $web"

# ================================================================= 5
Write-Phase 5 'Scan volume CSV01 + Quorum (tanpa perbaikan)'
$s = Get-SiteAState 'HV-NODE-01'
$scan = @(
    @{ Node = $s.CsvOwner;    Label = 'CSV01';  Path = 'C:\ClusterStorage\Volume1' }
    @{ Node = $s.QuorumOwner; Label = 'Quorum'; Path = 'E:\' }
)
foreach ($x in $scan) {
    $r = Invoke-VM $x.Node {
        param($l, $p)
        $v = Get-Volume -FileSystemLabel $l -ErrorAction SilentlyContinue | Select-Object -Property HealthStatus, FileSystemType
        $h = "health=$($v.HealthStatus) fs=$($v.FileSystemType)"
        $d = ((fsutil dirty query $p 2>&1) -join ' ').Trim()
        $sc = try { "$(Get-Volume -FileSystemLabel $l | Repair-Volume -Scan -ErrorAction Stop)" } catch { "scan tidak bisa dijalankan: $($_.Exception.Message.Split([char]10)[0].Trim())" }
        "$h | $d | Repair-Volume -Scan: $sc"
    } -ArgumentList $x.Label, $x.Path
    Write-Step "$($x.Label) (di $($x.Node)): $r"
}

# ================================================================= 6
Write-Phase 6 'Replikasi VM-APP-01'
Invoke-VMAsDomainAdmin -VMName $s.VmOwner -TimeoutMin 30 -Body @'
$r = Get-VMReplication -VMName 'VM-APP-01'
"sebelum: $($r.State) | $($r.Health)"
if ("$($r.State)" -ne 'Replicating' -or "$($r.Health)" -eq 'Critical') {
    try { Resume-VMReplication -VMName 'VM-APP-01' -ErrorAction Stop } catch { "Resume biasa gagal: $($_.Exception.Message.Split([char]10)[0])" }
    Start-Sleep 20
    $r = Get-VMReplication -VMName 'VM-APP-01'
    if ("$($r.State)" -match 'Resynchron|Error|WaitingForStart') { 'resinkronisasi...'; Resume-VMReplication -VMName 'VM-APP-01' -Resynchronize -ErrorAction SilentlyContinue }
}
for ($i = 0; $i -lt 90; $i++) {
    $r = Get-VMReplication -VMName 'VM-APP-01'
    if ("$($r.State)" -eq 'Replicating') { break }
    Start-Sleep 10
}
if ("$($r.Health)" -ne 'Normal') { Reset-VMReplicationStatistics -VMName 'VM-APP-01' -ErrorAction SilentlyContinue; Start-Sleep 40; $r = Get-VMReplication -VMName 'VM-APP-01' }
"sesudah: $($r.State) | $($r.Health)"
'@

# ================================================================= ringkasan
# Langkah 2-3 dilewati: amati error disk sekarang agar baris ringkasan berdasarkan data, bukan asumsi.
if ($StartStep -gt 2) { $bad = @(Test-NewDiskErrors) }
Write-Host "`n=== Ringkasan ===" -ForegroundColor Cyan
$s = Get-SiteAState 'HV-NODE-01'
$repl = Invoke-VM $s.VmOwner { $r = Get-VMReplication -VMName 'VM-APP-01'; "$($r.State)|$($r.Health)" }
$checks = [ordered]@{
    'Kedua node Up'                     = -not ($s.Nodes | Where-Object { $_ -notmatch '=Up$' })
    'CSV Direct di kedua node'          = -not ($s.Csv | Where-Object { $_ -notmatch '=Direct$' })
    'Tidak ada error disk baru'         = -not $bad
    'VM-APP-01 Online + web menjawab'   = ($s.VmGroup -eq 'Online') -and $web
    "Replikasi Replicating ($repl)"     = $repl -like 'Replicating*'
}
foreach ($k in $checks.Keys) {
    $ok = [bool]$checks[$k]
    Write-Host ("  {0}: {1}" -f $(if ($ok) { 'LULUS' } else { 'GAGAL' }), $k) -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
}
Write-Host "  Bukti (cluster log): $dest" -ForegroundColor Gray
