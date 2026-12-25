# Hands-on Hyper-V

Script untuk membangun lab di video "Hands-on Hyper-V: Bisakah Satu Laptop Jadi Data Center?". Hanya untuk belajar.

## Yang dibutuhkan

- Laptop RAM 32 GB, CPU 8 thread, SSD kosong 80 GB setelah semua unduhan, minimal Windows 11 Pro dengan Hyper-V aktif, dan internet.
- Belum ada NAT lain di Windows (misalnya dari Docker). Jika ada, script berhenti dan memberi tahu.
- Enam unduhan ini di satu folder, misalnya `C:\ISO`:
  - [Windows Server 2025 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-windows-server-2025) (ISO)
  - [SQL Server 2022 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-sql-server-2022) (jalankan installernya, *Download Media* > ISO)
  - [SCVMM 2025](https://www.microsoft.com/en-us/evalcenter/download-system-center-2025) (`.zip`)
  - [Windows ADK dan WinPE add-on 10.1.26100.x](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install) (dua installer, bukan versi 10.1.28000)
  - [Alpine Linux Virtual 3.23.4](https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-virt-3.23.4-x86_64.iso) (ISO)

## Membangun lab

Unduh repo ini (*Code > Download ZIP*) dan ekstrak. Lalu, di PowerShell sebagai Administrator, sesuaikan folder dan nama
file dengan milik Anda:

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

- Script meminta satu password untuk seluruh lab. **Password ini tersimpan sebagai teks biasa di dalam VM Windows**, jadi
  jangan pakai password asli. Jangan memakai tanda kutip ganda (`"`).
- Dua kali script berhenti dan menampilkan tiga baris. Buka konsol VM yang disebut, login `root`, lalu ketik ketiganya.
- Gagal di tengah, atau laptop restart? Jalankan perintah yang sama dengan `-StartPhase <nomor fase terakhir>` dan password
  yang sama. VM yang mati dinyalakan lagi oleh script.
- Selama membangun dan memakai lab, colokkan laptop ke listrik dan matikan *Sleep*.

## Script lain

- `Test-Replica.ps1`: memeriksa Hyper-V Replica. Jalankan sebelum Uji 4 (Site A padam).
- `Restore-AfterTests.ps1`: memulihkan lab setelah Uji 3 (server mati) dan setelah Uji 4.
- `Run-ChaosTests.ps1`: menjalankan keempat uji otomatis.
- `Remove-Lab.ps1`: menghapus seluruh lab. Tidak bisa dibatalkan.

## Mematikan dan menyalakan lab

- Mematikan: *Shut Down Cluster* di Failover Cluster Manager, lalu *Shut Down* HV-NODE-01, HV-NODE-02, HV-DRC-01, dan
  SCVMM-01. Setelah semuanya mati: DC-01, DC-02, lalu RTR-01.
- Menyalakan: RTR-01, DC-01, dan DC-02 dulu. Setelah bisa login: HV-NODE-01, HV-NODE-02, HV-DRC-01, lalu SCVMM-01.
