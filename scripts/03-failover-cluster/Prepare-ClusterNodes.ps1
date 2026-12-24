#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Menyiapkan HV-NODE-01 dan HV-NODE-02 untuk cluster: memasang Failover Clustering dan MPIO, lalu mengisi
    daftar perangkat MPIO SEBELUM disk iSCSI dihubungkan.

.DESCRIPTION
    Jalankan di laptop. Semua VM dihubungi lewat PowerShell Direct: tidak perlu login atau menyalin script
    ke dalam VM.

    Yang harus sudah dikerjakan manual di DC-01 (Server Manager > File and Storage Services > iSCSI):
      - role iSCSI Target Server terpasang;
      - dua iSCSI virtual disk: 1 GB (quorum) dan 40 GB (CSV);
      - satu target untuk keduanya, dengan initiator 10.10.10.21 dan 10.10.10.22.

    Yang TIDAK dikerjakan script ini (manual sesudahnya): menghubungkan disk iSCSI, memformatnya, membuat
    cluster CLU-SITEA, disk witness, dan CSV.

    Dua hal yang dipasang di kedua node:
      Failover Clustering : fitur cluster Windows (WSFC). Manualnya satu perintah per node, tanpa restart:
                            Install-WindowsFeature Failover-Clustering -IncludeManagementTools
      Multipath I/O (MPIO): mengelola beberapa jalur ke storage yang sama. Di lab ini jalurnya cuma SATU per
                            node (redundansi link sudah ditangani SET), jadi fungsi itu belum dipakai.
                            MPIO tetap dipasang karena SCVMM mengharapkannya di host yang memakai iSCSI.

    Kenapa daftar MPIO diisi sebelum disk terhubung:
      Saat host ditambahkan ke SCVMM, SCVMM menulis daftar storage yang didukungnya ke pengaturan MPIO host.
      Jika disk iSCSI sedang dipakai, jalurnya bisa terputus sesaat: di uji lab ini (16-12-2026) CSV masuk
      paused dan VM-APP-01 berhenti. Jika daftarnya sudah terisi, SCVMM tidak perlu mengubahnya.
      Cara ini dari Microsoft: https://learn.microsoft.com/system-center/vmm/hyper-v-mpio
      Isi daftar (NETAPP, EMC, HP, dst.) adalah merek storage enterprise; tidak ada yang dipakai di lab.

    Urutan kerja:
      0. PEMERIKSAAN iSCSI Target di DC-01 dan kesiapan kedua node. Jika ada yang tidak sesuai, script
         menampilkan SEMUA masalah beserta cara memperbaikinya, lalu berhenti tanpa mengubah apa pun.
      1. Pasang Failover Clustering dan MPIO di kedua node, lalu restart jika diperlukan.
      2. MPIO: aktifkan untuk iSCSI dan isi daftar perangkat. Nyalakan layanan iSCSI Initiator.
      3. Uji: fitur, daftar MPIO, layanan, dan koneksi ke DC-01 port 3260.

    Yang sudah terpasang dilewati, jadi script aman dijalankan ulang.

.EXAMPLE
    # PowerShell sebagai Administrator
    Set-ExecutionPolicy -Scope Process Bypass -Force
    & 'C:\hands-on-hyper-v\scripts\03-failover-cluster\Prepare-ClusterNodes.ps1'

.NOTES
    Jalankan di : laptop (L0), PowerShell sebagai Administrator, dari folder mana saja
    Sebelumnya  : scripts/02-active-directory/Join-Domain.ps1, lalu iSCSI Target manual di DC-01
    Sesudahnya  : manual di HV-NODE-01 dan HV-NODE-02 (login VDC\Administrator): iSCSI Initiator
                  (iscsicpl.exe) > Discovery > Discover Portal 10.10.10.10, lalu Targets > Connect dengan
                  "Add this connection to the list of Favorite Targets" dan "Enable multi-path" dicentang.
    Password    : password lab yang sama dengan Build-BaseInfra.ps1
    Pemulihan   : script berhenti di tengah? Perbaiki penyebabnya, lalu jalankan lagi.
