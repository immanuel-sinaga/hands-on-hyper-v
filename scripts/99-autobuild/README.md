# Uji cepat: bangun lab otomatis

> **Alat uji, bukan jalur tutorial.** Video dan langkah di README utama membangun lab secara manual,
> tahap demi tahap. Folder ini hanya untuk menguji cepat apakah lab berjalan di laptop Anda.
> Bedanya dengan jalur tutorial:
> - SCVMM (SQL + VMM) **tidak** diinstal; SCVMM-01 hanya join domain.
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
