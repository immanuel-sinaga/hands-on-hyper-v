#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Memeriksa Hyper-V Replica yang diatur manual, di kedua arah, lalu menguji IP failover dengan Test Failover.

.DESCRIPTION
    Jalankan di laptop setelah replikasi VM-APP-01 diaktifkan. Script ini tidak memperbaiki apa pun: setiap
    baris GAGAL disertai cara memperbaikinya.

    Yang diperiksa:
      1. Penerima di HV-DRC-01 dan di kedua node cluster: Kerberos (HTTP) port 80, folder, firewall.
         Aturan firewall-nya sudah ada di Windows, tetapi mati sampai dinyalakan.
      2. Broker CLU-SITEA-RB (10.10.10.31).
      3. Koneksi dua arah: Site A -> HV-DRC-01, dan HV-DRC-01 -> CLU-SITEA-RB (dipakai jika arah replikasi
         dibalik setelah failover). Nama broker yang baru butuh waktu sampai ke DNS Site B, jadi arah kedua
         diulang hingga 10 menit.
      4. Replikasi VM-APP-01: Replicating, Normal, tiap 30 detik; IP failover 10.20.20.100 di replikanya.
      5. Test Failover: HV-DRC-01 menyalakan salinan uji sementara, dan IP 10.20.20.100 harus benar-benar
         diterapkan di dalam Alpine. Salinan uji lalu dihapus; replikasi tidak terganggu.

    WAJIB lulus sebelum Uji 4 (Site A padam).

.PARAMETER SkipTestFailover
    Hanya langkah 1-4, tanpa menyalakan salinan uji.

.NOTES
    Jalankan di : laptop (L0), PowerShell sebagai Administrator, dari folder mana saja
    Sebelumnya  : Prepare-VMApp.ps1, lalu Hyper-V Replica manual
    Password    : password lab yang sama dengan Build-BaseInfra.ps1
    Pemulihan   : Test Failover GAGAL? Salinan uji dibiarkan menyala untuk diperiksa. Hapus dengan
                  Stop-VMFailover -VMName VM-APP-01 di HV-DRC-01.
#>
param([switch]$SkipTestFailover)

$ErrorActionPreference = 'Stop'
$Domain   = 'vdc.lab'
$NetBios  = 'VDC'
$AppVM    = 'VM-APP-01'
$Nodes    = 'HV-NODE-01', 'HV-NODE-02'
$Drc      = 'HV-DRC-01'
$HvHosts  = $Nodes + $Drc
$Broker   = 'CLU-SITEA-RB'
$BrokerIp = '10.10.10.31'
$FwName   = 'Hyper-V Replica HTTP Listener (TCP-In)'
$script:Step   = 'pemeriksaan'
$script:Failed = @()

trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Setelah penyebabnya diperbaiki, jalankan script ini lagi.' -ForegroundColor Yellow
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

function Add-Result([string]$What, [string[]]$Bad, [string]$Good, [string]$Fix) {
    if ($Bad) {
        $script:Failed += $What
        Write-Host "  GAGAL: ${What}: $($Bad -join '; ')" -ForegroundColor Red
        Write-Host "         Perbaiki: $Fix" -ForegroundColor Yellow
    } else { Write-Host "  LULUS: $What -> $Good" -ForegroundColor Green }
}

Write-Host 'Menghubungi server...' -ForegroundColor Cyan
if (-not (Get-Module -ListAvailable -Name Hyper-V)) {
    Add-Problem 'Hyper-V di laptop' 'tidak aktif' 'aktif' 'jalankan script ini di laptop yang dipakai Build-BaseInfra.ps1'
    Stop-IfProblems
}
foreach ($n in @('RTR-01', 'DC-01', 'DC-02') + $HvHosts) {
    $vm = Get-VM -Name $n -ErrorAction SilentlyContinue
    if (-not $vm) { Add-Problem "VM $n" 'tidak ada' 'ada' 'jalankan Build-BaseInfra.ps1' }
    elseif ("$($vm.State)" -ne 'Running') { Add-Problem "VM $n" "$($vm.State)" 'Running' "Hyper-V Manager > $n > Start" }
}
Stop-IfProblems

$sec = Read-Host -AsSecureString 'Password lab (sama dengan saat Build-BaseInfra.ps1)'
$Pw  = [Net.NetworkCredential]::new('', $sec).Password
$DomainCred = [pscredential]::new("$NetBios\Administrator", $sec)