#>

$ErrorActionPreference = 'Stop'
$Domain   = 'vdc.lab'
$NetBios  = 'VDC'
$TargetIp = '10.10.10.10'
$Nodes = @(
    @{ Name = 'HV-NODE-01'; IP = '10.10.10.21' }
    @{ Name = 'HV-NODE-02'; IP = '10.10.10.22' }
)
$LunSizes = '1, 40'   # GB
# Daftar perangkat MPIO yang ditulis SCVMM saat host ditambahkan (diamati 16-12-2026 pada SCVMM 2025).
# Format: VendorId|ProductId.
$VmmMpioIds = @(
    'NETAPP|LUN', 'NETAPP|LUN C-Mode', 'EMC|SYMMETRIX', 'HP|HSV300', 'DGC|DISK', 'DGC|LUNZ', 'DGC|RAID 0',
    'DGC|RAID 1', 'DGC|RAID 10', 'DGC|RAID 3', 'DGC|RAID 5', 'DGC|VRAID', '3PARdata|VV', 'EQLOGIC_|100E-00',
    'IBM|2145'
)
$script:Step = 'pemeriksaan'

trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Setelah penyebabnya diperbaiki, jalankan script ini lagi; yang sudah terpasang dilewati.' -ForegroundColor Yellow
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

# Keadaan satu node. Dipakai untuk pemeriksaan, menunggu restart, dan uji akhir.
$NodeBlock = {
    param([string[]]$ids, $targetIp)
    $cs   = Get-CimInstance Win32_ComputerSystem
    $mpio = "$((Get-WindowsFeature Multipath-IO).InstallState)"
    $have = @(); $claim = $false
    if ($mpio -eq 'Installed') {
        $have  = @(Get-MSDSMSupportedHW | ForEach-Object { "$($_.VendorId)|$($_.ProductId)" })
        $claim = [bool](Get-MSDSMAutomaticClaimSettings)['iSCSI']
    }
    $svc = Get-Service MSiSCSI
    $connected = $false
    if ("$($svc.Status)" -eq 'Running') {
        # Favorite Targets ikut dihitung: tersambung sendiri setelah restart.
        $fav = Get-CimInstance -Namespace root/wmi -ClassName MSiSCSIInitiator_PersistentLoginClass -ErrorAction SilentlyContinue
        $connected = [bool](@(Get-IscsiSession -ErrorAction SilentlyContinue) + @($fav) | Where-Object { $_ })
    }
    $tcp = [Net.Sockets.TcpClient]::new()
    try { $port = $tcp.ConnectAsync($targetIp, 3260).Wait(3000) } catch { $port = $false } finally { $tcp.Dispose() }
    [pscustomobject]@{
        Domain    = $(if ($cs.PartOfDomain) { [string]$cs.Domain } else { 'belum bergabung' })
        IP        = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -like '10.*' } | ForEach-Object { $_.IPAddress })
        Boot      = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('s')
        Cluster   = "$((Get-WindowsFeature Failover-Clustering).InstallState)"
        Mpio      = $mpio
        Claim     = $claim
        Missing   = @($ids | Where-Object { $have -notcontains $_ })
        Service   = "$($svc.Status)" -eq 'Running' -and "$($svc.StartType)" -eq 'Automatic'
        Connected = $connected
        Port      = $port
    }
}
function Get-NodeState([string]$VMName) { Invoke-VM $VMName $DomainCred $NodeBlock -ArgumentList $VmmMpioIds, $TargetIp }
function Test-MpioReady($State) { $State.Mpio -eq 'Installed' -and $State.Claim -and -not @($State.Missing).Count }

