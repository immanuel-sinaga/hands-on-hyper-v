#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Menyiapkan laptop (L0) dalam satu langkah: Golden Image, dua virtual switch, dan 7 VM lab.

.DESCRIPTION
    Jalankan dari folder media (folder berisi ISO yang sudah diunduh). Skrip mencari sendiri:
      - ISO Windows Server 2025 : ISO di folder ini yang berisi edisi Standard (Desktop Experience)
      - ISO Alpine              : alpine-virt-<versi>-x86_64.iso (versi tertinggi jika ada beberapa)

    Urutan kerja:
      0. PEMERIKSAAN. Semua diperiksa dulu: Hyper-V, media, ruang disk, serta switch dan VM lab yang
         sudah ada. Jika ada yang tidak sesuai, skrip menampilkan SEMUA masalah beserta cara
         memperbaikinya, lalu berhenti tanpa mengubah apa pun. Skrip tidak pernah memperbaiki,
         menimpa, atau menghapus VM/switch yang dibuat orang.
      1. Golden Image (40 GB) langsung dari ISO Windows. Image yang baru diterapkan dari install.wim
         belum pernah boot, jadi tidak perlu sysprep: setiap VM menjalankan specialize + OOBE sendiri
         (SID unik). File ditandai read-only: VM hanya menulis ke differencing disk masing-masing.
      2. Switch Internal vSW-SiteA dan vSW-SiteB (tanpa VLAN, laptop tidak diberi IP; antar-situs
         dihubungkan RTR-01).
      3. VM level-1 sesuai rencana lab (tabel $vms di bawah = satu-satunya salinan rencana VM di repo):
         - VM Windows: differencing disk dari Golden Image. SCVMM-01 diperbesar ke 60 GB
           (partisi C: ikut diperluas sebelum VM pertama kali menyala).
         - RTR-01 (Alpine): disk kosong 4 GB + ISO Alpine, Secure Boot mati.
         - HV-NODE-01/02, HV-DRC-01: RAM static, nested virtualization, MAC spoofing,
           2 NIC bernama Uplink-1 dan Uplink-2 (device naming aktif).
         - VM-APP-01 TIDAK dibuat di sini: ia VM nested di dalam cluster (old-scripts/05-cluster).

    Sudah ada dan sesuai = dilewati, jadi skrip aman dijalankan ulang.

    Kenapa pengaturan host Hyper-V seperti itu:
      - Nested virtualization: agar VM ini bisa menjalankan VM lagi. Hanya bisa lewat PowerShell
        (Set-VMProcessor -ExposeVirtualizationExtensions), dan VM harus mati.
      - MAC spoofing: VM di dalam host punya MAC sendiri; tanpa ini paketnya dibuang switch laptop.
      - RAM static: Hyper-V tidak bisa mengubah ukuran RAM VM yang menjalankan nested virtualization.
      - Device naming: nama Uplink-1/Uplink-2 terbaca dari dalam VM (dipakai skrip SET).

    VM contoh di video (Demo-Windows, Demo-Alpine, vSW-Demo) tidak pernah disentuh skrip ini.
    Hapus sendiri di Hyper-V Manager, termasuk file .vhdx-nya (Delete di Hyper-V Manager tidak
    menghapus disk).

.EXAMPLE
    # PowerShell sebagai Administrator
    cd C:\ISO                                       # folder media
    & 'C:\hands-on-hyper-v\old\old-scripts\00-laptop\00-Setup-Lab.ps1'

.EXAMPLE
    # Laptop 64 GB: SCVMM-01 boleh memakai hingga 16 GB; VM disimpan di drive lain
    & '...\00-Setup-Lab.ps1' -SCVMMMaxRam 16GB -LabPath D:\HyperV-Lab

.EXAMPLE
    # Memakai Golden Image buatan sendiri (VM referensi 40 GB + sysprep /generalize /oobe /shutdown)
    & '...\00-Setup-Lab.ps1' -GoldenVhdPath D:\Golden\WS2025-sysprep.vhdx

