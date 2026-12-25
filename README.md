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
Spesifikasi dan alamat IP setiap VM ada di [halaman lab](docs/membangun-lab.md#arsitektur).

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

Lab di video terdiri dari tujuh VM, Failover Cluster, SCVMM, dan Hyper-V Replica. Membangunnya butuh laptop dengan RAM
32 GB dan SSD kosong minimal 80 GB, dan sebagian besar waktunya adalah menunggu instalasi.

**[Mulai membangun lab](docs/membangun-lab.md)**: kebutuhan, unduhan, langkah 0–6, cara mematikan dan menyalakan lab, dan
cara menghapusnya.

| Langkah | Script |
|---|---|
| 0. Persiapan | `scripts/00-preparation/Prepare-Media.ps1` |
| 1. Infrastruktur dasar | `scripts/01-base-infrastructure/Build-BaseInfra.ps1` |
| 2. Active Directory | `scripts/02-active-directory/Join-Domain.ps1` |
| 3. Failover Cluster | `scripts/03-failover-cluster/Prepare-ClusterNodes.ps1` |
| 4. SCVMM 2025 | `scripts/04-scvmm/Prepare-SCVMM.ps1` |
| 5. VM-APP-01 dan Hyper-V Replica | `scripts/05-vm-app-replica/Prepare-VMApp.ps1`, `Test-Replica.ps1` |
| 6. Uji | `scripts/06-chaos-tests/Restore-AfterTests.ps1` untuk memulihkan lab |

## Empat uji

| Uji | Yang dirusak | Yang terjadi |
|---|---|---|
| 1. Kabel putus | Satu dari dua kartu jaringan | Koneksi tetap jalan lewat kartu yang lain |
| 2. Live Migration | Tidak ada: VM dipindah selagi menyala | Halaman web tetap terbuka |
| 3. Server mati | Server yang menjalankan VM-APP-01 | Cluster menunggu 240 detik, lalu menyalakan VM di server lain |
| 4. Site A padam | Seluruh Site A | Failover dijalankan manual; VM hidup di Site B. Perubahan sekitar 30 detik terakhir bisa hilang |

Uji 1 di video memakai VM demo. Di lab, uji yang sama bisa dilakukan di HV-NODE-01. Langkah semua uji di lab ada di
[halaman lab](docs/membangun-lab.md#6-uji-ekstrem).

## Sumber

- Microsoft. (2025, July 9). *Cluster Shared Volumes overview*. Microsoft Learn. <https://learn.microsoft.com/en-us/windows-server/failover-clustering/failover-cluster-csvs>
- Microsoft. (2025, November 17). *Hyper-V Replica overview*. Microsoft Learn. <https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/replication-overview>
- Microsoft. (2020, September 17). *Live Migration Overview*. Microsoft Learn. <https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/manage/live-migration-overview>
- Microsoft. (2025, July 25). *Run Hyper-V in a Virtual Machine with Nested Virtualization*. Microsoft Learn. <https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/enable-nested-virtualization>
- Microsoft. (2022, February 22). *Software only (SO) features and technologies*. Microsoft Learn. <https://learn.microsoft.com/en-us/windows-server/networking/technologies/hpn/hpn-software-only-features>
- Microsoft. (2025, March 28). *What is a failover cluster quorum witness in Windows Server?* Microsoft Learn. <https://learn.microsoft.com/en-us/windows-server/failover-clustering/what-is-quorum-witness>

## Isi repo

| Folder | Isi |
|---|---|
| `docs` | Langkah lengkap membangun lab |
| `scripts/00-preparation` sampai `06-chaos-tests` | Script untuk langkah 0–6 |
| `scripts/99-aux` | Alat bantu: membangun lab otomatis (`Build-Lab.ps1`), menjalankan semua uji otomatis (`Run-ChaosTests.ps1`), dan menghapus lab (`Remove-Lab.ps1`) |
| `old` | Arsip versi lama, tidak dipakai di video |
