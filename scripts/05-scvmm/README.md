# SCVMM-01: catatan instalasi

Urutan di SCVMM-01 (Site B, 10.20.20.40):

1. `00-Set-LabIP.ps1 -NewName SCVMM-01` → restart → `04-Join-Domain.ps1` (dari `scripts/01-active-directory`), lalu jadikan akun layanan
   VMM admin lokal di SCVMM-01 (PowerShell sebagai VDC\Administrator):
   `Add-LocalGroupMember -SID S-1-5-32-544 -Member 'VDC\svc-vmm'` (SID = grup Administrators, bahasa apa pun)
2. Instal **Windows ADK** (Deployment Tools + Windows PE add-on) untuk Windows 11 / Windows Server 2025.
3. Instal **SQL Server 2022** (instance default), lalu jalankan `01-SQL-MaxMemory.ps1`:
   - laptop 32 GB → 2048 MB
   - laptop 64 GB → 4096 MB
4. Instal **SCVMM 2025** (System Center 2025 Evaluation, 180 hari). SCVMM 2022 tidak mendukung
   host/server Windows Server 2025, jadi jangan dipakai dengan lab ini:
   - Service account: `VDC\svc-vmm`.
   - Distributed Key Management: `CN=VMMDKM,DC=vdc,DC=lab` (sudah dibuat oleh `02-DC01-Sites-And-Accounts.ps1`).
   - Jika RAM VM 8 GB, peringatan prasyarat kuning "16 GB RAM" boleh dilewati.
5. Di konsol SCVMM: buat Run As account **`RA-vmm-host`** dengan akun **`VDC\svc-vmmhost`**
   (Settings → Security → Run As Accounts), lalu tambahkan **CLU-SITEA** (host group Site-A) dan
   **HV-DRC-01** (host group Site-B) dengan Run As account itu.
   - **Jangan** memakai `VDC\svc-vmm` untuk host: VMM menolak akun layanannya sendiri
     ("The specified user account cannot be the same as the VMM service account", Error ID 10421).
     `svc-vmmhost` dibuat oleh `02-DC01-Sites-And-Accounts.ps1` dan dijadikan admin lokal di ketiga host
     oleh `05-HyperVHost-PostJoin.ps1`.
6. Jika SCVMM memberi peringatan *overcommit* pada node 3 GB, turunkan **Host Memory Reserve**
   di properti Host Group.

## Penting: MPIO sebelum menambahkan cluster

Saat host ditambahkan, VMM menulis daftar perangkat MPIO di host (`MPIOSupportedDeviceList` dan
`DsmSupportedDeviceList`) untuk storage array yang didukungnya, lalu meng-*claim* disk. Menurut dokumentasi
Microsoft itu butuh restart dan bisa mengganggu workload yang sedang berjalan; pencegahannya adalah mengisi
daftar itu **sebelum** host ditambahkan ke VMM
([MPIO tracking in VMM](https://learn.microsoft.com/system-center/vmm/hyper-v-mpio)).

Di lab ini (iSCSI + MPIO, VM-APP-01 di CSV) tanpa pencegahan itu, jalur iSCSI kedua node diputus-sambung saat agen
VMM terpasang, CSV masuk *paused* (`STATUS_DEVICE_BUSY`) dan VM-APP-01 `PausedCritical` (uji 16-12-2026).

Karena itu `02-storage/02-Node-iSCSI-Initiator.ps1` (dan fase 6 `Build-Lab.ps1`) mengisi daftar yang sama
**sebelum disk iSCSI dihubungkan**, saat belum ada yang bisa terganggu. Cek di node (harus memuat NETAPP, EMC, HP,
DGC, 3PARdata, EQLOGIC_, IBM):

```powershell
Get-MSDSMSupportedHW | Format-Table VendorId, ProductId
```

## Otomatis (uji cepat)

`scripts/99-autobuild/Build-Lab.ps1` menjalankan semua langkah di atas (fase 8-10) sebagai bagian dari
pembangunan lab, dengan CLU-SITEA ditambahkan ke VMM sebelum VM-APP-01 dibuat.

Tips video: lewati progress bar instalasi; fokus pada tampilan *single pane of glass* di konsol.