.NOTES
    Video       : Scene 2.1 (Laptop & VM)
    Jalankan di : laptop (L0), PowerShell sebagai Administrator, dari folder media
    Sebelumnya  : unduh ISO Windows Server 2025 + Alpine virt ke satu folder (docs/membangun-lab.md bagian Kebutuhan)
    Sesudahnya  : nyalakan RTR-01, instal Alpine (setup-alpine), lalu old-scripts/01-router/rtr-01-setup.sh.
                  VM Windows: saat pertama kali menyala, OOBE meminta password Administrator.
    Pemulihan   : skrip berhenti di tengah? Jalankan lagi; yang sudah ada dan sesuai dilewati.
                  VM yang baru dibuat sebagian: hapus VM itu di Hyper-V Manager, lalu jalankan lagi.
    Jangan pindahkan ISO Alpine selama lab dipakai: RTR-01 memakainya dari lokasi aslinya.
    SALINAN dari old-scripts/00-laptop/00-Setup-Lab.ps1, dipanggil oleh Build-Lab.ps1 fase 1. Samakan jika salah satu berubah.
#>
param(
    [string]$MediaPath = (Get-Location).Path,   # folder media; default: folder saat ini (cd)
    [string]$WindowsIsoPath,                    # kosong = dicari di $MediaPath
    [string]$AlpineIsoPath,                     # kosong = dicari di $MediaPath
    [string]$LabPath = 'C:\HyperV-Lab',         # tempat VM & disk (sama dengan Build-Lab/Remove-Lab)
    [string]$GoldenVhdPath,                     # kosong = <LabPath>\Golden\WS2025-Golden.vhdx (dibuat jika belum ada)
    # RAM maksimum SCVMM-01 (dynamic, mulai 4 GB). 8 GB untuk laptop 32 GB; 12-16 GB untuk laptop 64 GB.
    [ValidateRange(8589934592, 17179869184)] [long]$SCVMMMaxRam = 8GB
)

$ErrorActionPreference = 'Stop'
if (-not $GoldenVhdPath) { $GoldenVhdPath = Join-Path $LabPath 'Golden\WS2025-Golden.vhdx' }
$script:Step = 'pemeriksaan'
$script:CurrentVM = $null

# Kesalahan tak terduga (mis. disk penuh, Windows menolak perintah): tampilkan pesan aslinya, lalu berhenti.
trap {
    Write-Host "`n[ERROR] Langkah '$script:Step' gagal: $($_.Exception.Message)" -ForegroundColor Red
    if ($script:CurrentVM) {
        Write-Host "        VM $script:CurrentVM mungkin baru dibuat sebagian: hapus VM itu di Hyper-V Manager." -ForegroundColor Yellow
    }
    Write-Host '        Setelah penyebabnya diperbaiki, jalankan skrip ini lagi;' -ForegroundColor Yellow
    Write-Host '        yang sudah ada dan sesuai akan dilewati.' -ForegroundColor Yellow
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
    Write-Host "`nTidak ada yang diubah. Perbaiki $($script:Problems.Count) masalah di atas, lalu jalankan skrip ini lagi." -ForegroundColor Yellow
    exit 1
}

# ---------------------------------------------------------------- rencana VM (satu baris = satu VM)
# RamMode: Static | Dynamic. Data disk & OsDiskSize dalam byte.
$vms = @(
    @{ Name='RTR-01';     Os='Alpine';  Cpu=1; Ram=256MB; RamMode='Static';  Nics=@(@{Name='SiteA';    Switch='vSW-SiteA'}, @{Name='SiteB';    Switch='vSW-SiteB'}) }
    @{ Name='DC-01';      Os='Windows'; Cpu=2; Ram=2GB;   RamMode='Dynamic'; Nics=@(@{Name='SiteA';    Switch='vSW-SiteA'}); DataDisks=@(@{Name='iSCSI'; Size=60GB}) }
    @{ Name='HV-NODE-01'; Os='Windows'; Cpu=4; Ram=3GB;   RamMode='Static';  Nics=@(@{Name='Uplink-1'; Switch='vSW-SiteA'}, @{Name='Uplink-2'; Switch='vSW-SiteA'}); Nested=$true }
    @{ Name='HV-NODE-02'; Os='Windows'; Cpu=4; Ram=3GB;   RamMode='Static';  Nics=@(@{Name='Uplink-1'; Switch='vSW-SiteA'}, @{Name='Uplink-2'; Switch='vSW-SiteA'}); Nested=$true }
    @{ Name='DC-02';      Os='Windows'; Cpu=1; Ram=2GB;   RamMode='Dynamic'; Nics=@(@{Name='SiteB';    Switch='vSW-SiteB'}) }
    @{ Name='HV-DRC-01';  Os='Windows'; Cpu=4; Ram=3GB;   RamMode='Static';  Nics=@(@{Name='Uplink-1'; Switch='vSW-SiteB'}, @{Name='Uplink-2'; Switch='vSW-SiteB'}); Nested=$true; DataDisks=@(@{Name='Replica'; Size=40GB}) }
    # SCVMM: dynamic, mulai 4 GB, maks $SCVMMMaxRam (default 8 GB; laptop 64 GB: -SCVMMMaxRam 12GB s.d. 16GB).
    @{ Name='SCVMM-01';   Os='Windows'; Cpu=4; Ram=4GB;   RamMode='Dynamic'; MaxRam=$SCVMMMaxRam; Nics=@(@{Name='SiteB'; Switch='vSW-SiteB'}); OsDiskSize=60GB }
)
$switches = 'vSW-SiteA', 'vSW-SiteB'