# ================================================================= 0. PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan
if (-not (Get-Module -ListAvailable -Name Hyper-V)) {
    Add-Problem 'Hyper-V di laptop' 'tidak aktif' 'aktif' 'jalankan script ini di laptop yang dipakai Build-BaseInfra.ps1'
    Stop-IfProblems
}
$names = @('DC-01') + $Nodes.Name
foreach ($n in $names) {
    $vm = Get-VM -Name $n -ErrorAction SilentlyContinue
    if (-not $vm) { Add-Problem "VM $n" 'tidak ada' 'ada' 'jalankan Build-BaseInfra.ps1' }
    elseif ("$($vm.State)" -ne 'Running') { Add-Problem "VM $n" "$($vm.State)" 'Running' "Hyper-V Manager > $n > Start" }
}
Stop-IfProblems

$sec = Read-Host -AsSecureString 'Password lab (sama dengan saat Build-BaseInfra.ps1)'
$DomainCred = [pscredential]::new("$NetBios\Administrator", $sec)

# --- ketiga server bisa dihubungi (yang masih boot dicoba lagi, total +-2 menit)
Write-Step 'menghubungi DC-01, HV-NODE-01, dan HV-NODE-02...'
$left = $names
for ($i = 0; $i -lt 8; $i++) {
    $left = @($left | Where-Object { try { Invoke-VM $_ $DomainCred { $env:COMPUTERNAME } | Out-Null; $false } catch { $true } })
    if (-not $left) { break }
    Write-Step "belum bisa login: $($left -join ', ')"
    if ($i -lt 7) { Start-Sleep 15 }
}
foreach ($n in $left) {
    Add-Problem $n 'tidak bisa login lewat PowerShell Direct' "$NetBios\Administrator dengan password lab" `
        'cek password yang diketik, tunggu sampai VM selesai boot, dan pastikan Join-Domain.ps1 sudah selesai'
}
Stop-IfProblems

# --- DC-01: iSCSI Target
$script:Step = 'membaca iSCSI Target di DC-01'
$gui = 'di DC-01: Server Manager > File and Storage Services > iSCSI'
$t = Invoke-VM 'DC-01' $DomainCred {
    $ErrorActionPreference = 'Stop'
    if (-not (Get-WindowsFeature FS-iSCSITarget-Server).Installed) { return [pscustomobject]@{ Role = $false; Targets = @() } }
    $size = @{}
    Get-IscsiVirtualDisk | ForEach-Object { $size["$($_.Path)"] = [math]::Round($_.Size / 1GB) }
    [pscustomobject]@{
        Role    = $true
        Targets = @(Get-IscsiServerTarget | ForEach-Object {
            [pscustomobject]@{
                Name  = [string]$_.TargetName
                Ids   = (@($_.InitiatorIds | ForEach-Object { "$_" -replace '^IPAddress:' } | Sort-Object) -join ', ')
                Sizes = (@($_.LunMappings | ForEach-Object { $size["$($_.Path)"] } | Sort-Object) -join ', ')
            }
        })
    }
}
$script:Step = 'pemeriksaan'
$wantIds = $Nodes.IP -join ', '
if (-not $t.Role) {
    Add-Problem 'iSCSI Target di DC-01' 'role belum terpasang' 'role terpasang, dua disk, satu target' `
        'di DC-01: Server Manager > Add roles > File and Storage Services > File and iSCSI Services > iSCSI Target Server, lalu buat dua disk dan targetnya'
} elseif (-not @($t.Targets).Count) {
    Add-Problem 'Target iSCSI di DC-01' 'tidak ada' "satu target untuk disk 1 GB dan 40 GB" "$gui > New iSCSI Virtual Disk"
} else {
    # Lebih dari satu target? Pakai yang paling mendekati, supaya pesannya tentang target yang benar.
    $best = @($t.Targets | Sort-Object { [int]($_.Ids -eq $wantIds) + [int]($_.Sizes -eq $LunSizes) } -Descending)[0]
    if ($best.Ids -ne $wantIds) {
        Add-Problem "Initiator target $($best.Name)" $(if ($best.Ids) { $best.Ids } else { 'kosong' }) $wantIds `
            "$gui > iSCSI Targets > $($best.Name) > Properties > Initiators: Add, tipe IP Address, hanya kedua IP itu"
    }
    if ($best.Sizes -ne $LunSizes) {
        Add-Problem "Disk di target $($best.Name)" $(if ($best.Sizes) { "$($best.Sizes) GB" } else { 'tidak ada' }) "$LunSizes GB" `
            "$gui > iSCSI Virtual Disks: disk 1 GB dan 40 GB harus masuk ke target yang sama (klik kanan disk > Assign iSCSI Virtual Disk). Ukuran salah? Remove, lalu buat lagi"
    }
}

