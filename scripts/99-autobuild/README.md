# Uji cepat: bangun lab otomatis

> **Alat uji, bukan jalur tutorial.** Video dan langkah di README utama membangun lab secara manual,
> tahap demi tahap. Folder ini hanya untuk menguji cepat apakah lab berjalan di laptop Anda.
> Bedanya dengan jalur tutorial:
> - SCVMM ditambahkan **sebelum** VM-APP-01 dibuat (di jalur tutorial: sesudahnya). Microsoft menyebut menambah host
>   sebelum ada workload sebagai cara paling aman (lihat `scripts/05-scvmm/README.md`, bagian MPIO).
> - Laptop diberi IP 10.10.10.254 dan NAT sementara agar VM-APP-01 bisa mengunduh paket.
> - RTR-01 diinstal ke disk tanpa tanya-jawab (`rtr-01-install.sh`, hasilnya sama dengan
>   `scripts/07-alpine/rtr-01-setup.sh`) dan diberi rute default ke laptop selama build, untuk NAT sementara.
> - Password lab tersimpan sebagai teks biasa di `C:\Windows\Panther\unattend.xml` di setiap VM Windows.
>   Pakai password khusus lab, jangan password asli.

`Build-Lab.ps1` membangun seluruh lab dari laptop lewat PowerShell Direct, termasuk SCVMM.

```powershell
# PowerShell sebagai Administrator, di laptop
cd <repo>\scripts\99-autobuild
Set-ExecutionPolicy -Scope Process Bypass -Force
.\Build-Lab.ps1 -WindowsIsoPath C:\ISO\WS2025.iso -AlpineIsoPath C:\ISO\alpine-virt-x86_64.iso `
    -SqlIsoPath C:\ISO\SQLServer2022-x64-ENU.iso -VmmMediaPath C:\ISO\SCVMM_2025.zip `
    -AdkSetupPath C:\ISO\adksetup.exe -AdkWinPESetupPath C:\ISO\adkwinpesetup.exe
```

| Fase | Isi |
|---|---|
| 1 | Golden Image dari ISO, switch, 7 VM, unattend.xml |
| 2 | NAT sementara + server file kecil, RTR-01 diinstal ke disk (ketik 3 baris) |
| 3-4 | DC-01 (forest vdc.lab), sites, akun `svc-vmm` + `svc-vmmhost`, VMMDKM, DC-02 |
| 5 | Host Hyper-V (role, SET, join domain), SCVMM-01 join domain |
| 6 | iSCSI Target + initiator; daftar MPIO untuk VMM diisi **sebelum** disk terhubung |
| 7 | Cluster CLU-SITEA + witness + CSV |
| 8 | SCVMM-01: media (disiapkan di laptop), ADK + WinPE, SQL Server 2022 + max memory |
| 9 | SCVMM 2025 (akun layanan `VDC\svc-vmm`, DKM `CN=VMMDKM,DC=vdc,DC=lab`) |
| 10 | CLU-SITEA + HV-DRC-01 ke VMM dengan Run As `RA-vmm-host` (`VDC\svc-vmmhost`) |
| 11 | VM-APP-01 di cluster (ketik 3 baris di konsolnya) |
| 12 | Hyper-V Replica + IP failover; CLU-SITEA-RB juga Replica Server (arah balik untuk failback) |
| 13 | Hapus NAT sementara, verifikasi cluster + VMM (LULUS/GAGAL), ringkasan |

- Satu password dipakai untuk semua akun lab. Diminta di awal. Jangan memakai tanda kutip ganda (`"`).
- Dua kali skrip berhenti dan menampilkan 3 baris untuk diketik di konsol Alpine (RTR-01, VM-APP-01).
- Gagal di tengah? Perbaiki, lalu ulangi dengan `-StartPhase <n>` (nomor fase tercetak di layar).
- Tanpa SCVMM: tambahkan `-SkipSCVMM` (fase 8-10 dilewati, parameter media tidak perlu).
- Sementara: laptop mendapat IP 10.10.10.254 + NAT agar VM-APP-01 bisa mengunduh paket. NAT dihapus di fase 13.
- Folder VM default `C:\HyperV-Lab` (ubah dengan `-LabPath`).
- Hapus seluruh lab: `.\Remove-Lab.ps1` (minta konfirmasi `HAPUS`; `-KeepGolden` menyimpan Golden Image).
- Uji chaos otomatis: `..\08-chaos-tests\Run-ChaosTests.ps1` (Uji 4 dibatalkan + dipulihkan secara default).