# ---------------------------------------------------------------- media
function Find-AlpineIso([string]$dir) {
    $isos = @(Get-ChildItem -Path $dir -Filter 'alpine-virt-*-x86_64.iso' -File -ErrorAction SilentlyContinue)
    if (-not $isos) { return $null }
    # Urutkan berdasarkan versi (3.23.10 > 3.23.4); nama yang tidak bisa dibaca versinya ditaruh terakhir.
    $isos | Sort-Object -Descending -Property {
        $v = $_.Name -replace '^alpine-virt-([0-9.]+)-x86_64\.iso$', '$1'
        try { [version]$v } catch { [version]'0.0' }
    } | Select-Object -First 1 -ExpandProperty FullName
}

function Mount-Iso([string]$iso) {
    # Pakai drive yang sudah ada jika ISO sedang di-mount; jika tidak, mount sekarang.
    $img = Get-DiskImage -ImagePath $iso
    $mountedHere = -not $img.Attached
    if ($mountedHere) { $img = Mount-DiskImage -ImagePath $iso -PassThru }
    [pscustomobject]@{ Letter = ($img | Get-Volume).DriveLetter; MountedHere = $mountedHere }
}

function Test-WindowsIso([string]$iso) {
    # $null = cocok; selain itu alasan penolakan.
    $m = Mount-Iso $iso
    try {
        $wim = Get-ChildItem "$($m.Letter):\sources\install.*" -ErrorAction SilentlyContinue |
            Where-Object Extension -in '.wim', '.esd' | Select-Object -First 1
        if (-not $wim) { return 'bukan ISO instalasi Windows (tidak ada sources\install.wim/.esd)' }
        $img = Get-WindowsImage -ImagePath $wim.FullName | Where-Object ImageName -like '*Standard*Desktop*' | Select-Object -First 1
        if (-not $img) { return 'tidak berisi edisi Standard (Desktop Experience)' }
        $null
    } finally { if ($m.MountedHere) { Dismount-DiskImage -ImagePath $iso | Out-Null } }
}

# ================================================================= 0. PEMERIKSAAN
Write-Host 'Pemeriksaan awal...' -ForegroundColor Cyan

# Hyper-V harus aktif sebelum pemeriksaan lain bisa berjalan.
$vmms = Get-Service -Name vmms -ErrorAction SilentlyContinue
if (-not (Get-Module -ListAvailable -Name Hyper-V) -or -not $vmms -or $vmms.Status -ne 'Running') {
    Add-Problem 'Hyper-V di laptop' 'tidak aktif' 'aktif (layanan vmms berjalan)' `
        ("Turn Windows features on or off > centang Hyper-V > restart, atau (PowerShell Admin): " +
         "Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All")
    Stop-IfProblems
}

# --- media
if (-not (Test-Path $MediaPath -PathType Container)) {
    Add-Problem 'Folder media' $MediaPath 'folder yang berisi ISO' 'cd ke folder tempat ISO diunduh, atau beri -MediaPath <folder>'
} else {
    Write-Step "folder media: $MediaPath"
}

if ($AlpineIsoPath) {
    if (-not (Test-Path $AlpineIsoPath -PathType Leaf)) {
        Add-Problem 'ISO Alpine (-AlpineIsoPath)' $AlpineIsoPath 'file ISO yang ada' 'periksa path dan nama file'
    }
} elseif (Test-Path $MediaPath -PathType Container) {
    $AlpineIsoPath = Find-AlpineIso $MediaPath
    if (-not $AlpineIsoPath) {
        Add-Problem "ISO Alpine di $MediaPath" 'tidak ada' 'alpine-virt-<versi>-x86_64.iso' `
            'unduh Alpine "Virtual" x86_64 (lihat docs/membangun-lab.md) ke folder media, jangan ganti namanya'
    }
}
if ($AlpineIsoPath -and (Test-Path $AlpineIsoPath -PathType Leaf)) { Write-Step "Alpine : $AlpineIsoPath" }

