# Hands-on Hyper-V: Bangun Virtual Data Center di Laptop!

> **Placeholder.** README ini sengaja dikosongkan selama video dan materinya disusun ulang
> (deck, storyboard, videomaking guide, script). README lengkap ditulis setelah semuanya selesai.

## Catatan untuk README nanti

- Yang dibutuhkan: spesifikasi laptop, Hyper-V aktif, dan 6 unduhan beserta link (sama dengan deck slide 2).
- Persiapan: `scripts/00-preparation/Prepare-Media.ps1` dijalankan dari folder media, sebelum script lain.
- Infrastruktur dasar: `scripts/01-base-infrastructure/Build-BaseInfra.ps1` dari folder media yang sama. Laptop 64 GB: `-SCVMMMaxRam 16GB`.
- Active Directory: forest, site, dan DC-02 dikerjakan manual (seperti di video), lalu `scripts/02-active-directory/Join-Domain.ps1` memeriksanya dan menggabungkan 4 server lain.
- Failover cluster: iSCSI Target di DC-01 manual, lalu `scripts/03-failover-cluster/Prepare-ClusterNodes.ps1` (Failover Clustering + MPIO di kedua node, sebelum disk iSCSI dihubungkan). Setelah itu manual: iSCSI Initiator, format disk, cluster `CLU-SITEA`, witness, CSV.
- SCVMM: `scripts/04-scvmm/Prepare-SCVMM.ps1` dari folder media (akun, izin host, ADK + WinPE, SQL Server). Setelah itu manual: `C:\SCVMM\setup.exe` di SCVMM-01, Run As account, lalu tambah `CLU-SITEA` dan HV-DRC-01.
- VM-APP-01 dan Hyper-V Replica: `scripts/05-vm-app-replica/Prepare-VMApp.ps1` dari folder media; script menunggu VM-APP-01 dibuat manual, lalu memasang Alpine. Penerima di HV-DRC-01 dan cluster, broker, firewall, uji koneksi, dan replikasi dikerjakan manual, lalu diperiksa `Test-Replica.ps1` (wajib lulus sebelum Uji 4).
- Uji chaos: keempat uji dikerjakan manual. `scripts/06-chaos-tests/Restore-AfterTests.ps1` memulihkan lab: wajib setelah Uji 3 (sebelum Uji 4), dan setelah gladi Uji 4 yang belum dikunci. Gladi otomatis (opsional): `scripts/99-aux/Run-ChaosTests.ps1`.
- Sebelum menjalankan script: `Set-ExecutionPolicy -Scope Process Bypass -Force` (default Windows 11 = Restricted; repo dari ZIP juga ditandai dari internet).
- Aturan folder: media, repo, lab (`-LabPath`). Semua script dijalankan dari laptop; tidak ada yang disalin ke VM Windows.
- Urutan langkah dan nomor video. Header dan pesan sekitar 20 script menulis "lihat README" atau
  "README langkah N": samakan penomorannya.
- Tip QuickEdit Mode, dan catatan "hanya untuk lab".
- `scripts/99-aux`: alat uji, bukan jalur tutorial.
- `old-scripts/`: script dari struktur lama, hanya arsip, tidak dipakai di video.
