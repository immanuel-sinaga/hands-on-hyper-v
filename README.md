# Hands-on Hyper-V: Bangun Virtual Data Center di Laptop!

Script untuk video **Hands-on Hyper-V**: dua situs enterprise (Data Center + Disaster Recovery Center) di satu
laptop dengan nested virtualization, Active Directory, SET Teaming, iSCSI + CSV, WSFC, SCVMM, dan Hyper-V Replica.
Video menunjukkan setiap konsep secara manual satu kali; script mengerjakan yang berulang atau mudah salah.
Ikuti manual seperti di video, atau jalankan script-nya: hasilnya sama.

> ⚠️ **Hanya untuk lab.** Beberapa pilihan sengaja disederhanakan demi RAM laptop (DC-01 merangkap iSCSI Target,
> tanpa VLAN, replikasi dari server mana pun di domain). Microsoft menyatakan nested virtualization tidak cocok
> untuk Windows Server Failover Clustering di produksi
> ([Nested virtualization](https://learn.microsoft.com/windows-server/virtualization/hyper-v/nested-virtualization)).

**Sebelum menjalankan script:** baca header-nya (`Get-Help .\<script>.ps1 -Full`, atau bagian atas file `.sh`).
Setiap script memeriksa semuanya dulu; jika ada yang tidak sesuai, ia menjelaskan cara memperbaikinya dan berhenti
tanpa mengubah apa pun. Yang sudah dikerjakan manual dan sesuai akan dilewati. Password tidak pernah ditulis di script.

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

## Yang dibutuhkan

- **Laptop:** Windows 10/11 Pro/Enterprise dengan Hyper-V (AMD Ryzen/EPYC: wajib Windows 11), RAM 32 GB
  (64 GB: SCVMM-01 bisa 16 GB), min. 8 thread dengan VT-x/AMD-V aktif, NVMe SSD dengan 80 GB kosong, internet saat build.
- **Unduhan** (gratis, evaluasi 180 hari), simpan di satu folder media, mis. `C:\ISO`:
  - Windows Server 2025 Evaluation (ISO): https://www.microsoft.com/evalcenter/download-windows-server-2025
  - SQL Server 2022 Evaluation (pilih *Download Media* → ISO): https://www.microsoft.com/evalcenter/download-sql-server-2022
  - System Center 2025 Virtual Machine Manager: https://www.microsoft.com/evalcenter/download-system-center-2025
  - Windows ADK **10.1.26100.x** + WinPE add-on versi yang sama (bukan 10.1.28000: tidak mendukung Windows Server 2025):
    https://learn.microsoft.com/windows-hardware/get-started/adk-install
  - Alpine Linux Virtual x86_64 (diuji dengan 3.23.4): https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-virt-3.23.4-x86_64.iso

## Urutan

| # | Script / perintah | Di mana | Video |
|---|---|---|---|
| 1–2 | Unduh ISO ke folder media, lalu `cd C:\ISO` | Laptop | 2.1 |
| 3 | `scripts/00-laptop/00-Setup-Lab.ps1` (Golden Image dari ISO, switch, 7 VM) | Laptop | 2.1 |
| 4 | Nyalakan tiap VM Windows, selesaikan OOBE (password Administrator) | Tiap VM Windows | — |
| 5 | `setup-alpine` (eth0 10.10.10.1, eth1 10.20.20.1), lalu `scripts/01-router/rtr-01-setup.sh` | RTR-01 | 2.2 |
| 6 | `scripts/02-identity/00-Set-LabIP.ps1 -NewName DC-01` → restart | DC-01 | 3.1 |
| 7 | `scripts/02-identity/01-DC01-New-Forest.ps1` | DC-01 | 3.2 |
| 8 | `scripts/02-identity/02-DC01-Sites-And-Accounts.ps1` | DC-01 | 3.3 |
| 9 | `00-Set-LabIP.ps1 -NewName DC-02` → restart | DC-02 | 3.1 |
| 10 | `03-DC02-Add-DomainController.ps1`; setelah restart, `00-Set-LabIP.ps1` lagi di DC-02 dan DC-01 (DNS akhir) | DC-02 / DC-01 | 3.4 |
| 11 | `scripts/03-hyperv-hosts/01-Setup-HyperVHost.ps1 -NewName <host>`; jalankan lagi setelah setiap restart sampai "selesai" (nama adapter, role, SET, IP, join, akun SCVMM) | 3 host Hyper-V | 4.1 |
| 12 | `scripts/04-storage/01-DC01-iSCSI-Target.ps1` | DC-01 | 4.2 |
| 13 | `scripts/04-storage/02-Node-iSCSI-Initiator.ps1` (2x jika diminta restart) | HV-NODE-01, -02 | 4.2 |
| 14 | `scripts/05-cluster/01-New-Cluster.ps1` | HV-NODE-01 | 5.1–5.2 |
| 15 | `scripts/01-router/rtr-01-temp-internet.sh on` (NIC sementara di Default Switch) | RTR-01 | 5.3 |
| 16 | `scripts/05-cluster/02-New-AppVM.ps1`, `setup-alpine`, lalu `vm-app-01-setup.sh` | HV-NODE-01 → VM-APP-01 | 5.3 |
| 17 | `rtr-01-temp-internet.sh off`, hapus NIC sementara | RTR-01 / laptop | — |
| — | SCVMM-01: `00-Set-LabIP.ps1 -NewName SCVMM-01`, `04-Join-Domain.ps1`, ADK, SQL, VMM (catatan lengkap di header `scripts/06-scvmm/01-Hosts-Prepare-For-VMM.ps1`) | SCVMM-01 | 6.1 |
| — | SQL memory: `sqlcmd -S localhost -E -Q "EXEC sp_configure 'show advanced options',1; RECONFIGURE; EXEC sp_configure 'max server memory (MB)',2048; RECONFIGURE;"` (4096 di laptop 64 GB) | SCVMM-01 | 6.1 |
| 18 | `scripts/07-replica/01-Setup-Replication.ps1` (HV-DRC-01 diatur dari jarak jauh; Broker, arah balik, firewall, replikasi, IP failover) | HV-NODE-01 | 7.2–7.3 |
| 19 | `scripts/07-replica/02-Test-FailoverIP.ps1` (wajib sebelum merekam) | Laptop | — |
| — | Uji chaos `scripts/08-chaos-tests/Test1`–`Test4`; pemulihan: `Restore-AfterTests.ps1` dari laptop | lihat header | 8.2–8.5 |

## Memindahkan file ke VM lab

VM lab tidak punya internet. **VM Windows:** dari laptop,
`Enable-VMIntegrationService -VMName <VM> -Name 'Guest Service Interface'`, lalu
`Copy-VMFile -Name <VM> -SourcePath <file> -DestinationPath C:\Lab\<nama file> -FileSource Host -CreateFullPath`.
Beberapa script memanggil script lain lewat path relatif (mis. `01-Setup-HyperVHost.ps1` memanggil
`00-Set-LabIP.ps1`), jadi salin seluruh folder `scripts` sekaligus. Dari folder repo di laptop:
`Get-ChildItem scripts -Recurse -File | ForEach-Object { Copy-VMFile -Name <VM> -SourcePath $_.FullName -DestinationPath ("C:\Lab\" + (Resolve-Path $_.FullName -Relative).TrimStart('.\')) -FileSource Host -CreateFullPath }`.
**Alpine:** VMConnect > *Clipboard* > *Type clipboard text* (RTR-01), atau `wget` dari GitHub (raw) saat internet
sementara aktif (VM-APP-01).

**Tip:** jangan klik di dalam jendela PowerShell saat script berjalan. Jika *QuickEdit Mode* aktif, script berhenti
sampai Esc ditekan (klik kanan judul jendela > Properties > Options > hapus centang QuickEdit Mode).

## Alat uji (bukan jalur tutorial)

`scripts/99-aux/` membangun seluruh lab secara otomatis (`Build-Lab.ps1`), menjalankan gladi uji chaos
(`Run-ChaosTests.ps1`), dan menghapus lab (`Remove-Lab.ps1`). Berdiri sendiri, tidak memakai script tutorial;
password lab tersimpan sebagai teks biasa di dalam VM selama build. Lihat `Get-Help .\Build-Lab.ps1 -Full`.