# --- semua server bisa dihubungi (yang masih boot dicoba lagi, total +-2 menit)
Write-Step 'menghubungi ketiga host Hyper-V...'
$left = $HvHosts
for ($i = 0; $i -lt 8; $i++) {
    # Keanggotaan domain dibaca dari Windows: login VDC\Administrator bisa diterima server yang belum bergabung.
    $left = @($left | Where-Object {
        $n = $_
        try {
            $d = Invoke-VM $n $DomainCred { $cs = Get-CimInstance Win32_ComputerSystem; if ($cs.PartOfDomain) { [string]$cs.Domain } else { 'belum bergabung' } }
            if ($d -ne $Domain) { Add-Problem "Domain $n" $d $Domain 'jalankan scripts/02-active-directory/Join-Domain.ps1' }
            $false
        } catch { $true }
    })
    if (-not $left) { break }
    Write-Step "belum bisa login: $($left -join ', ')"
    if ($i -lt 7) { Start-Sleep 15 }
}
foreach ($n in $left) {
    Add-Problem $n 'tidak bisa login lewat PowerShell Direct' "$NetBios\Administrator dengan password lab" `
        'cek password yang diketik, atau tunggu sampai VM selesai boot'
}
Stop-IfProblems

# ================================================================= 1. PENERIMA
Write-Host "`n[1/5] Penerima replika di kedua sisi" -ForegroundColor Cyan
foreach ($n in $HvHosts) {
    $script:Step = "penerima $n"
    $store = if ($n -eq $Drc) { 'R:\Replica' } else { 'C:\ClusterStorage\Volume1\Replica' }
    $r = Invoke-VM $n $DomainCred {
        param($fw)
        $s = Get-VMReplicationServer
        [pscustomobject]@{
            Enabled = [bool]$s.ReplicationEnabled; Auth = "$($s.AllowedAuthenticationType)"; Port = [int]$s.KerberosAuthenticationPort
            Any = [bool]$s.ReplicationAllowedFromAnyServer; Store = "$($s.DefaultStorageLocation)".TrimEnd('\')
            Firewall = [bool](Get-NetFirewallRule -DisplayName $fw -ErrorAction SilentlyContinue | Where-Object { "$($_.Enabled)" -eq 'True' })
        }
    } -ArgumentList $FwName
    $bad = @()
    if (-not $r.Enabled) { $bad += 'belum aktif sebagai Replica server' }
    else {
        if ($r.Auth -notin 'Kerberos', 'CertificateAndKerberos') { $bad += "autentikasi $($r.Auth)" }
        if ($r.Port -ne 80) { $bad += "port $($r.Port)" }
        if (-not $r.Any)    { $bad += 'hanya server tertentu yang diizinkan' }
        if ($r.Store -ne $store) { $bad += "folder $($r.Store)" }
    }
    if ($bad) {
        $where = if ($n -eq $Drc) { "Hyper-V Manager di $n > Hyper-V Settings > Replication Configuration" } else { "Failover Cluster Manager > Roles > $Broker > Replication Settings" }
        Add-Result "Penerima $n" $bad '' ("${where}: Enable this computer as a Replica server, Use Kerberos (HTTP) port 80, Allow replication from any authenticated server, $store" +
            $(if ($n -ne $Drc) { ". Sudah diisi di broker? Terapkan langsung di ${n}: Set-VMReplicationServer -ReplicationEnabled `$true -AllowedAuthenticationType Kerberos -KerberosAuthenticationPort 80 -ReplicationAllowedFromAnyServer `$true -DefaultStorageLocation $store" }))
    } else { Add-Result "Penerima $n" @() "Kerberos port 80, $store" '' }
    Add-Result "Firewall $n" $(if (-not $r.Firewall) { 'aturan masih mati' }) $FwName "di ${n}: Enable-NetFirewallRule -DisplayName '$FwName'"
}

# ================================================================= 2. BROKER
Write-Host "`n[2/5] Broker" -ForegroundColor Cyan
$script:Step = 'broker'
$b = Invoke-VM 'HV-NODE-01' $DomainCred {
    param($name)
    $g = Get-ClusterGroup -Name $name -ErrorAction SilentlyContinue
    $res = @(if ($g) { Get-ClusterResource | Where-Object { "$($_.OwnerGroup)" -eq $name } })
    $ip  = @($res | Where-Object { "$($_.ResourceType)" -eq 'IP Address' })[0]
    $app = Get-ClusterGroup -Name 'VM-APP-01' -ErrorAction SilentlyContinue
    [pscustomobject]@{
        State = "$($g.State)"
        Role  = [bool]($res | Where-Object { "$($_.ResourceType)" -eq 'Virtual Machine Replication Broker' })
        IP    = $(if ($ip) { [string]($ip | Get-ClusterParameter -Name Address).Value } else { '' })
        Owner = [string]$app.OwnerNode.Name
    }
} -ArgumentList $Broker
$bad = @()
if (-not $b.Role) { $bad += 'belum dibuat' }
else {
    if ($b.State -ne 'Online') { $bad += "state $($b.State)" }
    if ($b.IP -ne $BrokerIp)   { $bad += "IP $($b.IP)" }
}
Add-Result $Broker $bad "Online, $BrokerIp" "Failover Cluster Manager > Roles > Configure Role > Hyper-V Replica Broker: $Broker, $BrokerIp"

# ================================================================= 3. KONEKSI DUA ARAH
Write-Host "`n[3/5] Koneksi dua arah" -ForegroundColor Cyan
foreach ($p in @(@{ From = 'HV-NODE-01'; To = "$Drc.$Domain"; Wait = 1 }, @{ From = $Drc; To = "$Broker.$Domain"; Wait = 10 })) {
    $script:Step = "koneksi $($p.From) ke $($p.To)"
    if ($p.Wait -gt 1) { Write-Step "menguji $($p.From) -> $($p.To) (bisa sampai $($p.Wait) menit jika broker baru dibuat)..." }
    $o = @(Invoke-VMAsDomainAdmin -VMName $p.From -TimeoutMin 15 -Body (@'
$deadline = (Get-Date).AddMinutes(__MIN__); $ok = $false; $last = ''
do {
    Clear-DnsClientCache
    try { Test-VMReplicationConnection -ReplicaServerName '__TO__' -ReplicaServerPort 80 -AuthenticationType Kerberos -ErrorAction Stop | Out-Null; $ok = $true }
    catch { $last = $_.Exception.Message; Start-Sleep -Seconds 20 }
} until ($ok -or (Get-Date) -gt $deadline)
if ($ok) { 'KONEKSI-OK' } else { $last }
'@).Replace('__MIN__', "$($p.Wait)").Replace('__TO__', $p.To)) -join ' '
    Add-Result "$($p.From) -> $($p.To)" $(if ($o -notmatch 'KONEKSI-OK') { if ($o.Trim()) { $o.Trim() } else { 'tidak ada jawaban' } }) 'terhubung' 'selesaikan dulu baris GAGAL di atas; lalu cek ping antar situs dan nama itu dengan nslookup'
}

# ================================================================= 4. REPLIKASI
Write-Host "`n[4/5] Replikasi $AppVM" -ForegroundColor Cyan
$script:Step = 'replikasi'
$bad = @(); $fix = "Failover Cluster Manager > Roles > $AppVM > Replication > Enable Replication: $Drc.$Domain, Kerberos port 80, 30 detik"
if (-not $b.Owner) { $bad += "$AppVM bukan peran cluster"; $fix = 'jalankan Prepare-VMApp.ps1' }
else {
    $r = Invoke-VM $b.Owner $DomainCred {
        param($vm)
        $x = Get-VMReplication -VMName $vm -ErrorAction SilentlyContinue
        if ($x) { [pscustomobject]@{ State = "$($x.State)"; Health = "$($x.Health)"; Freq = [int]$x.FrequencySec; To = "$($x.ReplicaServer)" } }
    } -ArgumentList $AppVM
    if (-not $r) { $bad += 'belum diaktifkan' }
    else {
        if ($r.To -notlike "$Drc*") { $bad += "tujuan $($r.To)" }
        if ($r.Freq -ne 30) { $bad += "tiap $($r.Freq) detik"; $fix = "di $($b.Owner): Set-VMReplication -VMName $AppVM -ReplicationFrequencySec 30" }
        if ($r.State -ne 'Replicating' -or $r.Health -ne 'Normal') {
            $bad += "State $($r.State), Health $($r.Health)"
            $fix = $(if ($r.Freq -ne 30) { "$fix; lalu " }) + "salinan awal masih berjalan? Tunggu sampai Replicating. Jika Error atau Suspended, di $($b.Owner): Resume-VMReplication -VMName $AppVM (tambahkan -Resynchronize jika WaitingForStartResynchronize)"
        }
    }
}
Add-Result "$AppVM ke $Drc" $bad 'Replicating, Normal, tiap 30 detik' $fix
$replOk = -not $bad

$n = Invoke-VM $Drc $DomainCred {
    param($vm)
    if (-not (Get-VM -Name $vm -ErrorAction SilentlyContinue)) { return }
    $f = @(Get-VMNetworkAdapterFailoverConfiguration -VMName $vm)[0]
    [pscustomobject]@{ Switch = [string]@(Get-VMNetworkAdapter -VMName $vm)[0].SwitchName; IP = "$($f.IPv4Address)"; Mask = "$($f.IPv4SubnetMask)"; GW = "$($f.IPv4DefaultGateway)"; DNS = "$($f.IPv4PreferredDNSServer)" }
} -ArgumentList $AppVM
$bad = @()
if (-not $n) { $bad += 'replika belum ada' }
else {
    if ($n.Switch -ne 'SET-vSwitch')  { $bad += "Virtual switch '$($n.Switch)'" }
    if ($n.IP   -ne '10.20.20.100')   { $bad += "IP '$($n.IP)'" }
    if ($n.Mask -ne '255.255.255.0')  { $bad += "mask '$($n.Mask)'" }
    if ($n.GW   -ne '10.20.20.1')     { $bad += "gateway '$($n.GW)'" }
    if ($n.DNS  -ne '10.20.20.10')    { $bad += "DNS '$($n.DNS)'" }
}
Add-Result 'IP failover di replika' $bad '10.20.20.100, SET-vSwitch' `
    "Hyper-V Manager di $Drc > $AppVM > Settings > Network Adapter: SET-vSwitch; lalu Failover TCP/IP: 10.20.20.100, 255.255.255.0, gateway 10.20.20.1, DNS 10.20.20.10"
$replOk = $replOk -and -not $bad

# ================================================================= 5. TEST FAILOVER
Write-Host "`n[5/5] Test Failover" -ForegroundColor Cyan
if ($SkipTestFailover) { Write-Step 'dilewati (-SkipTestFailover).' }
elseif (-not $replOk) { Write-Step 'dilewati: perbaiki dulu langkah 4.' }
else {
    $script:Step = 'Test Failover'
    Write-Step 'menyalakan salinan uji dan menunggu IP-nya (maks. 5 menit)...'
    $t = Invoke-VM $Drc $DomainCred {
        param($vm)
        $ErrorActionPreference = 'Stop'
        Get-VMNetworkAdapter -VMName $vm | Set-VMNetworkAdapter -TestReplicaSwitchName 'SET-vSwitch'
        $before = @((Get-VM).Name)
        Start-VMFailover -VMName $vm -AsTest -Confirm:$false | Out-Null
        $test = @(Get-VM | Where-Object { $_.Name -notin $before })[0]
        if (-not $test) { throw 'salinan uji tidak ditemukan setelah Start-VMFailover -AsTest.' }
        Get-VMNetworkAdapter -VMName $test.Name | Where-Object { -not $_.SwitchName } | Connect-VMNetworkAdapter -SwitchName 'SET-vSwitch'
        Start-VM -Name $test.Name
        $deadline = (Get-Date).AddMinutes(5); $ips = @()
        while ((Get-Date) -lt $deadline) {
            $ips = @((Get-VMNetworkAdapter -VMName $test.Name).IPAddresses | Where-Object { $_ -match '^\d+(\.\d+){3}$' })
            if ($ips -contains '10.20.20.100') { break }
            Start-Sleep 10
        }
        $ok = $ips -contains '10.20.20.100'
        if ($ok) { Stop-VMFailover -VMName $vm -Confirm:$false | Out-Null }
        [pscustomobject]@{ Ok = $ok; Name = [string]$test.Name; IPs = ($ips -join ', ') }
    } -ArgumentList $AppVM
    Add-Result 'Test Failover' $(if (-not $t.Ok) { "IP yang dilaporkan: $(if ($t.IPs) { $t.IPs } else { 'belum ada' })" }) '10.20.20.100 diterapkan di dalam Alpine; salinan uji dihapus' `
        "buka konsol '$($t.Name)' di $Drc, login root: cat /var/log/hv_set_ifconfig.log. Setelah itu: Stop-VMFailover -VMName $AppVM"
}

if ($script:Failed) {
    Write-Host "`n$($script:Failed.Count) pemeriksaan GAGAL: $($script:Failed -join ', '). Perbaiki, lalu jalankan script ini lagi." -ForegroundColor Red
    exit 1
}
Write-Host "`nReplika siap: Site A -> Site B berjalan, dan arah baliknya terhubung." -ForegroundColor Green
