# Hands-on Hyper-V

Lab dari video "Hands-on Hyper-V: Bisakah Satu Laptop Jadi Data Center?": dua situs, tujuh VM, Failover Cluster, SCVMM,
dan Hyper-V Replica di satu laptop. Semuanya dibangun oleh satu file, `Build-Lab.ps1`.

> **Hanya untuk belajar.** Jangan pakai konfigurasi ini di produksi, dan jangan pakai password asli.

## 1. Siapkan laptop

- RAM 32 GB, CPU minimal 8 thread, virtualisasi (VT-x atau AMD-V) aktif di BIOS.
- 80 GB kosong di SSD, di luar unduhan.
- Windows 11 Pro ke atas dengan Hyper-V: *Turn Windows features on or off* > centang **Hyper-V** > restart.

## 2. Unduh enam file ke `C:\ISO`

Buat folder `C:\ISO`, lalu simpan semuanya di sana. Jangan ganti nama filenya.

| Unduhan | Yang diambil |
|---|---|
| [Windows Server 2025 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-windows-server-2025) | ISO, English |
| [Alpine Linux Virtual 3.23.4](https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-virt-3.23.4-x86_64.iso) | ISO |
| [SQL Server 2022 Evaluation](https://www.microsoft.com/en-us/evalcenter/download-sql-server-2022) | Jalankan yang terunduh, pilih *Download Media* > ISO |
| [System Center 2025 Virtual Machine Manager](https://www.microsoft.com/en-us/evalcenter/download-system-center-2025) | File `.zip`, tidak perlu diekstrak |
| [Windows ADK 10.1.26100.x](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install) | `adksetup.exe`, bukan versi 10.1.28000 |
| [WinPE add-on 10.1.26100.x](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install) | `adkwinpesetup.exe`, dari halaman yang sama |

Tidak perlu SCVMM? Cukup dua file pertama.

## 3. Jalankan

Klik kanan Start > **Terminal (Admin)** atau **PowerShell (Admin)**, lalu tempel dua baris ini:

```powershell
irm https://raw.githubusercontent.com/immanuel-sinaga/hands-on-hyper-v/main/Build-Lab.ps1 -OutFile C:\ISO\Build-Lab.ps1
powershell -ExecutionPolicy Bypass -File C:\ISO\Build-Lab.ps1
```

Baris pertama mengunduh script, baris kedua menjalankannya. Script memeriksa laptop dan unduhan, meminta Anda membuat
password lab, lalu membangun semuanya sendiri. Biarkan jendelanya terbuka, laptop tercolok ke listrik, dan internet
menyala sampai muncul **Lab selesai**.

**Berhenti di tengah, atau laptop restart?** Jalankan lagi baris kedua. Script melanjutkan dari fase terakhir. Jika ada
yang harus diperbaiki, caranya ditampilkan di layar.

## Setelah lab jadi

Buka <http://10.10.10.100> di browser laptop: halaman VM-APP-01 harus tampil. Login di semua VM Windows memakai
`VDC\Administrator` dan password lab.

| Untuk | Jalankan di PowerShell (Admin) |
|---|---|
| Menyalakan lab, atau memulihkannya setelah uji | `powershell -ExecutionPolicy Bypass -File C:\ISO\Build-Lab.ps1` |
| Memeriksa Hyper-V Replica | perintah yang sama, ditambah `-Check` |
| Menjalankan keempat uji otomatis | perintah yang sama, ditambah `-Test 1,2,3,4` |
| Menghapus lab (**tidak bisa dibatalkan**) | perintah yang sama, ditambah `-Remove` |

## Mematikan dan menyalakan lab

**Mematikan**

1. Di HV-NODE-01: Failover Cluster Manager > klik kanan **CLU-SITEA** > *More Actions* > *Shut Down Cluster*.
2. Di Hyper-V Manager laptop, *Shut Down*: HV-NODE-01, HV-NODE-02, HV-DRC-01, SCVMM-01.
3. Setelah semuanya mati: DC-01, DC-02, lalu RTR-01.

**Menyalakan:** jalankan `Build-Lab.ps1` lagi. Semua VM dinyalakan dalam urutan yang benar.

## Memakai drive lain

Lab disimpan di `C:\HyperV-Lab`. Untuk drive lain, tambahkan `-LabPath D:\HyperV-Lab` saat pertama kali. Folder unduhan
juga boleh di mana saja: ganti `C:\ISO` di kedua baris.