# --- kedua node
$state = @{}
foreach ($node in $Nodes) {
    $n = $node.Name; $script:Step = "membaca $n"
    $s = $state[$n] = Get-NodeState $n
    $script:Step = 'pemeriksaan'
    if ($s.Domain -ne $Domain) { Add-Problem "Domain $n" $s.Domain $Domain 'jalankan scripts/02-active-directory/Join-Domain.ps1' }
    if ($s.IP -notcontains $node.IP) {
        Add-Problem "IP $n" $(if ($s.IP) { $s.IP -join ', ' } else { 'tidak ada' }) $node.IP `
            "di ${n}: ncpa.cpl > vEthernet (SET-vSwitch) > IPv4: $($node.IP), mask 255.255.255.0, gateway 10.10.10.1, DNS 10.10.10.10 dan 10.20.20.10"
    } elseif ($t.Role -and -not $s.Port) {
        Add-Problem "Koneksi $n ke ${TargetIp}:3260" 'gagal' 'terhubung' "di ${n}: ping $TargetIp. Di DC-01: services.msc > Microsoft iSCSI Software Target harus Running"
    }
    if ($s.Connected -and -not (Test-MpioReady $s)) {
        Add-Problem "Urutan di $n" 'iSCSI sudah dihubungkan, MPIO belum siap' 'MPIO disiapkan sebelum disk terhubung' `
            "di ${n}: iscsicpl.exe > Targets > Disconnect, dan Favorite Targets > Remove. Hubungkan lagi setelah script ini selesai"
    }
}
Stop-IfProblems
Write-Host '  Semua pemeriksaan lulus: iSCSI Target di DC-01 dan kedua node siap.' -ForegroundColor Green

# ================================================================= 1. FITUR
Write-Host "`n[1/3] Failover Clustering dan MPIO" -ForegroundColor Cyan
$restarted = @()
foreach ($node in $Nodes) {
    $n = $node.Name; $s = $state[$n]; $script:Step = "memasang fitur di $n"
    if ($s.Cluster -eq 'Installed' -and $s.Mpio -eq 'Installed') { Write-Step "$n sudah terpasang, dilewati."; continue }
    Write-Step "${n}: memasang..."
    $r = Invoke-VM $n $DomainCred {
        $ErrorActionPreference = 'Stop'
        $x = Install-WindowsFeature Failover-Clustering, Multipath-IO -IncludeManagementTools -WarningAction SilentlyContinue
        if (-not $x.Success) { throw 'Install-WindowsFeature gagal.' }
        "$($x.RestartNeeded)"
    }
    # MPIO baru bisa diatur setelah restart.
    if ($s.Mpio -ne 'Installed' -or $r -ne 'No') {
        Write-Host "  $n terpasang, restart." -ForegroundColor Green
        try { Invoke-VM $n $DomainCred { Restart-Computer -Force } } catch {}   # sesi terputus karena restart: normal
        $restarted += $n
    } else { Write-Host "  $n terpasang." -ForegroundColor Green }
}
foreach ($n in $restarted) {
    $script:Step = "menunggu $n setelah restart"; Write-Step "menunggu $n siap..."
    $deadline = (Get-Date).AddMinutes(20); $ok = $false; $last = 'tidak menjawab'
    while (-not $ok -and (Get-Date) -lt $deadline) {
        Start-Sleep 15
        try {
            $s = Get-NodeState $n
            $ok = $s.Boot -ne $state[$n].Boot -and $s.Mpio -eq 'Installed' -and $s.Cluster -eq 'Installed'
            $last = "MPIO $($s.Mpio), Failover Clustering $($s.Cluster)"
        } catch { $last = $_.Exception.Message }
    }
    if (-not $ok) { throw "$n belum siap dalam 20 menit: $last" }
}

