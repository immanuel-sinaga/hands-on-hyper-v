# Uji cepat: bangun lab otomatis

> **Alat uji, bukan jalur tutorial.** Video dan langkah di README utama membangun lab secara manual,
> tahap demi tahap. Folder ini hanya untuk menguji cepat apakah lab berjalan di laptop Anda.
> Bedanya dengan jalur tutorial:
> - `Build-Lab.ps1` **tidak** memasang SCVMM (SQL + VMM); SCVMM-01 hanya join domain. Uji SCVMM: `Install-SCVMM.ps1`.
> - Laptop diberi IP 10.10.10.254 dan NAT sementara agar VM-APP-01 bisa mengunduh paket.
> - RTR-01 berjalan langsung dari ISO (tidak diinstal ke disk).
> - Password lab tersimpan sebagai teks biasa di `C:\Windows\Panther\unattend.xml` di setiap VM Windows.
>   Pakai password khusus lab, jangan password asli.

`Build-Lab.ps1` membangun seluruh lab dari laptop lewat PowerShell Direct.

```powershell
# PowerShell sebagai Administrator, di laptop
cd <repo>\scripts\99-autobuild
Set-ExecutionPolicy -Scope Process Bypass -Force
.\Build-Lab.ps1 -WindowsIsoPath C:\ISO\WS2025.iso -AlpineIsoPath C:\ISO\alpine-virt-x86_64.iso
```

- Satu password dipakai untuk semua akun lab. Diminta di awal.
- Dua kali skrip berhenti dan menampilkan 3 baris untuk diketik di konsol Alpine (RTR-01, VM-APP-01).
- Gagal di tengah? Perbaiki, lalu ulangi dengan `-StartPhase <n>` (nomor fase tercetak di layar).
- Sementara: laptop mendapat IP 10.10.10.254 + NAT agar VM-APP-01 bisa mengunduh paket. NAT dihapus di fase 10.
- Folder VM default `C:\HyperV-Lab` (ubah dengan `-LabPath`).
- Hapus seluruh lab: `.\Remove-Lab.ps1` (minta konfirmasi `HAPUS`; `-KeepGolden` menyimpan Golden Image).
- Uji chaos otomatis: `..\08-chaos-tests\Run-ChaosTests.ps1` (Uji 4 dibatalkan + dipulihkan secara default).
- Uji SCVMM (opsional, setelah Build-Lab): lihat bagian di bawah.

## Uji SCVMM: `Install-SCVMM.ps1`

```powershell
.\Install-SCVMM.ps1                 # semua fase
.\Install-SCVMM.ps1 -StartPhase 6   # lanjut dari fase tertentu (setiap fase aman diulang)
```

Memasang ADK + WinPE, SQL Server 2022 dan SCVMM 2025 di SCVMM-01, lalu menambahkan CLU-SITEA dan HV-DRC-01
ke VMM dan memeriksa hasilnya (LULUS/GAGAL). Installer diambil dari `-MediaPath`
(default `%USERPROFILE%\OneDrive\Documents\Hands-on Hyper-V`: `SQLServer2022-x64-ENU.iso`, `SCVMM_2025.zip`,
`adksetup.exe`, `adkwinpesetup.exe`) dan dibawa ke SCVMM-01 lewat disk media VHDX, karena VM lab tidak punya
internet. Layout offline ADK/WinPE dibuat di laptop (fase 1, **butuh internet**, beberapa GB, tanpa progress)
dan disimpan di `C:\HyperV-Media` (tidak dihapus oleh `Remove-Lab.ps1`).

Yang dipelajari dari uji 16-12-2026 (sudah ditangani skrip):
- Host dikelola dengan Run As `RA-vmm-host` = `VDC\svc-vmmhost`, bukan `VDC\svc-vmm`
  (VMM menolak akun layanannya sendiri, Error ID 10421).
- Saat cluster ditambahkan, VMM menulis daftar perangkat MPIO di node; di lab ini itu memutus-sambung jalur
  iSCSI dan CSV/VM-APP-01 macet. Build-Lab kini mengisi daftar itu sebelum iSCSI terhubung; fase 6 memeriksa
  (dan untuk lab lama: mengisi satu node per satu dengan drain + restart) sebelum menambahkan cluster.
  Detail: `scripts/05-scvmm/README.md`.
- Catatan cluster setengah jadi di VMM (node tertahan `Adding`) dihapus dari VMM lalu cluster ditambahkan ulang.
- Status VM `UnsupportedCluster` yang tertinggal: fase 7 me-refresh VM dulu.

## Pemulihan storage Site A: `Repair-SiteAStorage.ps1`

Jika CSV `Unavailable`/paused, error NTFS 140 terus muncul, atau VM-APP-01 `PausedCritical`:

```powershell
.\Repair-SiteAStorage.ps1                # simpan cluster log, restart node yang bermasalah, cek VM/web, replikasi
.\Repair-SiteAStorage.ps1 -StartStep 4   # tanpa log dan restart: VM, scan volume, replikasi
```

Bukti (cluster log + System log) disimpan di `C:\HyperV-Media\ClusterLogs-<waktu>`. VM-APP-01 dimatikan paksa
saat node pemiliknya di-restart (sudah beku sebelumnya).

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
