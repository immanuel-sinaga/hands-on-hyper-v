# SCVMM-01: catatan instalasi

Urutan di SCVMM-01 (Site B, 10.20.20.40):

1. `00-Set-LabIP.ps1` → `04-Join-Domain.ps1` (dari `scripts/01-active-directory`), lalu jadikan akun layanan
   VMM admin lokal di SCVMM-01 (PowerShell sebagai VDC\Administrator):
   `Add-LocalGroupMember -Group Administrators -Member 'VDC\svc-vmm'`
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
`DsmSupportedDeviceList`) lalu meng-*claim* disk; menurut dokumentasi Microsoft perubahan ini butuh restart
dan bisa mengganggu workload yang sedang berjalan
([MPIO tracking in VMM](https://learn.microsoft.com/system-center/vmm/hyper-v-mpio)).

Di lab ini (iSCSI + MPIO, VM-APP-01 di CSV) itu terjadi pada uji 16-12-2026: tepat saat agen VMM terpasang,
jalur iSCSI kedua node diputus-sambung ("Path ... was removed ... due to a PnP event"), CSV masuk
*paused* (`STATUS_DEVICE_BUSY`), witness disk gagal ditulis, VM-APP-01 `PausedCritical`, replikasi error.
Baru pulih setelah kedua node di-restart.

Pencegahan: daftar MPIO yang sama diisi **sebelum** disk iSCSI dihubungkan.
`02-storage/02-Node-iSCSI-Initiator.ps1` (jalur manual) dan `99-autobuild/Build-Lab.ps1` sudah melakukannya.
Untuk lab lama yang belum punya daftar itu, `99-autobuild/Install-SCVMM.ps1` (fase 6) mengisinya satu node
per satu (drain, pindahkan CSV + quorum, isi, restart) sebelum cluster ditambahkan.

Cek di node (harus memuat NETAPP, EMC, HP, DGC, 3PARdata, EQLOGIC_, IBM):

```powershell
Get-MSDSMSupportedHW | Format-Table VendorId, ProductId
```

## Status VM "Unsupported Cluster Configuration"

Setelah node di-restart atau VM pindah, VMM bisa menyimpan status lama. Jika jaringan sudah benar
(switch `SET-vSwitch` *highly available* di kedua node), refresh VM-nya:
klik kanan VM → **Refresh**, atau `Read-SCVirtualMachine -VM (Get-SCVirtualMachine VM-APP-01)`.

## Otomatis (uji cepat)

`scripts/99-autobuild/Install-SCVMM.ps1` menjalankan semua langkah di atas dari laptop. Jika storage
Site A tetap macet, `scripts/99-autobuild/Repair-SiteAStorage.ps1` memulihkannya.

Tips video: lewati progress bar instalasi; fokus pada tampilan *single pane of glass* di konsol.
