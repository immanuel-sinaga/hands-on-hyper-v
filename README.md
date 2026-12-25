# Hands-on Hyper-V

Panduan membangun lab dari video "Hands-on Hyper-V: Bisakah Satu Laptop Jadi Data Center?": dua site, tujuh VM, Failover
Cluster, SCVMM, dan Hyper-V Replica di satu laptop. Semuanya dikerjakan satu script, `Build-Lab.ps1`.

> **Hanya untuk belajar.** Jangan pakai konfigurasi ini di produksi, dan pakai password khusus lab.

## 1. Siapkan laptop

- **RAM 32 GB.** VM memakai sampai sekitar 21 GB, sisanya untuk Windows.
- **NVMe SSD dengan 80 GB kosong**, di luar unduhan.
- **CPU minimal 8 thread**, dengan virtualisasi (VT-x atau AMD-V) aktif di BIOS.
- **Minimal Windows 11 Pro dengan Hyper-V aktif:** *Turn Windows features on or off* > centang **Hyper-V** > restart.
- **Internet dan listrik** tersambung selama lab dibangun. Setelah jadi, lab berjalan tanpa internet.

## 2. Unduh enam file

Buat folder `C:\ISO` dan simpan semuanya di sana. Jangan ganti nama filenya.

| Unduhan | Yang diambil |
|---|---|
| [Windows Server 2025 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-windows-server-2025) | ISO, English |
| [Alpine Linux Virtual 3.23.4](https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-virt-3.23.4-x86_64.iso) | ISO, x86_64 |
| [SQL Server 2022 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-sql-server-2022) | Jalankan installernya, pilih *Download Media* > ISO |
| [System Center 2025 Virtual Machine Manager](https://www.microsoft.com/en-us/evalcenter/download-system-center-2025) | `.zip`, tidak perlu diekstrak |
| [Windows ADK 10.1.26100.x](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install) | `adksetup.exe`, bukan versi 10.1.28000 |
| [WinPE add-on 10.1.26100.x](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install) | `adkwinpesetup.exe`, dari halaman yang sama |

Tidak perlu SCVMM? Cukup dua file pertama, lalu ketik `y` saat script bertanya.

## 3. Kenali foldernya

| Folder | Isi |
|---|---|
| `C:\ISO` | Keenam unduhan dan `Build-Lab.ps1`. Sisakan 6 GB kosong lagi untuk hasil ekstrak dan unduhan script. Jangan dipindah sampai lab selesai dibangun. |
| `C:\HyperV-Lab` | Semua VM dan disknya. Dibuat oleh script. |

Boleh di tempat lain: ganti `C:\ISO` di perintah bawah. Folder lab ditanyakan script sebelum membangun.

## 4. Jalankan script

Klik kanan Start > **Terminal (Admin)**, lalu tempel dua baris ini:

```powershell
irm https://raw.githubusercontent.com/immanuel-sinaga/hands-on-hyper-v/main/Build-Lab.ps1 -OutFile C:\ISO\Build-Lab.ps1
powershell -ExecutionPolicy Bypass -File C:\ISO\Build-Lab.ps1
```

Baris pertama mengunduh script, cukup sekali. Baris kedua membuka menunya. Repo ini tidak perlu di-clone.

```text
  ==================================================================
   HANDS-ON HYPER-V   Satu laptop, dua site, tujuh VM
  ==================================================================
   Lab      : belum dibangun
   Unduhan  : 6 dari 6 ada di C:\ISO

   [1]  Bangun lab                  laptop dan unduhan diperiksa dulu
   [2]  Unduhan                     daftar file dan halaman unduhannya
   [3]  Uji ketahanan lab           kabel putus, server mati, Site A padam (setelah lab jadi)
   [4]  Periksa replika             salinan VM di Site B (setelah lab jadi)
   [5]  Hapus lab                   tidak bisa dibatalkan
   [6]  Matikan lab                 sebelum mematikan laptop (tidak ada VM yang menyala)
   [0]  Keluar

  Pilih nomor, lalu Enter:
```

Ketik **1**, lalu Enter:

1. **Pilih folder lab.** Tekan Enter untuk `C:\HyperV-Lab`, atau ketik folder lain, misalnya `D:\HyperV-Lab`.
2. **Script memeriksa laptop dan unduhan.** Ada yang kurang? Script berhenti, dan menampilkan cara memperbaikinya.
3. **Buat password lab:** minimal 8 karakter, berisi 3 dari huruf besar, huruf kecil, angka, dan simbol, tanpa tanda kutip
   ganda (`"`).
4. **Tunggu sampai muncul "Lab selesai".** Prosesnya lama; biarkan jendelanya terbuka.

Script mengetik sendiri di konsol RTR-01 dan VM-APP-01. Kalau gagal, script menampilkan tiga baris untuk Anda ketik.

**Berhenti di tengah, atau laptop restart?** Buka menunya lagi dengan baris kedua, lalu pilih **1**. Script melanjutkan dari
fase terakhir.

| Fase | Yang dibangun |
|---|---|
| 1–2 | Image Windows, dua virtual switch, tujuh VM, dan router |
| 3–4 | Active Directory `vdc.lab` di kedua site |
| 5 | Hyper-V dan SET di tiga server, lalu semua server masuk domain |
| 6–7 | Disk bersama (iSCSI) dan Failover Cluster |
| 8–10 | SQL Server dan SCVMM |
| 11 | VM-APP-01 di dalam cluster |
| 12–13 | Hyper-V Replica, lalu pemeriksaan akhir |

## 5. Pakai labnya

Buka <http://10.10.10.100> di browser laptop: halaman VM-APP-01 harus tampil. Untuk masuk ke server, buka Hyper-V Manager >
klik dua kali VM-nya, lalu login sebagai `VDC\Administrator` dengan password lab.

| VM | Site | Tugas | vCPU | RAM | IP |
|---|---|---|---|---|---|
| RTR-01 | A dan B | Router antar-site | 1 | 256 MB | 10.10.10.1, 10.20.20.1 |
| DC-01 | A | Domain, DNS, disk bersama | 2 | 2 GB | 10.10.10.10 |
| HV-NODE-01 | A | Server Hyper-V, cluster `CLU-SITEA` | 4 | 3 GB | 10.10.10.21 |
| HV-NODE-02 | A | Server Hyper-V, cluster `CLU-SITEA` | 4 | 3 GB | 10.10.10.22 |
| DC-02 | B | Domain dan DNS | 1 | 2 GB | 10.20.20.10 |
| HV-DRC-01 | B | Server Hyper-V cadangan | 4 | 3 GB | 10.20.20.21 |
| SCVMM-01 | B | Konsol SCVMM | 4 | 4–8 GB | 10.20.20.40 |
| VM-APP-01 | di dalam cluster | Aplikasi web yang diuji | 1 | 256 MB | 10.10.10.100, di Site B 10.20.20.100 |

**Coba empat ujinya**, berurutan. Menu **3** menjalankannya otomatis; ini cara manualnya:

| Uji | Caranya | Hasilnya |
|---|---|---|
| 1. Kabel putus | DC-01: `ping -t 10.10.10.21`. Laptop: HV-NODE-01 > *Settings* > Uplink-1 > *Not connected*. Kembalikan ke `vSW-SiteA` sesudahnya. | Ping tetap jalan; 0–2 bisa hilang |
| 2. Live Migration | HV-NODE-01: Failover Cluster Manager > *Roles* > VM-APP-01 > *Move* > *Live Migration* | VM pindah server tanpa mati |
| 3. Server mati | Laptop: *Turn Off* server tempat VM-APP-01 berjalan | Cluster menunggu 4 menit, lalu VM menyala di server lain |
| 4. Site A padam | Laptop: RTR-01 > *Settings* > SiteA > *Not connected*, lalu *Turn Off* DC-01 dan kedua HV-NODE. HV-DRC-01: VM-APP-01 > *Replication* > *Failover*, lalu *Start* kalau VM masih mati. | Dari SCVMM-01, <http://10.20.20.100> terbuka |

Setelah Uji 3 dan setelah Uji 4, pilih menu **1** untuk memulihkan lab. Jangan pilih *Remove Recovery Points*
setelah Uji 4: failover jadi tidak bisa dibatalkan.

## Isi menu

| Menu | Gunanya |
|---|---|
| 1 | Membangun lab, atau melanjutkannya. Setelah jadi: menyalakan semua VM dan memulihkan lab setelah uji. |
| 2 | Melihat unduhan yang sudah ada dan yang belum, dan membuka halaman unduhannya |
| 3 | Menjalankan satu uji atau keempatnya, lalu memulihkan lab |
| 4 | Memeriksa Hyper-V Replica, tanpa mengubah lab |
| 5 | Menghapus lab, setelah Anda mengetik `HAPUS`. **Tidak bisa dibatalkan.** Unduhan tidak disentuh. |
| 6 | Mematikan lab dengan urutan yang aman |

## Mematikan dan menyalakan lab

**Mematikan:** pilih menu **6** dan tunggu sampai muncul "Lab sudah mati", baru matikan laptop. Kalau script berhenti di
tengah, pilih menu **6** lagi.

Cara manualnya:

1. HV-NODE-01: Failover Cluster Manager > klik kanan **CLU-SITEA** > *More Actions* > *Shut Down Cluster*.
2. Hyper-V Manager laptop, *Shut Down*: HV-NODE-01, HV-NODE-02, HV-DRC-01, SCVMM-01.
3. Setelah semuanya mati: DC-01, DC-02, lalu RTR-01.

**Menyalakan:** buka menunya dengan baris kedua di langkah 4, lalu pilih **1**. Semua VM dinyalakan dalam urutan yang benar.

## Jika ada masalah

| Gejala | Yang dilakukan |
|---|---|
| `[GAGAL]` atau `[BERHENTI]` | Ikuti petunjuk di layar, lalu pilih menu yang sama lagi. |
| `[GAGAL] NAT di laptop` | Docker atau lab lain memakai NAT, dan Windows hanya mendukung satu. Hapus dengan perintah yang ditampilkan. |
| *credential is invalid* | VM masih menyiapkan Windows: tunggu. |
| Lab lambat, atau koneksi antar VM putus | Laptop sempat *Sleep*? Matikan *Sleep*, lalu pilih menu 1. |
