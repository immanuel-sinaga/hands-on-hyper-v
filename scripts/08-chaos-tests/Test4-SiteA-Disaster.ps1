#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Uji 4 - Bencana total Site A + Unplanned Failover ke HV-DRC-01.

.DESCRIPTION
    Tiga bagian, dijalankan di mesin berbeda:

    Bagian 1 (laptop L0):  -Step Isolate
        Simulasi "Site A padam": putus NIC SiteA di RTR-01 LALU matikan paksa (Turn Off) DC-01, HV-NODE-01,
        HV-NODE-02. Dengan begitu VM-APP-01 asli di Site A benar-benar mati, tidak ada dua salinan hidup
        bersamaan, dan RAM laptop lega. Pakai -KeepSiteARunning jika hanya ingin mensimulasikan putusnya link
        antar situs (VM asli tetap hidup; narasikan sebagai "WAN putus", bukan "Site A padam").

    Bagian 2 (HV-DRC-01):   -Step Failover
        Start-VMFailover + Start-VM pada replika VM-APP-01. VM boot di Site B dan hv_set_ifconfig menerapkan
        IP failover 10.20.20.100 (dari 07-replica\01-Setup-Replication.ps1 (atau Failover TCP/IP manual)).
        Replikasi asinkron 30 detik: perubahan dalam 30 detik terakhir sebelum bencana bisa hilang (RPO).

    Bagian 3 (HV-DRC-01):   -Step Commit
        Complete-VMFailover: mengunci hasil failover (titik pemulihan lain dihapus). Untuk gladi, JANGAN commit:
        batalkan dengan Stop-VMFailover -VMName VM-APP-01, lalu Restore-AfterTests.ps1.

    Selama uji, SCVMM-01 dan DC-02 di Site B tetap hidup.

    SEBELUM UJI 4 (di luar kamera): nyalakan kembali node yang dimatikan di Uji 3 dan tunggu Up, lalu pastikan
    replikasi sehat: Restore-AfterTests.ps1 (dari laptop) atau, di node pemilik VM-APP-01,
    Get-VMReplication -VMName VM-APP-01 harus Health = Normal. Tanpa ini replika bisa tertinggal dan uji gagal
    atau memakai data lama.

    Di video (Scene 8.5) dilakukan lewat GUI: Hyper-V Manager laptop (RTR-01 > SiteA > Not connected; Turn Off
    ketiga VM Site A), lalu Hyper-V Manager di HV-DRC-01 > VM-APP-01 > Replication > Failover. Commit di GUI:
    Replication > Remove Recovery Points (= Complete-VMFailover); batal: Replication > Cancel Failover
    (= Stop-VMFailover). Perintahnya (slide 15) sama dengan isi skrip ini.

    Pemeriksaan dulu di setiap bagian; jika tidak sesuai, skrip menjelaskan dan berhenti tanpa mengubah apa pun.

.NOTES
    Video       : Scene 8.5 (Uji 4), GUI di Hyper-V Manager
    Jalankan di : -Step Isolate di laptop; -Step Failover dan -Step Commit di HV-DRC-01
    Sebelumnya  : Test3-Node-Hard-Crash.ps1, node menyala lagi, replikasi Normal
    Sesudahnya  : dari SCVMM-01 atau DC-02: ping 10.20.20.100 dan http://10.20.20.100
    Pemulihan   : Restore-AfterTests.ps1 (dari laptop)
#>
param(
    [Parameter(Mandatory)]
    [ValidateSet('Isolate', 'Failover', 'Commit')]
    [string]$Step,
    [switch]$KeepSiteARunning
)

$ErrorActionPreference = 'Stop'
$vm = 'VM-APP-01'
$siteA = 'HV-NODE-01', 'HV-NODE-02', 'DC-01'
$problems = @()
function Stop-IfProblems {
    if (-not $script:problems) { return }
    $script:problems | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "`nTidak ada yang diubah. Perbaiki masalah di atas, lalu jalankan skrip ini lagi." -ForegroundColor Yellow
    exit 1
}