$needGolden = -not (Test-Path $GoldenVhdPath -PathType Leaf)
if ($needGolden) {
    if ($WindowsIsoPath) {
        if (-not (Test-Path $WindowsIsoPath -PathType Leaf)) {
            Add-Problem 'ISO Windows (-WindowsIsoPath)' $WindowsIsoPath 'file ISO yang ada' 'periksa path dan nama file'
        } else {
            $why = Test-WindowsIso $WindowsIsoPath
            if ($why) { Add-Problem 'ISO Windows (-WindowsIsoPath)' (Split-Path $WindowsIsoPath -Leaf) 'ISO Windows Server 2025 Evaluation' "file ini $why; unduh ulang ISO dari Evaluation Center (lihat docs/membangun-lab.md)" }
        }
    } elseif (Test-Path $MediaPath -PathType Container) {
        # ISO lain di folder media (Alpine & SQL Server dilewati) diperiksa satu per satu.
        $rejected = @()
        $candidates = Get-ChildItem -Path $MediaPath -Filter '*.iso' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notlike 'alpine*' -and $_.Name -notlike 'SQLServer*' }
        foreach ($c in $candidates) {
            $why = Test-WindowsIso $c.FullName
            if (-not $why) { $WindowsIsoPath = $c.FullName; break }
            $rejected += "$($c.Name): $why"
        }
        if (-not $WindowsIsoPath) {
            $found = if ($rejected) { $rejected -join '; ' } else { 'tidak ada ISO Windows' }
            Add-Problem "ISO Windows Server 2025 di $MediaPath" $found 'ISO Windows Server 2025 Evaluation (berisi Standard Desktop Experience)' `
                'unduh ISO dari Evaluation Center (lihat docs/membangun-lab.md) ke folder media, atau beri -WindowsIsoPath <file>'
        }
    }
    if ($WindowsIsoPath -and -not ($Problems | Where-Object { $_ -like '*ISO Windows*' })) { Write-Step "Windows: $WindowsIsoPath" }
} else {
    Write-Step "Golden Image sudah ada: $GoldenVhdPath"
}

# --- ruang disk: build baru butuh ~45-65 GB; minta 80 GB kosong seperti di README.
$root = [System.IO.Path]::GetPathRoot($LabPath)
$psd  = if ($root) { Get-PSDrive -Name $root.TrimEnd(':\') -ErrorAction SilentlyContinue }
if (-not $psd) {
    Add-Problem 'Drive untuk -LabPath' $LabPath 'drive yang ada di laptop (mis. C:\HyperV-Lab)' 'beri -LabPath di drive yang ada'
} else {
    $freeGB = [math]::Round($psd.Free / 1GB)
    if ($needGolden -and $freeGB -lt 80) {
        Add-Problem "Ruang kosong di $root" "$freeGB GB" 'min. 80 GB' 'kosongkan drive ini, atau pakai drive lain dengan -LabPath D:\HyperV-Lab'
    } elseif ($freeGB -lt 20) {
        Write-Warning "Ruang kosong di ${root}: hanya $freeGB GB. Differencing disk akan membesar saat VM dipakai."
    }
}

# --- switch yang sudah ada harus Internal
foreach ($name in $switches) {
    $s = Get-VMSwitch -Name $name -ErrorAction SilentlyContinue
    if ($s -and "$($s.SwitchType)" -ne 'Internal') {
        Add-Problem "Switch $name" "$($s.SwitchType)" 'Internal' "Hyper-V Manager > Virtual Switch Manager > $name > Connection type = Internal network"
    }
}

# --- VM lab yang sudah ada harus sesuai rencana (dibuat manual atau dari percobaan sebelumnya)
foreach ($vm in $vms) {
    $n = $vm.Name
    $v = Get-VM -Name $n -ErrorAction SilentlyContinue
    if (-not $v) { continue }
    $set = "Hyper-V Manager > $n > Settings"

    if ($v.Generation -ne 2) {
        Add-Problem "$n generasi" "Generation $($v.Generation)" 'Generation 2' "generasi tidak bisa diubah: hapus VM $n (dan disknya) di Hyper-V Manager, lalu jalankan skrip ini lagi"
    }
    if ($v.ProcessorCount -ne $vm.Cpu) {
        Add-Problem "$n vCPU" $v.ProcessorCount $vm.Cpu "$set > Processor > Number of virtual processors = $($vm.Cpu) (VM harus mati)"
    }
    $static = $vm.RamMode -eq 'Static'
    $ramText = { param($b) if ($b -ge 1GB) { '{0} GB' -f ($b / 1GB) } else { '{0} MB' -f ($b / 1MB) } }
    if ($v.DynamicMemoryEnabled -eq $static) {
        $want = if ($static) { 'mati (RAM static)' } else { 'aktif' }
        Add-Problem "$n Dynamic Memory" $(if ($v.DynamicMemoryEnabled) { 'aktif' } else { 'mati' }) $want "$set > Memory > Enable Dynamic Memory (VM harus mati)"
    }
    if ($v.MemoryStartup -ne $vm.Ram) {
        Add-Problem "$n RAM" (& $ramText $v.MemoryStartup) (& $ramText $vm.Ram) "$set > Memory > Startup RAM = $(& $ramText $vm.Ram) (VM harus mati)"
    }
    if (-not $static -and $v.DynamicMemoryEnabled) {
        $max = if ($vm.MaxRam) { $vm.MaxRam } else { $vm.Ram }
        if ($v.MemoryMaximum -ne $max) {
            Add-Problem "$n RAM maksimum" (& $ramText $v.MemoryMaximum) (& $ramText $max) "$set > Memory > Maximum RAM = $(& $ramText $max)"
        }
    }

    # Adapter jaringan: nama hanya bisa diubah lewat PowerShell (tidak ada di GUI).
    $nics = @(Get-VMNetworkAdapter -VMName $n)
    $wantNames = @($vm.Nics | ForEach-Object { $_.Name })
    $haveNames = @($nics | ForEach-Object { $_.Name })
    $missing = @($wantNames | Where-Object { $_ -notin $haveNames })
    $extra   = @($haveNames | Where-Object { $_ -notin $wantNames })
    if ($missing -or $extra) {
        # Nama adapter hanya bisa diubah lewat PowerShell (tidak ada di GUI). Pasangkan yang salah nama dengan yang kurang.
        $fix = @()
        $pairs = [math]::Min($missing.Count, $extra.Count)
        for ($i = 0; $i -lt $pairs; $i++) {
            $fix += "Rename-VMNetworkAdapter -VMName $n -Name '$($extra[$i])' -NewName '$($missing[$i])'"
        }
        foreach ($m in ($missing | Select-Object -Skip $pairs)) {
            $sw = ($vm.Nics | Where-Object Name -eq $m).Switch
            $fix += "Add-VMNetworkAdapter -VMName $n -Name '$m' -SwitchName '$sw'"
        }
        foreach ($x in ($extra | Select-Object -Skip $pairs)) {
            $fix += "Remove-VMNetworkAdapter -VMName $n -Name '$x'"
        }
        Add-Problem "$n adapter jaringan" (($haveNames -join ', ') -replace '^$', '(tidak ada)') ($wantNames -join ', ') `
            ("(PowerShell di laptop) " + ($fix -join '; '))
    }
    foreach ($want in $vm.Nics) {
        $a = $nics | Where-Object Name -eq $want.Name | Select-Object -First 1
        if (-not $a) { continue }
        if ($a.SwitchName -ne $want.Switch) {
            Add-Problem "$n adapter $($want.Name) terhubung ke" $(if ($a.SwitchName) { $a.SwitchName } else { '(tidak terhubung)' }) $want.Switch "$set > $($want.Name) > Virtual switch = $($want.Switch)"
        }
        if ("$($a.DeviceNaming)" -ne 'On') {
            Add-Problem "$n adapter $($want.Name) device naming" "$($a.DeviceNaming)" 'On' "(PowerShell di laptop, VM mati) Set-VMNetworkAdapter -VMName $n -Name '$($want.Name)' -DeviceNaming On"
        }
        if ($vm.Nested -and "$($a.MacAddressSpoofing)" -ne 'On') {
            Add-Problem "$n adapter $($want.Name) MAC spoofing" "$($a.MacAddressSpoofing)" 'On' "$set > $($want.Name) > Advanced Features > centang Enable MAC address spoofing"
        }
    }

    if ($vm.Nested -and -not (Get-VMProcessor -VMName $n).ExposeVirtualizationExtensions) {
        Add-Problem "$n nested virtualization" 'mati' 'aktif' "(PowerShell di laptop, VM mati) Set-VMProcessor -VMName $n -ExposeVirtualizationExtensions `$true"
    }

    if ($vm.Os -eq 'Alpine') {
        if ("$((Get-VMFirmware -VMName $n).SecureBoot)" -ne 'Off') {
            Add-Problem "$n Secure Boot" 'aktif' 'mati (Alpine tidak bisa boot dengan Secure Boot)' "$set > Security > hapus centang Enable Secure Boot"
        }
        $dvd = Get-VMDvdDrive -VMName $n | Where-Object Path | Select-Object -First 1
        if (-not $dvd) {
            Add-Problem "$n DVD" 'tidak ada ISO' 'ISO Alpine terpasang' "$set > SCSI Controller > DVD Drive > Image file = ISO alpine-virt"
        }
    }

    foreach ($d in $vm.DataDisks) {
        $sizes = @(Get-VMHardDiskDrive -VMName $n | ForEach-Object { (Get-VHD -Path $_.Path -ErrorAction SilentlyContinue).Size })
        if ($sizes -notcontains $d.Size) {
            Add-Problem "$n disk data $($d.Name)" 'tidak ada' "disk $([int]($d.Size / 1GB)) GB" "$set > SCSI Controller > Hard Drive > Add > New > VHDX dynamic $([int]($d.Size / 1GB)) GB"
        }
    }

    Write-Step "$n sudah ada: diperiksa."
}

