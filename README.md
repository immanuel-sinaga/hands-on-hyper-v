# Hands-on Hyper-V

Script untuk membangun lab di video "Hands-on Hyper-V: Bisakah Satu Laptop Jadi Data Center?": dua situs, tujuh VM,
Failover Cluster, SCVMM, dan Hyper-V Replica di satu laptop. Semuanya dibangun oleh satu script, `Build-Lab.ps1`.

> **Hanya untuk belajar.** Jangan pakai konfigurasi ini di produksi, dan pakai password khusus lab.

## 1. Siapkan laptop

- RAM 32 GB.
- SSD dengan 80 GB kosong, setelah semua unduhan selesai.
- CPU minimal 8 thread, dengan virtualisasi (VT-x atau AMD-V) aktif di BIOS.
- Minimal Windows 11 Pro dengan Hyper-V aktif: *Turn Windows features on or off* > centang **Hyper-V** > restart.
- Internet selama script berjalan.
- Belum ada NAT lain di Windows, misalnya dari Docker atau lab lain. Cek di PowerShell Administrator dengan `Get-NetNat`:
  tidak ada hasil berarti aman.

## 2. Unduh enam file

Simpan semuanya di satu folder, di luar OneDrive. Isi formulir jika halaman Microsoft memintanya.

| Unduhan | File | Dipakai di opsi |
|---|---|---|
| [Windows Server 2025 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-windows-server-2025) | ISO, English | `-WindowsIsoPath` |
| [SQL Server 2022 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-sql-server-2022) | Jalankan installernya, pilih *Download Media* > ISO | `-SqlIsoPath` |
| [System Center 2025 Virtual Machine Manager](https://www.microsoft.com/en-us/evalcenter/download-system-center-2025) | `.zip`. Dapat `.exe`? Jalankan dulu, lalu pakai folder hasil ekstraknya | `-VmmMediaPath` |
| [Windows ADK 10.1.26100.x](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install) | `adksetup.exe`, bukan versi 10.1.28000 | `-AdkSetupPath` |
| [WinPE add-on 10.1.26100.x](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install) | `adkwinpesetup.exe`, dari halaman yang sama | `-AdkWinPESetupPath` |
| [Alpine Linux Virtual x86_64 3.23.4](https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-virt-3.23.4-x86_64.iso) | ISO | `-AlpineIsoPath` |

Tidak perlu SCVMM? Cukup unduh Windows Server dan Alpine, lalu pakai `-SkipSCVMM` di langkah 4.

## 3. Tentukan tiga folder

| Folder | Isi | Contoh |
|---|---|---|
| **Media** | Keenam unduhan. Script menambahkan `ADK-offline`, `WinPE-offline`, dan hasil ekstrak SCVMM di sini. Jangan dipindah sampai lab selesai dibangun. | `C:\ISO` |
| **Repo** | Isi repo ini: *Code > Download ZIP* lalu ekstrak, atau `git clone`. Pilih folder yang langsung berisi `scripts`. | `C:\hands-on-hyper-v` |
| **Lab** | Semua VM dan disknya. Dibuat oleh script; butuh 80 GB kosong. | `C:\HyperV-Lab` |

Ketiganya boleh di drive mana saja.

## 4. Jalankan script

Buka **Windows PowerShell** (bawaan Windows) dengan *Run as administrator*. Semua perintah dijalankan di laptop; tidak ada
yang disalin ke dalam VM.

**a. Isi ketiga folder Anda**, lalu lihat nama file di folder Media:

```powershell
$Media = 'C:\ISO'
$Repo  = 'C:\hands-on-hyper-v'
$Lab   = 'C:\HyperV-Lab'

Set-ExecutionPolicy -Scope Process Bypass -Force
Get-ChildItem $Media
```

**b. Ganti nama file di bawah** dengan nama yang muncul tadi, lalu jalankan di jendela yang sama:

```powershell
& "$Repo\scripts\Build-Lab.ps1" `
  -WindowsIsoPath    "$Media\WindowsServer2025.iso" `
  -SqlIsoPath        "$Media\SQLServer2022.iso" `
  -VmmMediaPath      "$Media\SCVMM2025.zip" `
  -AdkSetupPath      "$Media\adksetup.exe" `
  -AdkWinPESetupPath "$Media\adkwinpesetup.exe" `
  -AlpineIsoPath     "$Media\alpine-virt-3.23.4-x86_64.iso" `
  -LabPath           $Lab
```

Tanpa SCVMM: hapus baris `-SqlIsoPath`, `-VmmMediaPath`, `-AdkSetupPath`, dan `-AdkWinPESetupPath`, lalu tulis
`-SkipSCVMM` di akhir baris terakhir: `-LabPath $Lab -SkipSCVMM`.

**c. Buat password lab** saat script memintanya di awal: minimal 8 karakter, berisi 3 dari huruf besar,
huruf kecil, angka, dan simbol, tanpa tanda kutip ganda (`"`). Password ini dipakai untuk semua akun lab dan
**tersimpan sebagai teks biasa di dalam VM Windows**, jadi jangan pakai password asli. Simpan, karena script lain juga
memintanya.

**d. Ketik tiga baris, dua kali.** Script menunggu di fase 2 dan fase 11, dan menampilkan apa yang harus diketik.
Kerjakan segera: script berhenti jika instalasinya belum selesai dalam 30 menit. Ctrl+V tidak berfungsi di konsol VM:
ketik persis seperti di layar, atau pakai menu *Clipboard > Type clipboard text*.

- Fase 2: Hyper-V Manager > **RTR-01** > *Connect*. Login `root`, tanpa password.
- Fase 11: *Connect* ke **HV-NODE-01**, login `VDC\Administrator`, buka Hyper-V Manager di dalamnya > **VM-APP-01** >
  *Connect*. Login `root`, tanpa password.

Sisanya berjalan sendiri. Selama membangun dan memakai lab, colokkan laptop ke listrik dan matikan *Sleep*.

**e. Selesai** jika muncul **Lab selesai**. Buka <http://10.10.10.100> di browser laptop: halaman VM-APP-01 harus tampil.
Login di semua VM Windows memakai `VDC\Administrator` dan password lab. Lalu periksa replikanya:

```powershell
& "$Repo\scripts\Test-Replica.ps1"
```

## Jika script berhenti, atau laptop restart

1. Perbaiki penyebabnya jika script menyebutkannya.
2. Buka lagi Windows PowerShell sebagai Administrator dan ulangi langkah 4a.
3. Jalankan perintah 4b yang sama dengan password yang sama. Di akhir baris terakhir, tulis nomor fase terakhir
   yang tampil, misalnya `-LabPath $Lab -StartPhase 6`. Jika pesannya menyebut nomor lain, ikuti pesannya.
4. Berhenti di fase 11 setelah VM-APP-01 terinstal? Pakai `-StartPhase 12`, bukan 11, setelah <http://10.10.10.100>
   terbuka di laptop. Jika laptop restart, nyalakan dulu semua VM ([urutannya](#mematikan-dan-menyalakan-lab)).

Di fase lain, VM yang mati dinyalakan lagi oleh script.

## Yang dikerjakan script

| Fase | Isi |
|---|---|
| 1 | Windows siap pakai dari ISO, dua virtual switch, tujuh VM |
| 2 | Router RTR-01 |
| 3–4 | Active Directory `vdc.lab` di DC-01 dan DC-02 |
| 5 | Hyper-V dan SET Teaming di tiga server; semua server masuk domain |
| 6–7 | Disk iSCSI dan Failover Cluster |
| 8–10 | SQL Server, SCVMM, dan host-nya (dilewati dengan `-SkipSCVMM`) |
| 11 | VM-APP-01 di dalam cluster |
| 12–13 | Hyper-V Replica, lalu pemeriksaan akhir |

## Script lain

Jalankan dengan cara yang sama: `& "$Repo\scripts\<nama script>"`, setelah langkah 4a.

| Script | Gunanya |
|---|---|
| `Test-Replica.ps1` | Memeriksa Hyper-V Replica. Jalankan lagi sebelum Uji 4 (Site A padam). |
| `Restore-AfterTests.ps1` | Memulihkan lab setelah Uji 3 (server mati), dan setelah Uji 4 selama failover-nya belum dikunci (*Remove Recovery Points*). |
| `Run-ChaosTests.ps1` | Menjalankan keempat uji otomatis. Uji 4 dibatalkan dan Site A dipulihkan di akhir. |
| `Remove-Lab.ps1` | Menghapus seluruh lab setelah Anda mengetik `HAPUS`. **Tidak bisa dibatalkan.** Tambahkan `-LabPath $Lab` jika folder Lab bukan `C:\HyperV-Lab`. Folder Media dan Repo tidak disentuh. |

File lain di `scripts` dipakai oleh `Build-Lab.ps1`; jangan dipindah. Penjelasan lengkap setiap script:
`Get-Help "$Repo\scripts\Build-Lab.ps1" -Full`.

## Mematikan dan menyalakan lab

- Mematikan: di HV-NODE-01, buka Failover Cluster Manager > klik kanan **CLU-SITEA** > *More Actions* >
  *Shut Down Cluster*. Lalu di laptop, *Shut Down* HV-NODE-01, HV-NODE-02, HV-DRC-01, dan SCVMM-01. Setelah semuanya
  mati: DC-01, DC-02, lalu RTR-01.
- Menyalakan: RTR-01, DC-01, dan DC-02 dulu. Setelah bisa login: HV-NODE-01, HV-NODE-02, HV-DRC-01, lalu SCVMM-01.
- Periksa di Failover Cluster Manager: kedua node *Up* dan VM-APP-01 *Running*. Belum? *More Actions* > *Start Cluster*,
  atau klik kanan VM-APP-01 > *Start*.

## Jika ada masalah

| Gejala | Yang dilakukan |
|---|---|
| *running scripts is disabled on this system* | Jalankan `Set-ExecutionPolicy -Scope Process Bypass -Force` di jendela itu. |
| Script seperti macet | Judul jendela diawali *Select*? Jendelanya terklik dan script terjeda. Tekan Enter. |
| *File tidak ditemukan*, atau *Media SCVMM tidak ada/tidak ditemukan* | Nama file di langkah 4b belum sama dengan isi folder Media. |
| *Sudah ada NAT lain di laptop* | Catat dan hapus NAT itu dulu. Caranya ada di `Get-Help "$Repo\scripts\Build-Lab.ps1" -Full`. |
| *credential is invalid* | Windows di VM masih disiapkan: tunggu. Sudah di layar login: password berbeda dengan saat lab dibuat. Tekan Ctrl+C, lalu jalankan lagi dengan password yang benar. |
| Disk cluster *Online (No Access)* | Restart HV-NODE-02, tunggu *Up*, lalu HV-NODE-01. DC-01 tetap menyala. |
