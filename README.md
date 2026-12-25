# Hands-on Hyper-V: Bisakah Satu Laptop Jadi Data Center?

Bisa, versi kecilnya, untuk belajar. Repo ini adalah pendamping videonya: langkah demo, isi keempat uji, dan script untuk
membangun lab yang sama di laptop Anda.

> **Hanya untuk belajar.** Microsoft menyatakan nested virtualization tidak cocok untuk Failover Cluster. Jangan pakai
> konfigurasi ini di produksi, dan pakai password khusus lab.

**Daftar isi:**
[Topologi](#topologi) ·
[Fitur di video](#fitur-di-video) ·
[Demo: Hyper-V dengan satu VM](#demo-hyper-v-dengan-satu-vm) ·
[Lab data center](#lab-data-center) ·
[Empat uji](#empat-uji) ·
[Mematikan dan menyalakan lab](#mematikan-dan-menyalakan-lab) ·
[Menghapus lab](#menghapus-lab) ·
[Jika ada masalah](#jika-ada-masalah) ·
[Sumber](#sumber) ·
[Isi repo](#isi-repo)

## Topologi

```mermaid
flowchart LR
  subgraph A["Site A: data center utama"]
    DC1["DC-01<br>domain, DNS, disk bersama"]
    subgraph C["Failover Cluster"]
      N1["HV-NODE-01"]
      N2["HV-NODE-02"]
      APP["VM-APP-01<br>aplikasi web"]
    end
  end
  R["RTR-01<br>router"]
  subgraph B["Site B: situs cadangan"]
    DC2["DC-02<br>domain, DNS"]
    VMM["SCVMM-01<br>konsol pengelola"]
    DRC["HV-DRC-01<br>salinan VM-APP-01"]
  end
  A --- R --- B
  DC1 -- "iSCSI" --> C
  APP -. "Hyper-V Replica, 30 detik" .-> DRC
```

Tujuh server virtual berjalan di satu laptop. VM-APP-01 berjalan di dalam cluster, jadi ia adalah VM di dalam VM.
Alamat IP setiap VM ada di [Lab data center](#lab-data-center).

## Fitur di video

| Fitur | Gunanya | Bagian dari |
|---|---|---|
| Virtual switch | Menghubungkan VM ke VM lain dan ke laptop | Hyper-V |
| Nested virtualization | VM bisa menjalankan VM lagi di dalamnya | Hyper-V |
| MAC spoofing | VM di lapisan dalam bisa memakai jaringan | Hyper-V |
| SET Teaming | Dua kartu jaringan jadi satu; satu putus, yang lain jalan | Hyper-V |
| Live Migration | VM pindah server tanpa dimatikan | Hyper-V |
| Hyper-V Replica | Salinan VM di situs lain | Hyper-V |
| Failover Cluster | VM dinyalakan lagi di server lain saat satu server mati | Windows Server |
| Cluster Shared Volume | Satu disk dibaca dan ditulis kedua server | Windows Server |
| Disk witness | Suara penentu supaya cluster tetap jalan | Windows Server |
| SCVMM | Satu konsol untuk semua host | System Center, produk terpisah |

## Demo: Hyper-V dengan satu VM

Bagian ini bisa langsung dicoba tanpa membangun lab.

**Yang dibutuhkan:** minimal Windows 11 Pro dengan Hyper-V aktif (*Turn Windows features on or off* > centang
**Hyper-V** > restart), RAM kosong 4 GB atau lebih, dan
[ISO Windows Server 2025 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-windows-server-2025).

**1. Virtual switch dan VM** (Hyper-V Manager)

1. *Virtual Switch Manager* > *Internal* > *Create Virtual Switch*, nama `vSW-Demo`.
2. *New > Virtual Machine*: `Demo-Windows`, Generation 2, RAM 3072 MB tanpa Dynamic Memory, switch `vSW-Demo`, disk
   40 GB, lalu pilih ISO Windows Server 2025. Jangan dinyalakan dulu.

**2. Nested virtualization dan dua kartu jaringan** (PowerShell laptop, *Run as administrator*, VM masih mati)

```powershell
Set-VMProcessor -VMName Demo-Windows -Count 4 -ExposeVirtualizationExtensions $true
Rename-VMNetworkAdapter -VMName Demo-Windows -NewName Uplink-1
Add-VMNetworkAdapter -VMName Demo-Windows -Name Uplink-2 -SwitchName vSW-Demo
Set-VMNetworkAdapter -VMName Demo-Windows -MacAddressSpoofing On -DeviceNaming On

# IP laptop di vSW-Demo, untuk uji di langkah 5
New-NetIPAddress -InterfaceAlias "vEthernet (vSW-Demo)" -IPAddress 192.168.50.1 -PrefixLength 24
```

**3. Windows dan Hyper-V di dalam VM**

1. *Start*, *Connect*, lalu instal Windows Server 2025 Standard (Desktop Experience).
2. Di dalam VM, PowerShell sebagai Administrator. Kolom *DisplayValue* menunjukkan adapter mana yang Uplink-1. Sesuaikan
   nama `Ethernet` di bawah dengan hasilnya:

   ```powershell
   Get-NetAdapterAdvancedProperty -DisplayName "Hyper-V Network Adapter Name"
   Rename-NetAdapter "Ethernet" "Uplink-1"
   Rename-NetAdapter "Ethernet 2" "Uplink-2"
   Install-WindowsFeature Hyper-V -IncludeManagementTools -Restart
   ```

**4. SET Teaming** (di dalam VM, setelah restart)

```powershell
New-VMSwitch -Name SET-vSwitch -NetAdapterName Uplink-1, Uplink-2 -EnableEmbeddedTeaming $true
New-NetIPAddress -InterfaceAlias "vEthernet (SET-vSwitch)" -IPAddress 192.168.50.10 -PrefixLength 24
New-NetFirewallRule -DisplayName "Demo ping" -Protocol ICMPv4 -IcmpType 8 -Action Allow
```

**5. Putus satu kabel**

1. Di laptop: `ping -t 192.168.50.10`.
2. Hyper-V Manager > Demo-Windows > *Settings* > Uplink-1 > *Not connected* > *Apply*. Ping tetap jalan; satu atau dua
   yang hilang itu wajar.
3. Kembalikan ke `vSW-Demo`.

**Selesai?** Hapus Demo-Windows dan `vSW-Demo` di Hyper-V Manager, lalu hapus file `.vhdx`-nya. *Delete* di Hyper-V Manager
tidak menghapus disk.

## Lab data center

Satu script, `Build-Lab.ps1`, membangun seluruh lab di video: tujuh VM, Active Directory, SET, Failover Cluster, SCVMM,
VM-APP-01, dan Hyper-V Replica. Yang diketik manual hanya tiga baris di RTR-01 dan tiga baris di VM-APP-01. Sebagian besar
waktunya adalah menunggu.

| VM | Situs | Peran | vCPU | RAM | IP |
|---|---|---|---|---|---|
| RTR-01 | keduanya | Router Alpine Linux | 1 | 256 MB | 10.10.10.1, 10.20.20.1 |
| DC-01 | A | AD, DNS, iSCSI Target | 2 | 2 GB | 10.10.10.10 |
| HV-NODE-01 | A | Host Hyper-V, node cluster | 4 | 3 GB | 10.10.10.21 |
| HV-NODE-02 | A | Host Hyper-V, node cluster | 4 | 3 GB | 10.10.10.22 |
| DC-02 | B | AD, DNS | 1 | 2 GB | 10.20.20.10 |
| HV-DRC-01 | B | Host Hyper-V penerima replika | 4 | 3 GB | 10.20.20.21 |
| SCVMM-01 | B | SCVMM 2025, SQL Server 2022 | 4 | 4–8 GB | 10.20.20.40 |
| VM-APP-01 | A | Web server uji, berjalan di dalam cluster | 1 | 256 MB | 10.10.10.100 (di Site B: 10.20.20.100) |

Nama lain yang dipakai: domain `vdc.lab` (NetBIOS `VDC`), cluster `CLU-SITEA` (10.10.10.30), Replica Broker
`CLU-SITEA-RB` (10.10.10.31).

**Laptop yang dibutuhkan**

- RAM 32 GB, CPU minimal 8 thread, dan SSD kosong minimal 80 GB di luar folder unduhan.
- Minimal Windows 11 Pro dengan Hyper-V aktif.
- Internet selama script berjalan.
- Belum ada NAT lain di Windows (misalnya dari Docker atau lab lain). Jika ada, script berhenti dan memberi tahu.

**1. Unduh** enam file ini ke satu folder, misalnya `C:\ISO`, dan jangan dipindah sampai lab selesai dibangun.

| Unduhan | Keterangan |
|---|---|
| [Windows Server 2025 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-windows-server-2025) | ISO |
| [SQL Server 2022 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-sql-server-2022) | Jalankan installernya, pilih *Download Media* > ISO |
| [System Center 2025 Virtual Machine Manager](https://www.microsoft.com/en-us/evalcenter/download-system-center-2025) | `.zip` |
| [Windows ADK 10.1.26100.x](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install) | `adksetup.exe`, bukan versi 10.1.28000 |
| [WinPE add-on 10.1.26100.x](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install) | `adkwinpesetup.exe`, dari halaman yang sama |
| [Alpine Linux Virtual x86_64 3.23.4](https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-virt-3.23.4-x86_64.iso) | ISO, jangan ganti namanya |

**2. Unduh repo ini** (*Code > Download ZIP*) dan ekstrak, misalnya ke `C:\hands-on-hyper-v`.

**3. Jalankan** di PowerShell yang dibuka dengan *Run as administrator*. Sesuaikan nama file dengan hasil unduhan Anda.

```powershell
Set-ExecutionPolicy -Scope Process Bypass -Force
cd C:\hands-on-hyper-v\scripts

.\Build-Lab.ps1 `
  -WindowsIsoPath    C:\ISO\WindowsServer2025.iso `
  -SqlIsoPath        C:\ISO\SQLServer2022.iso `
  -VmmMediaPath      C:\ISO\SCVMM2025.zip `
  -AdkSetupPath      C:\ISO\adksetup.exe `
  -AdkWinPESetupPath C:\ISO\adkwinpesetup.exe `
  -AlpineIsoPath     C:\ISO\alpine-virt-3.23.4-x86_64.iso
```

- Script meminta satu password untuk seluruh lab: minimal 8 karakter, berisi 3 dari huruf besar, huruf kecil, angka, dan
  simbol, tanpa tanda kutip ganda (`"`). **Password ini tersimpan sebagai teks biasa di dalam VM Windows**, jadi jangan
  pakai password asli.
- Saat script berhenti dan menampilkan tiga baris, buka konsol VM yang disebut, login `root` tanpa password, lalu ketik
  ketiganya.
- Lab disimpan di `C:\HyperV-Lab`. Drive lain: tambahkan `-LabPath D:\HyperV-Lab`.
- Tanpa SCVMM: tambahkan `-SkipSCVMM`; unduhan SQL Server, SCVMM, ADK, dan WinPE tidak diperlukan.
- Berhenti di tengah? Perbaiki penyebabnya, lalu jalankan perintah yang sama dengan `-StartPhase` dan nomor fase yang gagal.
- Selama lab berjalan, colokkan laptop ke listrik dan matikan *Sleep*. Login di VM Windows memakai `VDC\Administrator`.

**4. Periksa** hasilnya. Semua baris harus LULUS sebelum Uji 4.

```powershell
.\Test-Replica.ps1
```

## Empat uji

| Uji | Yang dirusak | Yang terjadi |
|---|---|---|
| 1. Kabel putus | Satu dari dua kartu jaringan | Koneksi tetap jalan lewat kartu yang lain |
| 2. Live Migration | Tidak ada: VM dipindah selagi menyala | Halaman web tetap terbuka |
| 3. Server mati | Server yang menjalankan VM-APP-01 | Cluster menunggu 240 detik, lalu menyalakan VM di server lain |
| 4. Site A padam | Seluruh Site A | Failover dijalankan manual; VM hidup di Site B. Perubahan sekitar 30 detik terakhir bisa hilang |

Uji 1 di video memakai VM demo; di lab, uji yang sama memakai HV-NODE-01.

**Langkah di lab.** Kerjakan berurutan: Uji 2 memindahkan VM-APP-01 ke node yang dimatikan di Uji 3.

| Uji | Yang dilakukan | Yang diharapkan |
|---|---|---|
| 1. SET Teaming | DC-01: `ping -t 10.10.10.21`. Laptop: HV-NODE-01 > *Settings* > Uplink-1 > *Not connected*, 20 detik, lalu kembalikan ke `vSW-SiteA`. | Ping tetap jalan; 0–2 bisa hilang |
| 2. Live Migration | DC-01: `ping -t 10.10.10.100`. Failover Cluster Manager: VM-APP-01 > *Move > Live Migration* > HV-NODE-02. | VM pindah tanpa mati; 0–1 ping bisa hilang |
| 3. Hard Crash | Laptop: HV-NODE-02 > *Turn Off*. | Cluster menunggu 240 detik, lalu menyalakan VM lagi di HV-NODE-01 |
| 4. Site A padam | Laptop: RTR-01 > *Settings* > SiteA > *Not connected*, lalu *Turn Off* DC-01, HV-NODE-01, dan HV-NODE-02. HV-DRC-01: VM-APP-01 > *Replication > Failover*, lalu *Start* jika VM masih mati. | Dari SCVMM-01, <http://10.20.20.100> terbuka; perubahan sekitar 30 detik terakhir bisa hilang |

**Antara Uji 3 dan Uji 4**, pulihkan lab dulu. Tanpa ini, Uji 4 bisa gagal atau memakai data lama.

```powershell
.\Restore-AfterTests.ps1
```

**Setelah Uji 4**, jalankan `Restore-AfterTests.ps1` lagi untuk membatalkan failover dan kembali ke Site A. Perubahan yang
terjadi di Site B ikut hilang.

Keempat uji juga bisa dijalankan otomatis dengan `.\Run-ChaosTests.ps1`. Uji 4 dibatalkan dan Site A dipulihkan di akhir.

## Mematikan dan menyalakan lab

Untuk jeda antar hari. Urutannya penting: disk cluster ada di DC-01, jadi DC-01 mati paling akhir dan menyala lebih dulu.

**Mematikan**

1. HV-NODE-01, *Failover Cluster Manager*: klik kanan `CLU-SITEA` > *More Actions > Shut Down Cluster*.
2. Hyper-V Manager laptop, *Shut Down* (bukan *Save* atau *Turn Off*): HV-NODE-01, HV-NODE-02, HV-DRC-01, SCVMM-01.
3. Setelah semuanya mati: DC-01 dan DC-02, lalu RTR-01. Baru matikan laptop.

**Menyalakan**

1. RTR-01, lalu DC-01 dan DC-02. Tunggu sampai keduanya bisa login.
2. HV-NODE-01, HV-NODE-02, HV-DRC-01, lalu SCVMM-01.
3. HV-NODE-01, *Failover Cluster Manager*: kedua node *Up*, kedua disk *Online*, dan VM-APP-01 *Running*. Belum? Pilih
   *More Actions > Start Cluster*, atau klik kanan VM-APP-01 > *Start*.

## Menghapus lab

```powershell
.\Remove-Lab.ps1
```

Menghapus semua VM lab, kedua virtual switch, dan folder lab. **Tidak bisa dibatalkan.** Memakai folder lab lain?
Tambahkan `-LabPath`. Folder media dan repo tidak disentuh.

## Jika ada masalah

| Gejala | Yang dicek |
|---|---|
| *running scripts is disabled on this system* | Jalankan `Set-ExecutionPolicy -Scope Process Bypass -Force` di jendela itu. |
| Script seperti macet | Judul jendela diawali *Select*? Jendelanya terklik dan script terjeda. Tekan Enter. |
| Disk cluster *Online (No Access)*, atau tidak bisa ditulis | Restart HV-NODE-02, tunggu *Up*, lalu HV-NODE-01. DC-01 tetap menyala. |

Penjelasan lengkap setiap script: `Get-Help .\Build-Lab.ps1 -Full`.

## Sumber

- Microsoft. (2025, July 9). *Cluster Shared Volumes overview*. Microsoft Learn. <https://learn.microsoft.com/en-us/windows-server/failover-clustering/failover-cluster-csvs>
- Microsoft. (2025, November 17). *Hyper-V Replica overview*. Microsoft Learn. <https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/replication-overview>
- Microsoft. (2020, September 17). *Live Migration Overview*. Microsoft Learn. <https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/manage/live-migration-overview>
- Microsoft. (2025, July 25). *Run Hyper-V in a Virtual Machine with Nested Virtualization*. Microsoft Learn. <https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/enable-nested-virtualization>
- Microsoft. (2022, February 22). *Software only (SO) features and technologies*. Microsoft Learn. <https://learn.microsoft.com/en-us/windows-server/networking/technologies/hpn/hpn-software-only-features>
- Microsoft. (2025, March 28). *What is a failover cluster quorum witness in Windows Server?* Microsoft Learn. <https://learn.microsoft.com/en-us/windows-server/failover-clustering/what-is-quorum-witness>

## Isi repo

| File di `scripts` | Gunanya |
|---|---|
| `Build-Lab.ps1` | Membangun seluruh lab |
| `Test-Replica.ps1` | Memeriksa Hyper-V Replica dan IP failover |
| `Restore-AfterTests.ps1` | Memulihkan lab setelah Uji 3 dan Uji 4 |
| `Run-ChaosTests.ps1` | Menjalankan keempat uji otomatis |
| `Remove-Lab.ps1` | Menghapus lab |
| File lainnya | Dipakai oleh `Build-Lab.ps1`; jangan dipisah |

Folder `old` berisi arsip versi lama dan tidak dipakai di video.