Stop-IfProblems
Write-Host '  Semua pemeriksaan lulus.' -ForegroundColor Green

# ================================================================= 1. GOLDEN IMAGE
$script:Step = 'Golden Image'
Write-Host "`n[1/3] Golden Image" -ForegroundColor Cyan
if ($needGolden) {
    Write-Step 'membuat Golden Image langsung dari ISO (Expand-WindowsImage)...'
    New-Item (Split-Path $GoldenVhdPath) -ItemType Directory -Force | Out-Null
    # Dibangun dengan nama sementara; baru diganti ke nama akhir jika semua langkah berhasil.
    # File .building.vhdx hanya pernah dibuat oleh skrip ini (sisa percobaan yang gagal).
    $buildVhd = "$GoldenVhdPath.building.vhdx"
    if (Test-Path $buildVhd) { Dismount-VHD -Path $buildVhd -ErrorAction SilentlyContinue; Remove-Item $buildVhd -Force }
    $iso = Mount-Iso $WindowsIsoPath
    try {
        $wim = Get-ChildItem "$($iso.Letter):\sources\install.*" | Where-Object Extension -in '.wim', '.esd' | Select-Object -First 1
        $img = Get-WindowsImage -ImagePath $wim.FullName | Where-Object ImageName -like '*Standard*Desktop*' | Select-Object -First 1
        Write-Step "edisi: $($img.ImageName)"
        New-VHD -Path $buildVhd -SizeBytes 40GB -Dynamic | Out-Null
        $disk = Mount-VHD -Path $buildVhd -Passthru | Get-Disk
        Initialize-Disk -Number $disk.Number -PartitionStyle GPT
        # Dibuat sebagai partisi data dulu agar bisa diberi huruf drive; diubah jadi EFI setelah bcdboot.
        $efi = New-Partition -DiskNumber $disk.Number -Size 260MB -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' -AssignDriveLetter
        $efi | Format-Volume -FileSystem FAT32 -NewFileSystemLabel 'System' -Confirm:$false | Out-Null
        # Initialize-Disk bisa sudah membuat partisi MSR; buat hanya jika belum ada.
        $msr = '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'
        if (-not (Get-Partition -DiskNumber $disk.Number | Where-Object GptType -eq $msr)) {
            New-Partition -DiskNumber $disk.Number -Size 16MB -GptType $msr | Out-Null
        }
        $os = New-Partition -DiskNumber $disk.Number -UseMaximumSize -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' -AssignDriveLetter
        $os | Format-Volume -FileSystem NTFS -NewFileSystemLabel 'Windows' -Confirm:$false | Out-Null
        $efiL = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $efi.PartitionNumber).DriveLetter
        $osL  = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $os.PartitionNumber).DriveLetter
        Write-Step 'menyalin image Windows (beberapa menit)...'
        Expand-WindowsImage -ImagePath $wim.FullName -Index $img.ImageIndex -ApplyPath "${osL}:\" | Out-Null
        # bcdboot milik laptop (bcdboot.exe dari dalam image tidak bisa berjalan dari disk yang di-mount).
        $bcdOut = & "$env:SystemRoot\System32\bcdboot.exe" "${osL}:\Windows" /s "${efiL}:" /f UEFI 2>&1
        if ($LASTEXITCODE -ne 0) { throw "bcdboot gagal (kode $LASTEXITCODE, Windows=${osL}:, System=${efiL}:): $($bcdOut -join ' ')" }
        Remove-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $efi.PartitionNumber -AccessPath "${efiL}:\"
        Set-Partition -DiskNumber $disk.Number -PartitionNumber $efi.PartitionNumber -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
    } finally {
        Dismount-VHD -Path $buildVhd -ErrorAction SilentlyContinue
        if ($iso.MountedHere) { Dismount-DiskImage -ImagePath $WindowsIsoPath | Out-Null }
    }
    Rename-Item -Path $buildVhd -NewName (Split-Path $GoldenVhdPath -Leaf)
    Write-Host '  Golden Image dibuat.' -ForegroundColor Green
} else {
    Write-Step 'sudah ada, dilewati.'
}
# Disk induk dikunci: VM hanya menulis ke differencing disk masing-masing.
# JANGAN pernah menyalakan VM langsung dari disk induk ini.
$golden = Get-Item $GoldenVhdPath
if (-not $golden.IsReadOnly) { $golden.IsReadOnly = $true; Write-Step 'ditandai read-only.' }