switch ($Step) {
    'Isolate' {
        if (-not (Get-VM -Name 'RTR-01' -ErrorAction SilentlyContinue)) {
            $problems += "[GAGAL] Mesin: ditemukan '$env:COMPUTERNAME tanpa VM RTR-01', seharusnya 'laptop (L0)'.`n        Perbaiki: -Step Isolate dijalankan di laptop; -Step Failover dan -Step Commit di HV-DRC-01"
        } else {
            foreach ($n in 'DC-02', 'HV-DRC-01') {
                $v = Get-VM -Name $n -ErrorAction SilentlyContinue
                if (-not $v -or "$($v.State)" -ne 'Running') {
                    $problems += "[GAGAL] ${n} (Site B): ditemukan '$(if ($v) { $v.State } else { 'tidak ada' })', seharusnya 'Running'.`n        Perbaiki: Start-VM -Name $n dulu; Site B harus hidup saat Site A dipadamkan"
                }
            }
            if ("$((Get-VM -Name 'SCVMM-01' -ErrorAction SilentlyContinue).State)" -ne 'Running') {
                Write-Warning 'SCVMM-01 tidak berjalan: uji tetap bisa, tetapi konsol SCVMM tidak bisa ditunjukkan.'
            }
        }
        Stop-IfProblems

        $nic = Get-VMNetworkAdapter -VMName 'RTR-01' -Name 'SiteA'
        if ($nic.SwitchName) {
            Write-Host 'Memutus NIC SiteA di RTR-01...' -ForegroundColor Red
            Disconnect-VMNetworkAdapter -VMName 'RTR-01' -Name 'SiteA'
        } else { Write-Host 'NIC SiteA di RTR-01 sudah terputus.' -ForegroundColor DarkGray }
        if (-not $KeepSiteARunning) {
            Write-Host "Mematikan paksa Site A: $($siteA -join ', ')..." -ForegroundColor Red
            # Lewati VM yang sudah mati (mis. HV-NODE-02 setelah Uji 3) agar DC-01 tetap ikut dimatikan.
            foreach ($name in $siteA) {
                if ((Get-VM -Name $name).State -eq 'Off') { Write-Host "$name sudah mati, dilewati." -ForegroundColor DarkGray }
                else { Stop-VM -Name $name -TurnOff -Force }
            }
        }
        $state = if ($KeepSiteARunning) { 'Link antar situs putus (Site A masih hidup)' } else { 'Site A padam' }
        Write-Host "$state. Lanjutkan -Step Failover di HV-DRC-01." -ForegroundColor Yellow
        Write-Host 'Pulihkan nanti: Restore-AfterTests.ps1 (dari laptop)'
    }
    'Failover' {
        $r = $null
        if ($env:COMPUTERNAME -ne 'HV-DRC-01') {
            $problems += "[GAGAL] Mesin: ditemukan '$env:COMPUTERNAME', seharusnya 'HV-DRC-01'.`n        Perbaiki: jalankan -Step Failover di HV-DRC-01"
        } elseif (-not (Get-VM -Name $vm -ErrorAction SilentlyContinue)) {
            $problems += "[GAGAL] Replika ${vm}: ditemukan 'tidak ada', seharusnya 'ada di HV-DRC-01'.`n        Perbaiki: jalankan 07-replica\01-Setup-Replication.ps1 (atau Enable Replication manual) dan tunggu salinan awal selesai"
        } else {
            $r = Get-VMReplication -VMName $vm
            if ("$($r.State)" -notin 'Replicating', 'FailedOverWaitingCompletion') {
                $problems += "[GAGAL] Replikasi ${vm} di HV-DRC-01: ditemukan '$($r.State)', seharusnya 'Replicating'.`n        Perbaiki: salinan awal belum selesai atau replikasi bermasalah; lihat Get-VMReplication di node pemilik (Restore-AfterTests.ps1)"
            }
            if (-not (Get-VMNetworkAdapterFailoverConfiguration -VMName $vm | Where-Object IPv4Address)) {
                Write-Warning 'Failover TCP/IP belum diisi: VM akan bangun dengan IP Site A. Jalankan 07-replica\01-Setup-Replication.ps1 (atau Failover TCP/IP manual) dulu jika ingin IP 10.20.20.100.'
            }
        }
        Stop-IfProblems

        if ("$($r.State)" -eq 'FailedOverWaitingCompletion') { Write-Host 'Failover sudah dimulai sebelumnya, dilewati.' -ForegroundColor DarkGray }
        else {
            Write-Host "Unplanned Failover $vm di $env:COMPUTERNAME..." -ForegroundColor Red
            Start-VMFailover -VMName $vm -Confirm:$false
        }
        if ((Get-VM -Name $vm).State -ne 'Running') { Start-VM -Name $vm }
        Write-Host 'Cek dari SCVMM-01 atau DC-02: ping 10.20.20.100 dan http://10.20.20.100' -ForegroundColor Green
        Write-Host 'Rekaman: -Step Commit. Gladi: Stop-VMFailover -VMName VM-APP-01, lalu Restore-AfterTests.ps1.' -ForegroundColor Yellow
    }
    'Commit' {
        if ($env:COMPUTERNAME -ne 'HV-DRC-01') {
            $problems += "[GAGAL] Mesin: ditemukan '$env:COMPUTERNAME', seharusnya 'HV-DRC-01'.`n        Perbaiki: jalankan -Step Commit di HV-DRC-01"
        } else {
            $r = Get-VMReplication -VMName $vm -ErrorAction SilentlyContinue
            $v = Get-VM -Name $vm -ErrorAction SilentlyContinue
            if ("$($r.State)" -ne 'FailedOverWaitingCompletion' -or "$($v.State)" -ne 'Running') {
                $problems += "[GAGAL] ${vm}: ditemukan 'replikasi $($r.State), VM $($v.State)', seharusnya 'FailedOverWaitingCompletion, Running'.`n        Perbaiki: jalankan -Step Failover dulu dan pastikan ping 10.20.20.100 berhasil"
            }
        }
        Stop-IfProblems
        Complete-VMFailover -VMName $vm -Confirm:$false
        Write-Host 'Failover dikonfirmasi. Titik pemulihan lain dihapus.' -ForegroundColor Green
    }
}
