# Hands-on Hyper-V

Script untuk membangun lab di video "Hands-on Hyper-V: Bisakah Satu Laptop Jadi Data Center?": dua situs, tujuh VM,
Failover Cluster, SCVMM, dan Hyper-V Replica di satu laptop.

Ikuti langkah 1 sampai 5 berurutan. Bagian sesudahnya hanya dibuka saat perlu.

> **Hanya untuk belajar.** Jangan pakai konfigurasi ini di produksi, dan jangan pakai password asli.

## 1. Siapkan laptop

- RAM 32 GB, dan CPU minimal 8 thread dengan virtualisasi (VT-x atau AMD-V) aktif di BIOS.
- SSD dengan 80 GB kosong setelah semua unduhan selesai.
- Minimal Windows 11 Pro dengan Hyper-V aktif: *Turn Windows features on or off* > centang **Hyper-V** > restart.
- Belum ada NAT lain, misalnya dari Docker. Cek di PowerShell Administrator dengan `Get-NetNat`: tidak ada hasil berarti
  aman.
- Internet selama script berjalan. Listrik tersambung dan *Sleep* dimatikan selama lab dibangun dan dipakai.

## 2. Unduh enam file

Simpan semuanya di satu folder, di luar OneDrive. Isi formulir jika halaman Microsoft memintanya.
Tidak perlu SCVMM? Cukup unduh dua file pertama.

