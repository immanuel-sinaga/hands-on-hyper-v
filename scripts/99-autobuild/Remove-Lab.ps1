#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Menghapus seluruh lab dari laptop (kebalikan Build-Lab.ps1). TIDAK BISA DIBATALKAN.

.DESCRIPTION
    Yang dihapus:
      - 7 VM lab: RTR-01, DC-01, HV-NODE-01, HV-NODE-02, DC-02, HV-DRC-01, SCVMM-01
        (VM-APP-01 ikut hilang karena ia berada di dalam HV-NODE-01/02 dan HV-DRC-01).
        Hanya VM yang disknya berada di dalam -LabPath; VM bernama sama di lokasi lain dilewati.
      - Switch vSW-SiteA dan vSW-SiteB (beserta IP laptop 10.10.10.254).
      - Sisa sementara Build-Lab: NAT 'LabTempNat', aturan firewall 'Lab temp HTTP 8080'.
      - Folder lab (default C:\HyperV-Lab), termasuk Golden Image, kecuali -KeepGolden.

    Tidak disentuh: folder repo (C:\Lab), file ISO, fitur Hyper-V di laptop.

    -RestoreNATNetwork: buat lagi NAT lama 'NATNetwork' (192.168.10.0/24) yang dihapus sebelum
    Build-Lab, hanya jika switch NATSwitch dengan IP 192.168.10.1 masih ada.

.EXAMPLE
    .\Remove-Lab.ps1
.EXAMPLE
    .\Remove-Lab.ps1 -KeepGolden -RestoreNATNetwork