# ================================================================= 2. MPIO
Write-Host "`n[2/3] MPIO dan layanan iSCSI Initiator" -ForegroundColor Cyan
foreach ($node in $Nodes) {
    $n = $node.Name; $script:Step = "mengatur MPIO di $n"
    $s = Get-NodeState $n
    if ((Test-MpioReady $s) -and $s.Service) { Write-Step "$n sudah diatur, dilewati."; continue }
    if ($s.Connected -and -not (Test-MpioReady $s)) {
        throw "iSCSI di $n sudah terhubung sebelum MPIO siap. Di ${n}: iscsicpl.exe > Targets > Disconnect, dan Favorite Targets > Remove"
    }
    Invoke-VM $n $DomainCred {
        param([string[]]$missing, $claim)
        $ErrorActionPreference = 'Stop'
        if (-not $claim) { Enable-MSDSMAutomaticClaim -BusType iSCSI | Out-Null }
        foreach ($i in $missing) { $v, $p = $i -split '\|', 2; New-MSDSMSupportedHW -VendorId $v -ProductId $p | Out-Null }
        Set-Service MSiSCSI -StartupType Automatic
        Start-Service MSiSCSI
    } -ArgumentList @($s.Missing), $s.Claim
    Write-Host "  ${n}: MPIO aktif untuk iSCSI, $(@($s.Missing).Count) entri daftar ditambahkan." -ForegroundColor Green
}

# ================================================================= 3. UJI
Write-Host "`n[3/3] Uji kedua node" -ForegroundColor Cyan
$failed = @()
foreach ($node in $Nodes) {
    $n = $node.Name; $script:Step = "uji $n"
    # Jaringan bisa butuh waktu setelah restart.
    for ($i = 0; $i -lt 12; $i++) { $s = Get-NodeState $n; if ($s.Port) { break }; Start-Sleep 10 }
    $bad = @()
    if ($s.Cluster -ne 'Installed') { $bad += "Failover Clustering $($s.Cluster)" }
    if ($s.Mpio -ne 'Installed')    { $bad += "MPIO $($s.Mpio)" }
    elseif (-not $s.Claim)          { $bad += 'MPIO belum aktif untuk iSCSI' }
    if (@($s.Missing).Count)        { $bad += "daftar MPIO kurang: $($s.Missing -join ', ')" }
    if (-not $s.Service)            { $bad += 'layanan iSCSI Initiator tidak berjalan' }
    if (-not $s.Port)               { $bad += "tidak bisa menghubungi ${TargetIp}:3260" }
    if ($bad) { $failed += "$n ($($bad -join '; '))"; Write-Host "  GAGAL: ${n}: $($bad -join '; ')" -ForegroundColor Red }
    else { Write-Host "  LULUS: $n -> Failover Clustering, MPIO, ${TargetIp}:3260" -ForegroundColor Green }
}
if ($failed) { $script:Step = 'uji kedua node'; throw ($failed -join '; ') }

Write-Host "`nKedua node siap. Selanjutnya manual: iSCSI Initiator di HV-NODE-01 dan HV-NODE-02 (portal $TargetIp)," -ForegroundColor Green
Write-Host 'lalu format disk dan buat cluster CLU-SITEA di HV-NODE-01.' -ForegroundColor Green
