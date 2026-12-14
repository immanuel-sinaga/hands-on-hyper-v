# Uji Chaos: "Apakah benar-benar bekerja?"

Keempat uji ini adalah klimaks video. Jalankan berurutan, dan lakukan gladi resik dulu sebelum merekam.

| # | Uji | Dijalankan di | Pantau dari | Hasil yang diharapkan |
|---|---|---|---|---|
| 1 | SET Teaming HA | Laptop: `Test1-SET-Teaming.ps1` | DC-01: `ping -t 10.10.10.21` | Koneksi tetap hidup lewat Uplink-2. Wajar 1–2 ping hilang saat link-state terdeteksi. |
| 2 | Live Migration | HV-NODE-01/02: `Test2-Live-Migration.ps1` | DC-01: `ping -t 10.10.10.100` + browser | VM-APP-01 pindah node tanpa downtime yang terasa: 0–1 ping bisa hilang saat VM dijeda sesaat di akhir migrasi. |
| 3 | Node Hard Crash | Laptop: `Test3-Node-Hard-Crash.ps1 -OwnerNode HV-NODE-02` (pemilik VM setelah Uji 2; cek dulu dengan `Get-ClusterGroup VM-APP-01`) | Failover Cluster Manager / SCVMM | Heartbeat hilang → VM-APP-01 **restart** otomatis di node lain (ping putus selama boot). |
| 4 | Site A Disaster | Laptop: `-Step Isolate` (putus link + matikan DC-01, HV-NODE-01/02), lalu HV-DRC-01: `-Step Failover`, kemudian `-Step Commit` | SCVMM-01 / DC-02: `ping 10.20.20.100` | Site A padam, Site B tetap hidup, VM-APP-01 boot di HV-DRC-01 dengan IP 10.20.20.100. |

> **Urutan penting:** Uji 2 memindahkan VM-APP-01 ke HV-NODE-02. Di Uji 3, matikan node yang
> SEDANG menjalankan VM (biasanya HV-NODE-02). Jika node yang salah dimatikan, cluster tidak perlu
> melakukan failover dan uji terlihat "tidak terjadi apa-apa".

> **Sebelum Uji 4:** nyalakan kembali node yang dimatikan di Uji 3 (`Start-VM -Name HV-NODE-02` di laptop)
> dan tunggu sampai statusnya **Up** di Failover Cluster Manager. Lalu cek replikasi di node pemilik VM:
> `Get-VMReplication -VMName VM-APP-01` harus menunjukkan **Health = Normal**. Jika Warning/Critical
> (misalnya perlu resinkronisasi setelah crash), jalankan `Resume-VMReplication -VMName VM-APP-01 -Resynchronize`
> dan tunggu sampai Normal. Tanpa ini, replika di HV-DRC-01 bisa tertinggal dan Uji 4 gagal atau memakai data lama.

## Kenapa hasilnya berbeda (bahan penjelasan)

- **Uji 2 vs Uji 3:** Live Migration menyalin isi memori VM saat VM berjalan; hanya di langkah akhir VM
  dijeda sesaat (blackout) untuk menyalin sisa memori, sehingga koneksi TCP bertahan dan paling banyak
  satu ping hilang.
  Hard crash tidak memberi waktu menyalin apa pun: cluster hanya bisa menyalakan ulang VM di node lain.
  RPO tetap nol (disk ada di CSV bersama), tetapi RTO = waktu boot VM.
- **Uji 4:** Hyper-V Replica asinkron (interval 30 detik), jadi data yang belum terkirim bisa hilang (RPO > 0).
  Sebagai gantinya, tidak butuh storage bersama dan bisa lintas situs.
- **Split-brain (Uji 3):** dengan 2 node, cluster butuh suara ketiga (Disk Witness 1 GB) agar node
  yang tersisa tetap memegang mayoritas dan berhak menjalankan VM.

## Gladi resik wajib

- **Uji 4 / IP failover:** pastikan `hv_set_ifconfig` di VM-APP-01 benar-benar mengubah IP.
  Cara aman: *Test Failover* di HV-DRC-01 (membuat salinan VM sementara tanpa mengganggu replikasi):
  `Start-VMFailover -VMName VM-APP-01 -AsTest` lalu nyalakan VM "VM-APP-01 - Test",
  cek `/var/log/hv_set_ifconfig.log`, kemudian `Stop-VMFailover -VMName VM-APP-01`.
  Jika gagal, siapkan pengalihan IP manual di konsol (rencana cadangan di blueprint).
- **RAM node 3 GB:** cek RAM bebas di node dengan PerfMon counter
  `Hyper-V Dynamic Memory Balancer\Available Memory`, bukan Task Manager.

## Pemulihan setelah uji

```powershell
# Laptop: sambungkan kembali Site A dan nyalakan node yang dimatikan
Connect-VMNetworkAdapter -VMName RTR-01 -Name SiteA -SwitchName vSW-SiteA
Start-VM -Name DC-01, HV-NODE-01, HV-NODE-02
```

Setelah Unplanned Failover, VM-APP-01 berjalan di HV-DRC-01. Saat Site A menyala lagi, cluster bisa
ikut menyalakan VM-APP-01 lama di Site A; matikan dulu salinan itu (`Stop-ClusterGroup VM-APP-01`)
sebelum memulihkan. Untuk kembali ke Site A, gunakan *Reverse Replication* lalu *Planned Failover*
(di luar cakupan video).
