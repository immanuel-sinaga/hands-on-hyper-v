# Hands-on Hyper-V: Bangun Virtual Data Center di Laptop!

Lab dua situs di satu laptop dengan nested virtualization: Site A sebagai data center utama, Site B sebagai
disaster recovery center. Isinya Active Directory, SET Teaming, shared storage (iSCSI + CSV), Failover Cluster,
SCVMM 2025, dan Hyper-V Replica, lalu diuji dengan empat skenario gangguan.

Repo ini berisi script dan urutan langkah untuk videonya. Setiap konsep dikerjakan manual satu kali; langkah yang
berulang atau mudah salah dikerjakan script.

> **Hanya untuk belajar.** Jangan pakai konfigurasi ini di produksi, dan pakai password khusus lab.

**Daftar isi:**
[Arsitektur](#arsitektur) ·
[Kebutuhan](#kebutuhan) ·
[Aturan umum](#aturan-umum) ·
[0. Persiapan](#0-persiapan) ·
[1. Infrastruktur dasar](#1-infrastruktur-dasar) ·
[2. Active Directory](#2-active-directory) ·
[3. Failover Cluster](#3-failover-cluster) ·
[4. SCVMM 2025](#4-scvmm-2025) ·
[5. VM-APP-01 & Hyper-V Replica](#5-vm-app-01--hyper-v-replica) ·
[6. Uji ekstrem](#6-uji-ekstrem) ·
[Mematikan dan menyalakan lab](#mematikan-dan-menyalakan-lab) ·
[Menghapus lab](#menghapus-lab) ·
[Jika ada masalah](#jika-ada-masalah) ·
[Isi repo](#isi-repo)

## Arsitektur

```mermaid
flowchart LR
  subgraph A["Site A: 10.10.10.0/24"]
    DC1["DC-01<br>AD, DNS, iSCSI Target"]
    subgraph C["Cluster CLU-SITEA"]
      N1["HV-NODE-01"]
      N2["HV-NODE-02"]
      APP["VM-APP-01"]
    end
  end
  R["RTR-01<br>router"]
  subgraph B["Site B: 10.20.20.0/24"]
    DC2["DC-02<br>AD, DNS"]
    DRC["HV-DRC-01<br>replika VM-APP-01"]
    VMM["SCVMM-01"]
  end
  A --- R --- B
  DC1 -- "iSCSI" --> C
  APP -. "Hyper-V Replica, 30 detik" .-> DRC
```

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

## Kebutuhan

**Laptop**

- RAM 32 GB. Di laptop 64 GB, SCVMM-01 boleh memakai lebih banyak RAM (lihat langkah 1).
- NVMe SSD dengan minimal 80 GB kosong, di luar folder media.
- CPU minimal 8 thread, dengan virtualisasi (VT-x atau AMD-V) aktif di BIOS.
- Minimal Windows 11 Pro dengan Hyper-V aktif: *Turn Windows features on or off* > centang **Hyper-V** > restart.
- Internet untuk langkah 0, 1, dan 5.

**Unduhan**: simpan keenamnya di satu folder media

| Unduhan | Keterangan |
|---|---|
| [Windows Server 2025 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-windows-server-2025) | ISO |
| [SQL Server 2022 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-sql-server-2022) | Jalankan installernya, pilih *Download Media* > ISO |
| [System Center 2025 Virtual Machine Manager](https://www.microsoft.com/en-us/evalcenter/download-system-center-2025) | `.zip` |
| [Windows ADK 10.1.26100.x](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install) | `adksetup.exe`, bukan versi 10.1.28000 |
| [WinPE add-on 10.1.26100.x](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install) | `adkwinpesetup.exe`, dari halaman yang sama |
| [Alpine Linux Virtual x86_64 3.23.4](https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-virt-3.23.4-x86_64.iso) | ISO, jangan ganti namanya |

**Tiga folder**

| Folder | Isi | Contoh |
|---|---|---|
| Media | Keenam unduhan. Jangan dipindah sampai lab selesai dibangun. | `C:\ISO` |
| Repo | Isi repo ini, lewat `git clone` atau *Code > Download ZIP*. | `C:\hands-on-hyper-v` |
| Lab | VM dan disknya, dibuat script. | `C:\HyperV-Lab` |

## Aturan umum

- Semua script dijalankan **di laptop**, di PowerShell yang dibuka dengan *Run as administrator*. Tidak ada script
  yang perlu disalin ke dalam VM Windows.
- Jalankan ini sekali di setiap jendela PowerShell baru, karena bawaan Windows menolak script:

  ```powershell
  Set-ExecutionPolicy -Scope Process Bypass -Force
  ```

- Contoh perintah di bawah memakai `C:\ISO` dan `C:\hands-on-hyper-v`. Sesuaikan dengan folder Anda.
  Ada spasi di path-nya? Tulis `& 'C:\folder saya\...\nama-script.ps1'`.
- Satu password dipakai untuk seluruh lab. Script memintanya di awal: minimal 8 karakter, berisi 3 dari huruf besar,
  huruf kecil, angka, dan simbol. Jangan pakai tanda kutip ganda (`"`).
- Setiap script memeriksa kondisi lab lebih dulu. Jika ada yang kurang, script berhenti dan menampilkan cara
  memperbaikinya. Setelah diperbaiki, jalankan script yang sama lagi; yang sudah selesai dilewati.
- Selama lab berjalan, colokkan laptop ke listrik dan matikan *Sleep*. Sleep menjeda semua VM, dan koneksi di
  antaranya, termasuk disk cluster, bisa terputus.
- Kerjakan langkah secara berurutan. Setelah domain dibuat, login di VM Windows memakai `VDC\Administrator`.

## 0. Persiapan

```powershell
cd C:\ISO
C:\hands-on-hyper-v\scripts\00-preparation\Prepare-Media.ps1
```

Script memeriksa keenam unduhan, mengekstrak SCVMM, dan mengunduh installer offline ADK dan WinPE. Lanjut jika muncul
**Media siap**.

## 1. Infrastruktur dasar

```powershell
cd C:\ISO
C:\hands-on-hyper-v\scripts\01-base-infrastructure\Build-BaseInfra.ps1
```

Pilihan: `-LabPath D:\HyperV-Lab` untuk drive lain, dan `-SCVMMMaxRam 16GB` untuk laptop 64 GB.

Script membuat dua virtual switch dan 7 VM, memasang IP, lalu memasang Hyper-V dan SET-vSwitch di ketiga host Hyper-V.
Satu bagian dikerjakan manual saat script memintanya:

1. Hyper-V Manager > **RTR-01** > *Connect*. Login `root`, tanpa password.
2. Ketik tiga baris yang ditampilkan script.

Selesai jika keenam VM Windows LULUS.

<details>
<summary><b>Opsional: demo manual seperti di video</b> (membuat VM, nested virtualization, dan SET dengan tangan)</summary>

**Switch dan VM**

1. Hyper-V Manager > *Virtual Switch Manager* > *Internal*, nama `vSW-Demo`.
2. *New > Virtual Machine*: `Demo-Windows`, Generation 2, RAM 3072 MB tanpa Dynamic Memory, switch `vSW-Demo`, disk
   40 GB, ISO Windows Server 2025.
3. Selama VM masih mati, di PowerShell laptop:

   ```powershell
   Set-VMProcessor -VMName Demo-Windows -ExposeVirtualizationExtensions $true
   Rename-VMNetworkAdapter -VMName Demo-Windows -NewName Uplink-1
   Add-VMNetworkAdapter -VMName Demo-Windows -Name Uplink-2 -SwitchName vSW-Demo
   Set-VMNetworkAdapter -VMName Demo-Windows -DeviceNaming On
   ```

4. *Settings*: Processor 4. Lalu Uplink-1 dan Uplink-2 > *Advanced Features* > centang *Enable MAC address spoofing*.

**Di dalam Demo-Windows**

1. Instal Windows Server 2025 Standard (Desktop Experience).
2. Cari adapter mana yang Uplink-1, lalu ganti nama keduanya. Contoh:

   ```powershell
   Get-NetAdapterAdvancedProperty -DisplayName "Hyper-V Network Adapter Name"
   Rename-NetAdapter "Ethernet" "Uplink-1"
   Rename-NetAdapter "Ethernet 2" "Uplink-2"
   Install-WindowsFeature Hyper-V -IncludeManagementTools -Restart
   ```

3. Setelah restart:

   ```powershell
   New-VMSwitch -Name SET-vSwitch -NetAdapterName Uplink-1, Uplink-2 -EnableEmbeddedTeaming $true
   ```

4. `ncpa.cpl` > *vEthernet (SET-vSwitch)* > IPv4: isi IP, gateway, dan DNS.

Hapus lagi setelah selesai: VM, `vSW-Demo`, dan file `.vhdx`-nya.

</details>

## 2. Active Directory

**DC-01: forest**

1. *Server Manager > Manage > Add Roles and Features*: **Active Directory Domain Services**.
2. Bendera kuning > *Promote this server to a domain controller* > *Add a new forest*: `vdc.lab`. NetBIOS `VDC`.
   Password DSRM = password lab. Install, lalu tunggu restart.

**DC-01: dua site** (*Tools > Active Directory Sites and Services*)

1. Ganti nama `Default-First-Site-Name` menjadi `Site-A-DC`.
2. *Sites > New Site*: `Site-B-DRC`, pilih `DEFAULTIPSITELINK`.
3. *Subnets > New Subnet*: `10.10.10.0/24` untuk `Site-A-DC`, dan `10.20.20.0/24` untuk `Site-B-DRC`.

**DC-02: domain controller kedua**

1. `sysdm.cpl` > *Change* > *Domain*: `vdc.lab`, dengan akun `VDC\Administrator`. Restart.
2. Pasang role **Active Directory Domain Services**, lalu promosikan: *Add a domain controller to an existing domain*,
   site `Site-B-DRC`, DNS server dan Global Catalog tetap dicentang.

**DNS di kedua DC** (`ncpa.cpl` > IPv4)

| Server | Preferred | Alternate |
|---|---|---|
| DC-01 | 10.10.10.10 | 10.20.20.10 |
| DC-02 | 10.20.20.10 | 10.10.10.10 |

**Server lain**: script memeriksa semua langkah di atas, lalu menggabungkan empat server lain ke domain.

```powershell
C:\hands-on-hyper-v\scripts\02-active-directory\Join-Domain.ps1
```

## 3. Failover Cluster

**DC-01: iSCSI Target**

1. *Disk Management*: disk 60 GB > *Online* > *Initialize* (GPT) > *New Simple Volume*, huruf `E:`.
2. *Add Roles and Features > File and Storage Services > File and iSCSI Services*: **iSCSI Target Server**.
3. *Server Manager > File and Storage Services > iSCSI > New iSCSI Virtual Disk*: volume `E:`, nama `LUN-Quorum`, 1 GB.
   Buat target baru `CLU-SITEA` dengan *Access Servers* berupa *IP Address* `10.10.10.21` dan `10.10.10.22`. Tanpa CHAP.
4. Ulangi untuk `LUN-CSV-01`, 40 GB, dengan target yang sama.

**Kedua node: Failover Clustering dan MPIO**

> Jalankan script ini **sebelum** menghubungkan node ke disk iSCSI.

```powershell
C:\hands-on-hyper-v\scripts\03-failover-cluster\Prepare-ClusterNodes.ps1
```

Lab ini hanya punya satu jalur per node, jadi MPIO belum dipakai untuk redundansi. MPIO dipasang karena SCVMM
mengharapkannya di host yang memakai iSCSI.

**HV-NODE-01 dan HV-NODE-02: iSCSI Initiator**

1. `iscsicpl.exe` > *Discovery > Discover Portal*: `10.10.10.10`.
2. *Targets* > pilih targetnya > *Connect*. Centang *Add this connection to the list of Favorite Targets* dan
   *Enable multi-path*.

**HV-NODE-01 saja: format disk** (*Disk Management*)

Untuk disk 1 GB dan 40 GB: *Online* > *Initialize* (GPT) > *New Simple Volume*, NTFS, **tanpa** huruf drive. Label
`Quorum` dan `CSV01`.

**HV-NODE-01: cluster** (*Failover Cluster Manager*)

1. *Validate Configuration*: kedua node, semua test. Tanda merah harus diperbaiki dulu. Peringatan kuning ini wajar di
   lab: *Validate Network Communication* (satu jaringan), *Validate Microsoft MPIO-based disks* (satu jalur ke storage),
   dan *Validate Software Update Levels*.
2. *Create Cluster*: `CLU-SITEA`, alamat `10.10.10.30`, *Add all eligible storage to the cluster* dicentang.
3. *Storage > Disks*: disk 1 GB harus menjadi *Disk Witness in Quorum*. Jika bukan, atur lewat
   *More Actions > Configure Cluster Quorum Settings*.
4. Klik kanan disk 40 GB > *Add to Cluster Shared Volumes*. Hasilnya `C:\ClusterStorage\Volume1` di kedua node.

## 4. SCVMM 2025

```powershell
cd C:\ISO
C:\hands-on-hyper-v\scripts\04-scvmm\Prepare-SCVMM.ps1
```

Script membuat dua akun, memberi izin di host Hyper-V, lalu memasang ADK, WinPE, dan SQL Server di SCVMM-01.

| Akun | Fungsi |
|---|---|
| `VDC\svc-vmm` | Menjalankan layanan SCVMM |
| `VDC\svc-vmmhost` | Dipakai SCVMM untuk masuk ke host Hyper-V. SCVMM tidak menerima akun layanannya sendiri untuk ini. |

**SCVMM-01: instalasi**. Jalankan `C:\SCVMM\setup.exe` sebagai administrator > *Install*:

| Halaman | Isian |
|---|---|
| Select features | VMM management server (VMM console ikut terpilih) |
| Database configuration | Server `localhost`, instance `MSSQLSERVER`, database baru `VirtualManagerDB` |
| Service account | `VDC\svc-vmm`, password lab |
| Distributed key management | *Store my keys in Active Directory*: `CN=VMMDKM,DC=vdc,DC=lab` |
| Port dan Library | Biarkan bawaan |

**VMM Console: tambah host**

1. *Settings > Security > Run As Accounts > Create*: `RA-vmm-host`, dengan `VDC\svc-vmmhost`.
2. *VMs and Services > All Hosts > Create Host Group*: `Site-A` dan `Site-B`.
3. *Fabric > Add Resources > Hyper-V Hosts and Clusters* > domain tepercaya > `RA-vmm-host`:
   - `CLU-SITEA.vdc.lab` ke host group `Site-A`;
   - `HV-DRC-01.vdc.lab` ke host group `Site-B`.

**Restart kedua node, satu per satu**, sebelum membuat VM-APP-01. DC-01 tetap menyala, karena disk cluster ada di sana.
Menambahkan host ke SCVMM bisa mengganggu koneksi storage, dan disk cluster bisa berhenti menerima tulisan.

1. Restart HV-NODE-02. Tunggu sampai *Up* di *Failover Cluster Manager > Nodes*.
2. Restart HV-NODE-01. Tunggu sampai *Up*.
3. *Storage > Disks*: disk 40 GB harus *Online*, bukan *Online (No Access)*.

*Warning 20620* (host minta reboot untuk *Network Virtualization*) di kedua node ikut selesai dengan restart ini. Di
HV-DRC-01 boleh dilewati: fitur itu (jaringan virtual terpisah untuk banyak pelanggan, bagian dari SDN) tidak dipakai di
lab ini.

*Warning 26179* (Multipath I/O) di HV-DRC-01 juga wajar: host itu tidak memakai disk iSCSI, jadi MPIO tidak dipasang.

## 5. VM-APP-01 & Hyper-V Replica

**Membuat VM-APP-01**

```powershell
cd C:\ISO
C:\hands-on-hyper-v\scripts\05-vm-app-replica\Prepare-VMApp.ps1
```

Biarkan jendelanya terbuka. Saat script menunggu, kerjakan ini di HV-NODE-01:

1. *Failover Cluster Manager > Roles > Virtual Machines > New Virtual Machine* > HV-NODE-01.
2. Nama `VM-APP-01`, lokasi `C:\ClusterStorage\Volume1`, Generation 2, RAM 256 MB tanpa Dynamic Memory, switch
   `SET-vSwitch`, disk 4 GB, image `C:\ClusterStorage\Volume1\ISO\alpine.iso`.
3. *Settings > Security*: hapus centang *Enable Secure Boot*. *Start*.
4. *Connect*, login `root`, lalu ketik tiga baris yang ditampilkan script.

Selesai jika <http://10.10.10.100> terbuka dari DC-01.

**Penerima replika di kedua sisi**

1. HV-DRC-01, *Hyper-V Settings > Replication Configuration*: aktifkan sebagai Replica server, *Kerberos (HTTP)* port 80,
   *Allow replication from any authenticated server*, lokasi `R:\Replica`.
2. HV-NODE-01, *Failover Cluster Manager > Configure Role > Hyper-V Replica Broker*: `CLU-SITEA-RB`, `10.10.10.31`.
3. Klik kanan broker > *Replication Settings*: isian yang sama, lokasi `C:\ClusterStorage\Volume1\Replica`.

Replikasi berjalan satu arah pada satu waktu. Site A ikut dijadikan penerima supaya arahnya bisa dibalik setelah failover.

**Firewall**. Aturannya sudah ada di Windows, tetapi mati.

```powershell
# Di HV-DRC-01
Enable-NetFirewallRule -DisplayName "Hyper-V Replica HTTP Listener (TCP-In)"

# Di HV-NODE-01, untuk kedua node
Invoke-Command HV-NODE-01, HV-NODE-02 {
  Enable-NetFirewallRule -DisplayName "Hyper-V Replica HTTP Listener (TCP-In)" }
```

**Uji koneksi dua arah**

```powershell
# Di HV-NODE-01: Site A ke Site B
Test-VMReplicationConnection HV-DRC-01.vdc.lab 80 Kerberos

# Di HV-DRC-01: Site B ke Site A
Test-VMReplicationConnection CLU-SITEA-RB.vdc.lab 80 Kerberos
```

Uji kedua gagal karena nama tidak ditemukan? DNS Site B belum menerima nama broker. Tunggu hingga 10 menit, jalankan
`ipconfig /flushdns`, lalu ulangi.

**Aktifkan replikasi**

1. HV-NODE-01, *Failover Cluster Manager > Roles > VM-APP-01 > Replication > Enable Replication*: `HV-DRC-01.vdc.lab`,
   Kerberos port 80, 30 detik, hanya recovery point terbaru, salinan awal lewat jaringan.
2. HV-DRC-01, VM-APP-01 > *Settings > Network Adapter*: switch `SET-vSwitch`. Lalu *Failover TCP/IP*: `10.20.20.100`,
   `255.255.255.0`, gateway `10.20.20.1`, DNS `10.20.20.10`.

**Periksa hasilnya**

```powershell
C:\hands-on-hyper-v\scripts\05-vm-app-replica\Test-Replica.ps1
```

Semua baris harus LULUS sebelum Uji 4.

## 6. Uji ekstrem

Kerjakan berurutan: Uji 2 memindahkan VM-APP-01 ke node yang dimatikan di Uji 3.

| Uji | Yang dilakukan | Yang diharapkan |
|---|---|---|
| 1. SET Teaming | DC-01: `ping -t 10.10.10.21`. Laptop: HV-NODE-01 > *Settings* > Uplink-1 > *Not connected*, 20 detik, lalu kembalikan ke `vSW-SiteA`. | Ping tetap jalan; 0–2 bisa hilang |
| 2. Live Migration | DC-01: `ping -t 10.10.10.100`. Failover Cluster Manager: VM-APP-01 > *Move > Live Migration* > HV-NODE-02. | VM pindah tanpa mati; 0–1 ping bisa hilang |
| 3. Hard Crash | Laptop: HV-NODE-02 > *Turn Off*. | Cluster menunggu 240 detik, lalu menyalakan VM lagi di HV-NODE-01 |
| 4. Site A padam | Laptop: RTR-01 > *Settings* > SiteA > *Not connected*, lalu *Turn Off* DC-01, HV-NODE-01, dan HV-NODE-02. HV-DRC-01: VM-APP-01 > *Replication > Failover*, lalu *Start* jika VM masih mati. | Dari SCVMM-01, <http://10.20.20.100> terbuka; perubahan sekitar 30 detik terakhir bisa hilang |

**Antara Uji 3 dan Uji 4**, pulihkan lab dulu. Tanpa ini, Uji 4 bisa gagal atau memakai data lama.

```powershell
C:\hands-on-hyper-v\scripts\06-chaos-tests\Restore-AfterTests.ps1
```

**Setelah Uji 4** ada dua pilihan:

- **Batalkan** dan kembali ke Site A: jalankan `Restore-AfterTests.ps1` lagi. Perubahan yang terjadi di Site B ikut hilang.
- **Kunci** hasilnya: HV-DRC-01, VM-APP-01 > *Replication > Remove Recovery Points*, atau `Complete-VMFailover VM-APP-01`.
  Setelah ini failover **tidak bisa dibatalkan**, dan VM-APP-01 tinggal di Site B. Cara membalik arahnya ada di
  `Get-Help C:\hands-on-hyper-v\scripts\06-chaos-tests\Restore-AfterTests.ps1 -Full`.

## Mematikan dan menyalakan lab

Untuk jeda antar hari. Urutannya penting: disk cluster ada di DC-01, jadi DC-01 mati paling akhir dan menyala lebih dulu.
Lewati VM atau cluster yang belum dibuat.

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
C:\hands-on-hyper-v\scripts\99-aux\Remove-Lab.ps1
```

Menghapus semua VM lab, kedua virtual switch, dan folder lab. **Tidak bisa dibatalkan.** Memakai folder lab lain?
Tambahkan `-LabPath`. Folder media dan repo tidak disentuh.

## Jika ada masalah

| Gejala | Yang dicek |
|---|---|
| *running scripts is disabled on this system* | Jalankan `Set-ExecutionPolicy -Scope Process Bypass -Force` di jendela itu. |
| Script berhenti dengan `[GAGAL]` | Ikuti baris *Perbaiki*, lalu jalankan script yang sama lagi. |
| Script seperti macet | Judul jendela diawali *Select*? Jendelanya terklik dan script terjeda. Tekan Enter. |
| *credential is invalid* | VM masih menyiapkan Windows (belum sampai layar login): tunggu sampai selesai. Sudah di layar login: password berbeda dengan yang dipakai saat VM dibuat di langkah 1. |
| Disk cluster *Online (No Access)*, atau tidak bisa ditulis | Restart HV-NODE-01 dan HV-NODE-02; DC-01 tetap menyala. |
| Folder `ADK-offline` muncul lagi setelah dihapus | Installernya masih berjalan: `Get-Process adksetup, adkwinpesetup -ErrorAction SilentlyContinue \| Stop-Process -Force`, lalu hapus foldernya. |
| VM Alpine tidak mau boot dari ISO | *Settings > Security*: Secure Boot harus mati. |
| Server Windows di lab tidak punya internet | Tidak masalah: installer yang dibutuhkan dibawa script dari folder media. |

Setiap script punya penjelasan lengkap: `Get-Help <path script> -Full`.

## Isi repo

| Folder | Isi |
|---|---|
| `scripts/00-preparation` sampai `06-chaos-tests` | Script untuk langkah 0–6 di atas |
| `scripts/99-aux` | Alat bantu di luar langkah tutorial: membangun lab otomatis (`Build-Lab.ps1`), menjalankan semua uji otomatis (`Run-ChaosTests.ps1`), dan menghapus lab (`Remove-Lab.ps1`) |
| `scripts/99-aux/old-scripts` | Script dari struktur lama. Hanya arsip. |
