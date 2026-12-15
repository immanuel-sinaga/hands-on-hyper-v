# Uji cepat: bangun lab otomatis

`Build-Lab.ps1` membangun seluruh lab dari laptop lewat PowerShell Direct, untuk menguji apakah semuanya
berjalan sebelum merekam. SCVMM (SQL + VMM) **tidak** diinstal; SCVMM-01 hanya join domain.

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
- Hapus seluruh lab: `.\Remove-Lab.ps1` (minta konfirmasi `HAPUS`; `-KeepGolden` menyimpan Golden Image, `-RestoreNATNetwork` membuat lagi NAT lama 192.168.10.0/24).