# ================================================================= 2. SWITCH
$script:Step = 'virtual switch'
Write-Host "`n[2/3] Virtual switch" -ForegroundColor Cyan
foreach ($name in $switches) {
    if (Get-VMSwitch -Name $name -ErrorAction SilentlyContinue) { Write-Step "$name sudah ada dan sesuai, dilewati."; continue }
    New-VMSwitch -Name $name -SwitchType Internal | Out-Null
    Write-Host "  $name dibuat (Internal)." -ForegroundColor Green
}

# ================================================================= 3. VM
$script:Step = 'membuat VM'
Write-Host "`n[3/3] VM lab" -ForegroundColor Cyan
foreach ($vm in $vms) {
    $name = $vm.Name
    if (Get-VM -Name $name -ErrorAction SilentlyContinue) { Write-Step "$name sudah ada dan sesuai, dilewati."; continue }
    $script:CurrentVM = $name

    $vmDir = Join-Path $LabPath $name
    New-Item -ItemType Directory -Path $vmDir -Force | Out-Null
    $osDisk = Join-Path $vmDir "$name-OS.vhdx"
    # Sisa percobaan yang gagal (disk ada, VM tidak): hanya file dengan nama buatan skrip ini yang dihapus.
    $ownFiles = @("$name-OS.vhdx") + @($vm.DataDisks | ForEach-Object { "$name-$($_.Name).vhdx" })
    foreach ($f in $ownFiles) { $p = Join-Path $vmDir $f; if (Test-Path $p) { Remove-Item $p -Force } }

    if ($vm.Os -eq 'Windows') {
        New-VHD -Path $osDisk -ParentPath $GoldenVhdPath -Differencing | Out-Null
        # Perbesar differencing disk (SCVMM-01: 60 GB) HANYA jika lebih besar dari Golden Image,
        # lalu perluas partisi Windows sebelum VM pertama kali menyala.
        if ($vm.OsDiskSize -and (Get-VHD -Path $osDisk).Size -lt $vm.OsDiskSize) {
            Resize-VHD -Path $osDisk -SizeBytes $vm.OsDiskSize
            $disk = Mount-VHD -Path $osDisk -Passthru | Get-Disk
            try {
                $part = Get-Partition -DiskNumber $disk.Number | Where-Object Type -eq 'Basic' |
                    Sort-Object Size -Descending | Select-Object -First 1
                $max = (Get-PartitionSupportedSize -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber).SizeMax
                if ($part.Size -lt $max - 1MB) { Resize-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber -Size $max }
            } catch {
                # Mis. Golden Image buatan sendiri dengan partisi Recovery di belakang C:.
                Write-Warning "${name}: partisi C: tidak bisa diperluas otomatis ($($_.Exception.Message)). Setelah VM menyala: Disk Management > C: > Extend Volume."
            } finally { Dismount-VHD -Path $osDisk }
        }
    } else {
        New-VHD -Path $osDisk -SizeBytes 4GB -Dynamic | Out-Null
    }

    New-VM -Name $name -Generation 2 -MemoryStartupBytes $vm.Ram -VHDPath $osDisk -Path $LabPath | Out-Null
    # New-VM selalu membuat satu adapter jaringan; dihapus karena adapter bernama ditambahkan di bawah.
    Get-VMNetworkAdapter -VMName $name | Remove-VMNetworkAdapter
    Set-VMProcessor -VMName $name -Count $vm.Cpu
    Set-VM -VMName $name -AutomaticCheckpointsEnabled $false

    if ($vm.RamMode -eq 'Static') {
        Set-VMMemory -VMName $name -DynamicMemoryEnabled $false
    } else {
        $max = if ($vm.MaxRam) { $vm.MaxRam } else { $vm.Ram }
        Set-VMMemory -VMName $name -DynamicMemoryEnabled $true -MinimumBytes 512MB -StartupBytes $vm.Ram -MaximumBytes $max
    }

    foreach ($nic in $vm.Nics) {
        Add-VMNetworkAdapter -VMName $name -Name $nic.Name -SwitchName $nic.Switch
        # Device naming: nama adapter (mis. Uplink-1) terlihat dari dalam guest.
        Set-VMNetworkAdapter -VMName $name -Name $nic.Name -DeviceNaming On
    }

    foreach ($d in $vm.DataDisks) {
        $dataPath = Join-Path $vmDir "$name-$($d.Name).vhdx"
        New-VHD -Path $dataPath -SizeBytes $d.Size -Dynamic | Out-Null
        Add-VMHardDiskDrive -VMName $name -Path $dataPath
    }

    if ($vm.Os -eq 'Alpine') {
        Set-VMFirmware -VMName $name -EnableSecureBoot Off
        Add-VMDvdDrive -VMName $name -Path $AlpineIsoPath
        Set-VMFirmware -VMName $name -FirstBootDevice (Get-VMDvdDrive -VMName $name)
    }

    if ($vm.Nested) {
        # Wajib saat VM mati: nested virtualization + MAC spoofing (untuk VM nested & SET).
        Set-VMProcessor -VMName $name -ExposeVirtualizationExtensions $true
        Get-VMNetworkAdapter -VMName $name | Set-VMNetworkAdapter -MacAddressSpoofing On
    }

    Write-Host "  $name dibuat." -ForegroundColor Green
    $script:CurrentVM = $null
}

# ---------------------------------------------------------------- ringkasan
Write-Host ''
Get-VM -Name $vms.Name | Format-Table Name, State, ProcessorCount,
    @{n='RAM (MB)'; e={ $_.MemoryStartup / 1MB }}, DynamicMemoryEnabled,
    @{n='Nested'; e={ (Get-VMProcessor -VMName $_.Name).ExposeVirtualizationExtensions }}
Write-Host 'Selesai. Selanjutnya: nyalakan RTR-01, instal Alpine (setup-alpine), lalu old-scripts/01-router/rtr-01-setup.sh.' -ForegroundColor Yellow
Write-Host 'VM Windows: saat pertama kali menyala, OOBE meminta password Administrator.' -ForegroundColor Yellow
if ($AlpineIsoPath) {
    Write-Host "Jangan pindahkan $(Split-Path $AlpineIsoPath -Leaf) selama lab dipakai (RTR-01 memakainya dari $(Split-Path $AlpineIsoPath))." -ForegroundColor Yellow
}
