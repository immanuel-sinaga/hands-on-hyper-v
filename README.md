# Hands-on Hyper-V: Bangun Virtual Data Center di Laptop!

Script PowerShell, script Alpine Linux, dan tabel IP untuk video **Hands-on Hyper-V**:
dua situs enterprise (Data Center + Disaster Recovery Center) di satu laptop dengan
nested virtualization, Active Directory, SET Teaming, iSCSI + CSV, WSFC, SCVMM, dan Hyper-V Replica.

> ⚠️ **Hanya untuk lab.** Beberapa pilihan sengaja disederhanakan demi RAM laptop (mis. DC-01 merangkap
> iSCSI Target, tanpa VLAN, replikasi dari server mana pun di domain). Jangan dipakai di produksi.
> Microsoft sendiri menyatakan nested virtualization tidak cocok untuk Windows Server Failover Clustering
> ([Nested virtualization](https://learn.microsoft.com/windows-server/virtualization/hyper-v/nested-virtualization)).
>
> Script belum diuji end-to-end di semua versi Windows Server. Jalankan bertahap, baca komentarnya,
> dan cek hasilnya sebelum lanjut.

## Topologi

```
                    Laptop (Windows 10/11 Pro, Hyper-V L0)
   ┌──────────── vSW-SiteA 10.10.10.0/24 ────────────┐   ┌──────── vSW-SiteB 10.20.20.0/24 ────────┐
   │ DC-01        .10  AD/DNS + iSCSI Target          │   │ DC-02      .10  AD/DNS sekunder          │
   │ HV-NODE-01   .21  ┐                              │   │ HV-DRC-01  .21  Hyper-V DR standalone    │
   │ HV-NODE-02   .22  ┘ WSFC CLU-SITEA .30           │   │ SCVMM-01   .40  SCVMM 2025 + SQL 2022    │
   │                     Replica Broker .31           │   │                                          │
   │   └─ VM-APP-01 .100 (nested, di CSV) ───── Hyper-V Replica ─────▶ VM-APP-01 .100 (saat DR)     │
   └──────────────────────┬───────────────────────────┘   └────────────────────┬─────────────────────┘
                          └──────────── RTR-01 (Alpine) .1 ◀────────────────────┘
```

Diagram topologi lengkap: [Site A](docs/topology-site-a.png) · [Site B](docs/topology-site-b.png)

Detail lengkap: [docs/ip-plan.md](docs/ip-plan.md) · Uji chaos: [docs/chaos-tests.md](docs/chaos-tests.md)

## Yang dibutuhkan

| | Laptop 32 GB | Laptop 64 GB |
|---|---|---|
| RAM untuk VM | ~21,25 GB (sisa ~10,75 GB untuk host + perekam layar) | ~29,25 GB (SCVMM-01 bisa 16 GB penuh) |
| Storage | NVMe SSD, min. 80 GB kosong (terpakai ~45–65 GB dengan differencing disk) | sama |
| CPU | Min. 8 thread (total 20 vCPU, beberapa VM memakai 4 vCPU); VT-x / AMD-V aktif di BIOS | sama |
| OS host | Intel: Windows 10/11 Pro/Enterprise dengan Hyper-V. **AMD (Ryzen/EPYC): wajib Windows 11** (nested virtualization di AMD butuh Windows 11 / Server 2022 ke atas) | sama |

ISO: Windows Server 2025 Evaluation (Desktop Experience), SQL Server 2022 Evaluation,
System Center 2025 VMM Evaluation + Windows ADK (dan WinPE add-on) untuk Windows Server 2025,
Alpine Linux `virt` x86_64.

> **Kenapa SCVMM 2025?** Semua VM memakai Windows Server 2025. SCVMM 2022 tidak mendukung
> Windows Server 2025 sebagai host Hyper-V maupun server VMM; dukungan itu baru ada di VMM 2025.
> Jika ingin tetap memakai SCVMM 2022, turunkan SEMUA VM Windows ke Server 2022.

## Urutan menjalankan

Kolom **Di mana** menunjukkan mesin tempat script dijalankan (PowerShell sebagai Administrator).

### 1. Laptop & Golden Image
| # | Script | Di mana |
|---|---|---|
| 1 | Kumpulkan ISO Windows Server 2025 dan Alpine `virt` x86_64 dalam satu folder media (mis. `C:\ISO`) | Laptop |
| 2 | `cd C:\ISO` (folder media) | Laptop |
| 3 | `& <repo>\scripts\00-host\00-Setup-Lab.ps1`: Golden Image 40 GB langsung dari ISO (tanpa sysprep), switch `vSW-SiteA`/`vSW-SiteB`, dan 7 VM. VM di `C:\HyperV-Lab` (ubah dengan `-LabPath`); laptop 64 GB: tambah `-SCVMMMaxRam 16GB` | Laptop |
| 4 | Saat menyalakan tiap VM Windows pertama kali, selesaikan OOBE (password Administrator) | Tiap VM Windows |

### 2. Router & Active Directory
| # | Script | Di mana |
|---|---|---|
| 5 | Instal Alpine (`setup-alpine`), lalu `scripts/07-alpine/rtr-01-setup.sh` | RTR-01 |
| 6 | `00-Set-LabIP.ps1 -NewName DC-01` (IP, gateway, DNS diambil dari rencana lab) → restart | DC-01 |
| 7 | `01-DC01-New-Forest.ps1` | DC-01 |
| 8 | `02-DC01-Sites-And-Accounts.ps1` | DC-01 |
| 9 | `00-Set-LabIP.ps1 -NewName DC-02` → restart | DC-02 |
| 10 | `03-DC02-Add-DomainController.ps1`; setelah DC-02 restart, jalankan lagi `00-Set-LabIP.ps1 -NewName DC-02` di DC-02 dan `-NewName DC-01` di DC-01 (DNS ke urutan akhir) | DC-02 / DC-01 |

### 3. Host Hyper-V & jaringan (HV-NODE-01, HV-NODE-02, HV-DRC-01)
| # | Script | Di mana |
|---|---|---|
| 11 | `scripts/03-network/01-HyperVHost-Install-Role.ps1` (restart otomatis) | tiap host |
| 12 | `scripts/03-network/02-New-SETSwitch.ps1 -NewName <HV-NODE-01 / HV-NODE-02 / HV-DRC-01>` → restart | tiap host |
| 13 | `scripts/01-active-directory/04-Join-Domain.ps1` | tiap host |
| 14 | `scripts/01-active-directory/05-HyperVHost-PostJoin.ps1` | tiap host |

### 4. Storage & cluster (Site A)
| # | Script | Di mana |
|---|---|---|
| 15 | `scripts/02-storage/01-DC01-iSCSI-Target.ps1` | DC-01 |
| 16 | `scripts/02-storage/02-Node-iSCSI-Initiator.ps1` (jalankan 2x jika diminta restart) | HV-NODE-01, HV-NODE-02 |
| 17 | `scripts/04-cluster/01-New-Cluster.ps1` | HV-NODE-01 |
| 18 | `rtr-01-temp-internet.sh on` (NIC sementara di Default Switch) | RTR-01 |
| 19 | `scripts/04-cluster/02-New-AppVM.ps1`, instal Alpine, lalu `vm-app-01-setup.sh` | HV-NODE-01 → VM-APP-01 |
| 20 | `rtr-01-temp-internet.sh off`, hapus NIC sementara | RTR-01 / laptop |

### 5. SCVMM (Site B)
Lihat [scripts/05-scvmm/README.md](scripts/05-scvmm/README.md).
Host dikelola dengan Run As `VDC\svc-vmmhost` (bukan akun layanan `svc-vmm`). Script 16 sudah mengisi daftar
perangkat MPIO yang ditulis VMM, agar menambahkan CLU-SITEA tidak memutus jalur iSCSI saat VM-APP-01 berjalan.

### 6. Hyper-V Replica
| # | Script | Di mana |
|---|---|---|
| 21 | `scripts/06-replica/01-Cluster-ReplicaBroker.ps1` | HV-NODE-01 |
| 22 | `scripts/06-replica/02-DRC-ReplicaServer.ps1` | HV-DRC-01 |
| 23 | `scripts/06-replica/03-Enable-AppReplication.ps1` | HV-NODE-01 |
| 24 | `scripts/06-replica/04-DRC-FailoverIP.ps1` | HV-DRC-01 |

Replikasi bisa dua arah: script 21 juga menjadikan cluster Replica Server lewat broker `CLU-SITEA-RB`
(Kerberos port 80, penyimpanan di CSV), dan script 22 menguji koneksi dari HV-DRC-01 ke broker itu.
Arah normal tetap CLU-SITEA → HV-DRC-01; arah balik dipakai untuk failback setelah failover.

### 7. Uji chaos
`scripts/08-chaos-tests/` — urutan, tempat menjalankan, dan hasil yang diharapkan ada di
[docs/chaos-tests.md](docs/chaos-tests.md).
Pemulihan setelah uji (sebelum Uji 4, dan setelah gladi Uji 4): `scripts/08-chaos-tests/Restore-AfterTests.ps1` dari laptop.

## Tips rekaman

- Wallpaper per situs: **biru** (Site A), **merah/oranye** (Site B), **hijau** (SCVMM) agar penonton tidak tersesat.
- Kelola server dari SCVMM-01 atau DC-01; Server Manager di node 3 GB dimatikan otomatis saat logon.
- Lewati progress bar instalasi; tampilkan Task Manager laptop di awal dan akhir video.
- Password tidak pernah ditulis di script: semua diminta saat dijalankan.
