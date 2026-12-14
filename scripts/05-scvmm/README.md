# SCVMM-01: catatan instalasi

Urutan di SCVMM-01 (Site B, 10.20.20.40):

1. `00-Set-LabIP.ps1` → `04-Join-Domain.ps1` (dari `scripts/01-active-directory`).
2. Instal **Windows ADK** (Deployment Tools + Windows PE add-on) versi Windows Server 2025.
3. Instal **SQL Server 2022** (instance default), lalu jalankan `01-SQL-MaxMemory.ps1`:
   - laptop 32 GB → 2048 MB
   - laptop 64 GB → 4096 MB
4. Instal **SCVMM 2025** (System Center 2025 Evaluation, 180 hari). SCVMM 2022 tidak mendukung
   host/server Windows Server 2025, jadi jangan dipakai dengan lab ini:
   - Service account: `VDC\svc-vmm`.
   - Distributed Key Management: `CN=VMMDKM,DC=vdc,DC=lab` (sudah dibuat oleh `02-DC01-Sites-And-Accounts.ps1`).
   - Jika RAM VM 8 GB, peringatan prasyarat kuning "16 GB RAM" boleh dilewati.
5. Di konsol SCVMM: tambahkan **CLU-SITEA** dan **HV-DRC-01** ke Host Group, dengan Run As account `VDC\svc-vmm`.
6. Jika SCVMM memberi peringatan *overcommit* pada node 3 GB, turunkan **Host Memory Reserve**
   di properti Host Group.

Tips video: lewati progress bar instalasi; fokus pada tampilan *single pane of glass* di konsol.