## Media SCVMM

| Parameter | Isi |
|---|---|
| `-SqlIsoPath` | ISO SQL Server 2022 (Evaluation) |
| `-VmmMediaPath` | SCVMM 2025: folder hasil ekstrak, atau `.zip`-nya; harus berisi `setup.exe` + `amd64\Setup\VMServer.ini` |
| `-AdkSetupPath` | `adksetup.exe` (ADK untuk Windows 11 / Server 2025, versi 10.1.26100 atau lebih baru) |
| `-AdkWinPESetupPath` | `adkwinpesetup.exe` (WinPE add-on, versi sama dengan ADK) |

- Media diperiksa di awal, sebelum lab dibangun.
- VM lab tidak punya internet, jadi di fase 8 laptop mengunduh layout offline ADK + WinPE (**butuh internet di
  laptop**; ukurannya tidak diumumkan Microsoft, jumlah yang sudah diunduh ditampilkan tiap 30 detik). Semua
  installer lalu dibawa ke SCVMM-01 dalam satu disk VHDX yang dilepas lagi setelah VMM terpasang.
- Hasil unduhan/ekstrak disimpan **di folder yang sama dengan installernya**: `ADK-offline\` di samping
  `adksetup.exe`, `WinPE-offline\` di samping `adkwinpesetup.exe`, dan `.zip` VMM diekstrak ke folder bernama
  sama dengan zip-nya (misalnya `SCVMM_2025\`, sama seperti hasil "Extract All" Windows). Isi `-CachePath`
  untuk menaruh ketiganya di folder lain. `Remove-Lab.ps1` tidak menghapusnya.
- Yang sudah ada dipakai lagi tanpa diunduh/diekstrak ulang, setelah diperiksa lengkap:
  - Layout ADK/WinPE: setiap `.msi` di `Installers\` harus bisa dibuka dan setiap `.cab` yang dirujuknya harus
    ada dan tidak kosong; versinya harus sama dengan installer. Microsoft tidak mendokumentasikan apakah
    `/layout` melewati file yang sudah ada, jadi skrip memeriksanya sendiri.
  - Media VMM: folder harus berisi `setup.exe` + `amd64\Setup\VMServer.ini`.
  - Unduhan/ekstrak skrip ini yang terputus diulang dari awal. Folder yang tidak lengkap dan **bukan** buatan
    skrip ini tidak dihapus: skrip berhenti dan meminta Anda memindahkan/menghapusnya.
- Jika folder itu berada di OneDrive, skrip memberi peringatan: beberapa GB akan ikut disinkronkan.

## Jika laptop sudah punya NAT

Windows hanya mendukung satu NAT jenis ini (`New-NetNat`), jadi `Build-Lab.ps1` berhenti jika sudah ada NAT lain
(misalnya dari Docker, WSL, atau lab sebelumnya). Menghapusnya bisa memutus internet VM lain yang memakainya.
Jika Anda tetap menghapusnya, **catat dulu nama dan rentangnya**:

```powershell
Get-NetNat | Format-List Name, InternalIPInterfaceAddressPrefix
Get-NetNatStaticMapping -ErrorAction SilentlyContinue   # port forward, jika ada
Remove-NetNat -Name '<nama>'
```

Setelah lab dihapus (`Remove-Lab.ps1`), buat lagi:

```powershell
New-NetNat -Name '<nama>' -InternalIPInterfaceAddressPrefix '<rentang>'
# ulangi Add-NetNatStaticMapping untuk setiap port forward yang tadi dicatat
```
