# Rencana IP & Spesifikasi VM

Semua VM adalah **Generation 2** dengan disk `.vhdx` dynamically expanding.
Tanpa VLAN: semua adapter *untagged*.

## Virtual switch di laptop (L0)

| Switch | Tipe | Subnet | Gateway (RTR-01) | VM yang terhubung |
|---|---|---|---|---|
| vSW-SiteA | Internal | 10.10.10.0/24 | 10.10.10.1 | RTR-01, DC-01, HV-NODE-01 (x2), HV-NODE-02 (x2) |
| vSW-SiteB | Internal | 10.20.20.0/24 | 10.20.20.1 | RTR-01, DC-02, HV-DRC-01 (x2), SCVMM-01 |

## VM

| Nama | Situs | OS & Peran | vCPU | RAM | Disk | NIC | IP | Gateway | DNS (primer, sekunder) |
|---|---|---|---|---|---|---|---|---|---|
| RTR-01 | Core | Alpine Linux, router antar-situs | 1 | 256 MB static | 4 GB | 2 (Site A + Site B) | 10.10.10.1 / 10.20.20.1 | — | — |
| DC-01 | Site A | AD/DNS primer + iSCSI Target | 2 | 2 GB dynamic | 40 GB diff + 60 GB data (iSCSI) | 1 (vSW-SiteA) | 10.10.10.10 | 10.10.10.1 | 10.10.10.10, 10.20.20.10 |
| HV-NODE-01 | Site A | Hyper-V cluster node 1 | 4 | 3 GB static | 40 GB diff | 2 → SET-vSwitch | 10.10.10.21 | 10.10.10.1 | 10.10.10.10, 10.20.20.10 |
| HV-NODE-02 | Site A | Hyper-V cluster node 2 | 4 | 3 GB static | 40 GB diff | 2 → SET-vSwitch | 10.10.10.22 | 10.10.10.1 | 10.10.10.10, 10.20.20.10 |
| CLU-SITEA | Site A | WSFC cluster (CNO) | — | — | — | — | 10.10.10.30 | — | otomatis |
| CLU-SITEA-RB | Site A | Hyper-V Replica Broker | — | — | — | — | 10.10.10.31 | — | otomatis |
| DC-02 | Site B | AD/DNS sekunder | 1 | 2 GB dynamic | 40 GB diff | 1 (vSW-SiteB) | 10.20.20.10 | 10.20.20.1 | 10.20.20.10, 10.10.10.10 |
| HV-DRC-01 | Site B | Hyper-V DR standalone | 4 | 3 GB static | 40 GB diff + 40 GB replica | 2 → SET-vSwitch | 10.20.20.21 | 10.20.20.1 | 10.20.20.10, 10.10.10.10 |
| SCVMM-01 | Site B | SCVMM 2025 + SQL Server 2022 lokal | 4 | dynamic, start 4 GB, max 8 GB (12–16 GB di laptop 64 GB) | 60 GB diff | 1 (vSW-SiteB) | 10.20.20.40 | 10.20.20.1 | 10.20.20.10, 10.10.10.10 |
| VM-APP-01 | L2 (nested) | Alpine Linux, web + ping | 1 | 256 MB static | 4 GB di LUN-CSV-01 | 1 (SET-vSwitch) | 10.10.10.100 (DR: 10.20.20.100) | 10.10.10.1 (DR: 10.20.20.1) | DC situs lokal |

> Catatan DNS awal: saat membuat forest, arahkan DC-01 ke 127.0.0.1. Setelah DC-02 dipromosikan,
> setiap DC memakai IP-nya sendiri sebagai DNS primer dan DC situs lain sebagai sekunder
> (DC-01: 10.10.10.10, 10.20.20.10 · DC-02: 10.20.20.10, 10.10.10.10), sesuai diagram topologi.

## Active Directory, cluster & storage

| Objek | Nilai | Catatan |
|---|---|---|
| Domain FQDN / NetBIOS | vdc.lab / VDC | Menghindari masalah mDNS `.local` |
| AD Sites & Subnets | Site-A-DC (10.10.10.0/24), Site-B-DRC (10.20.20.0/24) | DEFAULTIPSITELINK + Change Notification |
| WSFC (CNO) | CLU-SITEA (10.10.10.30) | HV-NODE-01 + HV-NODE-02 |
| Replica Broker | CLU-SITEA-RB (10.10.10.31) | Wajib untuk Hyper-V Replica di cluster; juga Replica Server cluster (Kerberos port 80, simpan di `C:\ClusterStorage\Volume1\Replica`) agar failback dari HV-DRC-01 bisa |
| iSCSI LUN | LUN-Quorum (1 GB dynamic) | Disk Witness |
| iSCSI LUN | LUN-CSV-01 (40 GB dynamic) | CSV `C:\ClusterStorage\Volume1`, tempat VM-APP-01 |
| Akun layanan SCVMM | VDC\svc-vmm | Local Admin di SCVMM-01 (dan di ketiga host Hyper-V) |
| Run As SCVMM untuk host | VDC\svc-vmmhost (Run As `RA-vmm-host`) | Local Admin di ketiga host Hyper-V; harus beda dari akun layanan (VMM Error ID 10421) |
| Container DKM SCVMM | CN=VMMDKM,DC=vdc,DC=lab | Menyimpan kunci enkripsi SCVMM |

## Warna wallpaper (untuk rekaman)

- Site A: **biru**
- Site B: **merah/oranye**
- SCVMM-01: **hijau**