| Unduhan | Yang diambil |
|---|---|
| [Windows Server 2025 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-windows-server-2025) | ISO, English |
| [Alpine Linux Virtual 3.23.4](https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-virt-3.23.4-x86_64.iso) | ISO, x86_64 |
| [SQL Server 2022 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-sql-server-2022) | Jalankan installernya, pilih *Download Media* > ISO |
| [System Center 2025 Virtual Machine Manager](https://www.microsoft.com/en-us/evalcenter/download-system-center-2025) | `.zip`. Dapat `.exe`? Jalankan dulu, lalu pakai folder hasil ekstraknya |
| [Windows ADK 10.1.26100.x](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install) | `adksetup.exe`, bukan versi 10.1.28000 |
| [WinPE add-on 10.1.26100.x](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install) | `adkwinpesetup.exe`, dari halaman yang sama |

## 3. Tentukan tiga folder

Ketiganya boleh di drive mana saja.

| Folder | Isi | Contoh |
|---|---|---|
| **Media** | Semua unduhan dari langkah 2. Script menambahkan beberapa GB di sini. Jangan dipindah sampai lab selesai dibangun. | `C:\ISO` |
| **Repo** | Isi repo ini: *Code > Download ZIP* lalu ekstrak. Pilih folder yang langsung berisi `scripts`, bukan `old`. | `C:\hands-on-hyper-v` |
| **Lab** | Semua VM dan disknya. Dibuat oleh script; drive-nya butuh 80 GB kosong. | `C:\HyperV-Lab` |

## 4. Bangun lab

Semua perintah dijalankan di laptop, di satu jendela **Windows PowerShell** yang dibuka dengan *Run as administrator*.

**4.1 Isi ketiga folder Anda.** Baris terakhir menampilkan nama file di folder Media.

```powershell
$Media = 'C:\ISO'
$Repo  = 'C:\hands-on-hyper-v'
$Lab   = 'C:\HyperV-Lab'
Set-ExecutionPolicy -Scope Process Bypass -Force
Get-ChildItem $Media
```

**4.2 Jalankan script.** Ganti dulu nama file di bawah dengan nama yang muncul di 4.1.

```powershell
& "$Repo\scripts\Build-Lab.ps1" `
  -WindowsIsoPath    "$Media\WindowsServer2025.iso" `
  -AlpineIsoPath     "$Media\alpine-virt-3.23.4-x86_64.iso" `
  -SqlIsoPath        "$Media\SQLServer2022.iso" `
  -VmmMediaPath      "$Media\SCVMM2025.zip" `
  -AdkSetupPath      "$Media\adksetup.exe" `
  -AdkWinPESetupPath "$Media\adkwinpesetup.exe" `
  -LabPath $Lab
```

Tanpa SCVMM:

```powershell
& "$Repo\scripts\Build-Lab.ps1" `
  -WindowsIsoPath    "$Media\WindowsServer2025.iso" `
  -AlpineIsoPath     "$Media\alpine-virt-3.23.4-x86_64.iso" `
  -SkipSCVMM -LabPath $Lab
```

**4.3 Buat password lab** saat diminta: minimal 8 karakter, berisi 3 dari huruf besar, huruf kecil, angka, dan simbol,
tanpa tanda kutip ganda (`"`). Password ini dipakai untuk semua akun lab dan **tersimpan sebagai teks biasa di dalam VM
Windows**. Catat, karena diminta lagi oleh script lain.

**4.4 Ketik tiga baris di konsol VM, dua kali.** Script menampilkan barisnya, lalu menunggu paling lama 30 menit. Ctrl+V
tidak berfungsi di sana: ketik persis seperti di layar, atau pakai menu *Clipboard > Type clipboard text*.

- Fase 2: Hyper-V Manager > **RTR-01** > *Connect*. Login `root`, tanpa password.
- Fase 11: *Connect* ke **HV-NODE-01**, login `VDC\Administrator`, buka Hyper-V Manager di dalamnya > **VM-APP-01** >
  *Connect*. Login `root`, tanpa password.

Sisanya berjalan sendiri sampai muncul **Lab selesai**.

## 5. Periksa hasilnya

1. Buka <http://10.10.10.100> di browser laptop: halaman VM-APP-01 harus tampil.
2. Periksa replikanya, di jendela PowerShell yang sama: `& "$Repo\scripts\Test-Replica.ps1"`

Login di semua VM Windows: `VDC\Administrator` dengan password lab.

## Jika script berhenti

Berlaku juga jika laptop restart.

1. Perbaiki penyebabnya, jika disebutkan di layar atau ada di tabel di bawah.
2. Buka lagi Windows PowerShell sebagai Administrator dan ulangi 4.1.
3. Ulangi perintah 4.2 dengan password yang sama. Tambahkan nomor fase terakhir yang tampil di akhir baris terakhir,
   misalnya `-LabPath $Lab -StartPhase 6`. Jika pesannya menyebut nomor lain, ikuti pesannya.
   VM yang mati dinyalakan lagi oleh script.

**Pengecualian: fase 11, setelah VM-APP-01 terinstal.** Pakai `-StartPhase 12`, setelah <http://10.10.10.100> terbuka di
laptop. Jika laptop restart, [nyalakan dulu semua VM](#mematikan-dan-menyalakan-lab).

| Gejala | Yang dilakukan |
|---|---|
| *running scripts is disabled on this system* | Ulangi 4.1 di jendela itu. |
| *File tidak ditemukan*, atau *Media SCVMM tidak ada/tidak ditemukan* | Samakan nama file di 4.2 dengan isi folder Media. |
| *Sudah ada NAT lain di laptop* | Catat dan hapus NAT itu. Caranya: `Get-Help "$Repo\scripts\Build-Lab.ps1" -Full`. |
| Script seperti macet, judul jendela diawali *Select* | Jendelanya terklik. Tekan Enter. |
| *credential is invalid*, VM masih menyiapkan Windows | Tunggu. |
| *credential is invalid*, VM sudah di layar login | Password berbeda dengan saat lab dibuat. Tekan Ctrl+C, lalu ulangi dengan password yang benar. |
| Disk cluster *Online (No Access)* | Restart HV-NODE-02, tunggu *Up*, lalu HV-NODE-01. DC-01 tetap menyala. |

## Mematikan dan menyalakan lab

**Mematikan**

1. Di HV-NODE-01: Failover Cluster Manager > klik kanan **CLU-SITEA** > *More Actions* > *Shut Down Cluster*.
2. Di Hyper-V Manager laptop, *Shut Down*: HV-NODE-01, HV-NODE-02, HV-DRC-01, SCVMM-01.
3. Setelah semuanya mati: DC-01, DC-02, lalu RTR-01.

**Menyalakan**

1. RTR-01, DC-01, DC-02. Tunggu sampai bisa login.
2. HV-NODE-01, HV-NODE-02, HV-DRC-01, SCVMM-01.
3. Di Failover Cluster Manager: kedua node harus *Up* dan VM-APP-01 *Running*. Belum? *More Actions* > *Start Cluster*,
   atau klik kanan VM-APP-01 > *Start*.

## Script lain

Jalankan dengan `& "$Repo\scripts\<nama script>"`, setelah 4.1.

| Script | Gunanya |
|---|---|
| `Test-Replica.ps1` | Memeriksa Hyper-V Replica. Jalankan lagi sebelum Uji 4 (Site A padam). |
| `Run-ChaosTests.ps1` | Menjalankan keempat uji otomatis. Uji 4 dibatalkan dan Site A dipulihkan di akhir. |
| `Restore-AfterTests.ps1` | Memulihkan lab setelah Uji 3 (server mati), dan setelah Uji 4 selama failover-nya belum dikunci (*Remove Recovery Points*). |
| `Remove-Lab.ps1` | Menghapus seluruh lab setelah Anda mengetik `HAPUS`. **Tidak bisa dibatalkan.** Folder Lab bukan `C:\HyperV-Lab`? Tambahkan `-LabPath $Lab`. Folder Media dan Repo tidak disentuh. |

File lain di `scripts` dipakai oleh `Build-Lab.ps1`; jangan dipindah.

## Isi setiap fase

| Fase | Isi |
|---|---|
| 1 | Windows siap pakai dari ISO, dua virtual switch, tujuh VM |
| 2 | Router RTR-01 |
| 3–4 | Active Directory `vdc.lab` di DC-01 dan DC-02 |
| 5 | Hyper-V dan SET Teaming di tiga server; semua server masuk domain |
| 6–7 | Disk iSCSI dan Failover Cluster |
| 8–10 | SQL Server, SCVMM, dan host-nya (dilewati tanpa SCVMM) |
| 11 | VM-APP-01 di dalam cluster |
| 12–13 | Hyper-V Replica, lalu pemeriksaan akhir |