#>
param(
    [string]$LabPath = 'C:\HyperV-Lab',
    [switch]$KeepGolden,
    [switch]$RestoreNATNetwork,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$LabPath = [IO.Path]::GetFullPath($LabPath).TrimEnd('\')
if ($LabPath.Length -le 3 -or $LabPath -eq $env:SystemRoot -or $LabPath -eq $env:USERPROFILE) {
    throw "LabPath '$LabPath' terlalu berbahaya untuk dihapus. Beri folder lab yang sebenarnya."
}

$VmNames  = 'RTR-01', 'DC-01', 'HV-NODE-01', 'HV-NODE-02', 'DC-02', 'HV-DRC-01', 'SCVMM-01'
$Switches = 'vSW-SiteA', 'vSW-SiteB'

# Pengaman kedua: folder hanya dihapus jika memang berisi folder lab (Golden atau folder VM lab).
if ((Test-Path $LabPath) -and -not (@('Golden') + $VmNames | Where-Object { Test-Path (Join-Path $LabPath $_) })) {
    throw "$LabPath tidak terlihat seperti folder lab (tidak ada Golden\ atau folder VM lab di dalamnya). Tidak ada yang dihapus."
}

function Test-UnderLab([string]$p) { $p -and ([IO.Path]::GetFullPath($p)).StartsWith("$LabPath\", [StringComparison]::OrdinalIgnoreCase) }

# ---------------------------------------------------------------- daftar yang akan dihapus
$vms = foreach ($n in $VmNames) {
    $vm = Get-VM -Name $n -ErrorAction SilentlyContinue
    if (-not $vm) { continue }
    $disks = @((Get-VMHardDiskDrive -VMName $n).Path)
    if ($disks.Count -and -not ($disks | Where-Object { -not (Test-UnderLab $_) })) { $vm }
    else { Write-Warning "$n dilewati: disknya tidak berada di dalam $LabPath ($($disks -join ', '))." }
}
$sws = foreach ($s in $Switches) { Get-VMSwitch -Name $s -ErrorAction SilentlyContinue }

Write-Host "`nAkan DIHAPUS PERMANEN:" -ForegroundColor Red
Write-Host "  VM      : $(if ($vms) { ($vms.Name) -join ', ' } else { '(tidak ada)' })"
Write-Host "  Switch  : $(if ($sws) { ($sws.Name) -join ', ' } else { '(tidak ada)' })"
Write-Host "  Folder  : $LabPath $(if ($KeepGolden) { '(kecuali Golden\)' })$(if (-not (Test-Path $LabPath)) { ' (tidak ada)' })"
Write-Host "  Lainnya : NAT LabTempNat, firewall 'Lab temp HTTP 8080', IP laptop 10.10.10.254 (jika ada)"
if ($RestoreNATNetwork) { Write-Host "  Lalu    : NAT lama 'NATNetwork' 192.168.10.0/24 dibuat lagi" -ForegroundColor Yellow }
if (-not $Force) {
    if ((Read-Host "`nKetik HAPUS untuk melanjutkan") -cne 'HAPUS') { Write-Host 'Dibatalkan. Tidak ada yang diubah.'; return }
}

# ---------------------------------------------------------------- VM
foreach ($vm in $vms) {
    if ($vm.State -ne 'Off') { Stop-VM -Name $vm.Name -TurnOff -Force }
    Remove-VM -Name $vm.Name -Force
    Write-Host "VM $($vm.Name) dihapus." -ForegroundColor Green
}

# ---------------------------------------------------------------- jaringan laptop
Get-NetNat -Name 'LabTempNat' -ErrorAction SilentlyContinue | Remove-NetNat -Confirm:$false
Get-NetFirewallRule -DisplayName 'Lab temp HTTP 8080' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
Get-NetIPAddress -IPAddress 10.10.10.254 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false
foreach ($s in $sws) {
    Remove-VMSwitch -Name $s.Name -Force
    Write-Host "Switch $($s.Name) dihapus." -ForegroundColor Green
}

# ---------------------------------------------------------------- folder lab
if (Test-Path $LabPath) {
    # Lepas VHD yang mungkin masih ter-mount dari folder lab.
    Get-ChildItem $LabPath -Recurse -Include *.vhdx -ErrorAction SilentlyContinue | ForEach-Object {
        $v = Get-VHD -Path $_.FullName -ErrorAction SilentlyContinue
        if ($v -and $v.Attached) { Dismount-VHD -Path $_.FullName }
    }
    $golden = Join-Path $LabPath 'Golden'
    Get-ChildItem $LabPath -Force | Where-Object { -not ($KeepGolden -and $_.FullName -eq $golden) } | ForEach-Object {
        Get-ChildItem $_.FullName -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object { $_.IsReadOnly = $false }
        if (-not $_.PSIsContainer) { $_.IsReadOnly = $false }
        Remove-Item $_.FullName -Recurse -Force
    }
    if (-not $KeepGolden) { Remove-Item $LabPath -Force -Recurse -ErrorAction SilentlyContinue }
    Write-Host "Folder $LabPath dihapus$(if ($KeepGolden) { ' (Golden\ disimpan)' })." -ForegroundColor Green
}

# ---------------------------------------------------------------- NAT lama (opsional)
if ($RestoreNATNetwork) {
    if (Get-NetNat -Name 'NATNetwork' -ErrorAction SilentlyContinue) {
        Write-Host 'NAT NATNetwork sudah ada.' -ForegroundColor Yellow
    } elseif (Get-NetIPAddress -IPAddress 192.168.10.1 -ErrorAction SilentlyContinue) {
        New-NetNat -Name 'NATNetwork' -InternalIPInterfaceAddressPrefix '192.168.10.0/24' | Out-Null
        Write-Host 'NAT NATNetwork (192.168.10.0/24) dibuat lagi.' -ForegroundColor Green
    } else {
        Write-Warning 'NATNetwork tidak dibuat: tidak ada adaptor dengan IP 192.168.10.1 (switch NATSwitch).'
    }
}

# ---------------------------------------------------------------- cek akhir
Write-Host "`nSisa yang masih ada (seharusnya kosong):" -ForegroundColor Cyan
$left = @()
$left += @($VmNames | ForEach-Object { Get-VM -Name $_ -ErrorAction SilentlyContinue } | ForEach-Object { "VM $($_.Name)" })
$left += @($Switches | ForEach-Object { Get-VMSwitch -Name $_ -ErrorAction SilentlyContinue } | ForEach-Object { "Switch $($_.Name)" })
if (-not $KeepGolden -and (Test-Path $LabPath)) { $left += "Folder $LabPath" }
if ($left) { $left | ForEach-Object { Write-Host "  $_" -ForegroundColor Yellow } } else { Write-Host '  (kosong) Lab sudah bersih.' -ForegroundColor Green }
