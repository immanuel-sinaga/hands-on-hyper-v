# Uji Chaos: "Apakah benar-benar bekerja?"

Keempat uji ini adalah klimaks video. Jalankan berurutan, dan lakukan gladi resik dulu sebelum merekam.

**Gladi otomatis:** `scripts/08-chaos-tests/Run-ChaosTests.ps1` menjalankan Uji 1-4 dari laptop dan
menilai sendiri LULUS/GAGAL. Secara default Uji 4 dibatalkan (`Stop-VMFailover`) dan Site A dipulihkan,
sehingga lab bisa dipakai lagi untuk rekaman. `-Commit` mengunci failover (tidak bisa dibatalkan).

| # | Uji | Dijalankan di | Pantau dari | Hasil yang diharapkan |
|---|---|---|---|---|
| 1 | SET Teaming HA | Laptop: `Test1-SET-Teaming.ps1` | DC-01: `ping -t 10.10.10.21` | Koneksi tetap hidup lewat Uplink-2. 0–2 ping bisa hilang saat link-state terdeteksi (gladi: 0 dari 50). |
| 2 | Live Migration | HV-NODE-01/02: `Test2-Live-Migration.ps1` | DC-01: `ping -t 10.10.10.100` + browser | VM-APP-01 pindah node tanpa downtime yang terasa: 0–1 ping bisa hilang saat VM dijeda sesaat di akhir migrasi. |
| 3 | Node Hard Crash | Laptop: `Test3-Node-Hard-Crash.ps1 -OwnerNode HV-NODE-02` (pemilik VM setelah Uji 2; cek dulu dengan `Get-ClusterGroup VM-APP-01`) | Failover Cluster Manager / SCVMM | Heartbeat hilang → VM-APP-01 **Unmonitored**, cluster menunggu `ResiliencyDefaultPeriod` (default 240 detik) → VM **restart** otomatis di node lain (ping putus selama deteksi + tunggu + boot; gladi: ±4,5 menit sampai web kembali). |
| 4 | Site A Disaster | Laptop: `-Step Isolate` (putus link + matikan DC-01, HV-NODE-01/02), lalu HV-DRC-01: `-Step Failover`, kemudian `-Step Commit` | SCVMM-01 / DC-02: `ping 10.20.20.100` | Site A padam, Site B tetap hidup, VM-APP-01 boot di HV-DRC-01 dengan IP 10.20.20.100. |

> **Urutan penting:** Uji 2 memindahkan VM-APP-01 ke HV-NODE-02. Di Uji 3, matikan node yang
> SEDANG menjalankan VM (biasanya HV-NODE-02). Jika node yang salah dimatikan, cluster tidak perlu
> melakukan failover dan uji terlihat "tidak terjadi apa-apa".

> **Sebelum Uji 4:** nyalakan kembali node yang dimatikan di Uji 3 (`Start-VM -Name HV-NODE-02` di laptop)
> dan tunggu sampai statusnya **Up** di Failover Cluster Manager. Lalu cek replikasi di node pemilik VM:
> `Get-VMReplication -VMName VM-APP-01` harus menunjukkan **Health = Normal**. Jika Warning/Critical
> (misalnya perlu resinkronisasi setelah crash), jalankan `Resume-VMReplication -VMName VM-APP-01 -Resynchronize`
> dan tunggu sampai Normal. Tanpa ini, replika di HV-DRC-01 bisa tertinggal dan Uji 4 gagal atau memakai data lama.

> **Tips jendela PowerShell:** jangan klik di dalam jendela konsol saat skrip berjalan. Jika *QuickEdit Mode*
> aktif, klik memulai seleksi (judul jendela menjadi "Select ...") dan skrip berhenti sampai Anda menekan Esc.
> Matikan lewat klik kanan judul jendela → Properties → Options → hapus centang QuickEdit Mode.

## Kenapa hasilnya berbeda (bahan penjelasan)

- **Uji 2 vs Uji 3:** Live Migration menyalin isi memori VM saat VM berjalan; hanya di langkah akhir VM
  dijeda sesaat (blackout) untuk menyalin sisa memori, sehingga koneksi TCP bertahan dan paling banyak
  satu ping hilang.
  Hard crash tidak memberi waktu menyalin apa pun: cluster hanya bisa menyalakan ulang VM di node lain.
  RPO tetap nol (disk ada di CSV bersama), tetapi RTO = deteksi heartbeat + masa tunggu resiliensi + waktu boot VM.
- **Kenapa Uji 3 ±4,5 menit:** sejak Windows Server 2016 (*VM Compute Resiliency*), node yang hilang
  ditandai *Isolated* dan VM-nya *Unmonitored*. Cluster menunggu `ResiliencyDefaultPeriod` (default 240 detik)
  kalau-kalau node itu hanya putus sesaat, baru memindahkan VM. 240 detik + boot Alpine ≈ 4,5 menit.
  Saat gladi, pastikan status *Unmonitored* memang terlihat di Failover Cluster Manager. Cek nilainya:
  `(Get-Cluster).ResiliencyDefaultPeriod` dan `(Get-ClusterGroup VM-APP-01).ResiliencyPeriod` (-1 = ikut nilai cluster).
  Nilainya bisa diturunkan (mis. `(Get-ClusterGroup VM-APP-01).ResiliencyPeriod = 60`), tetapi angka gladi
  ±4,5 menit tidak berlaku lagi, dan di produksi masa tunggu ini sengaja ada untuk menahan failover akibat
  gangguan jaringan sesaat. Jika diubah, sebutkan di video.
- **Uji 3 vs Uji 4:** Uji 4 bisa lebih cepat (gladi: VM terjangkau 48 detik setelah failover) karena
  Unplanned Failover dijalankan manual dan langsung, tanpa masa tunggu resiliensi.
- **Uji 4:** Hyper-V Replica asinkron (interval 30 detik), jadi data yang belum terkirim bisa hilang (RPO > 0).
  Sebagai gantinya, tidak butuh storage bersama dan bisa lintas situs.
- **Split-brain (Uji 3):** dengan 2 node, cluster butuh suara ketiga (Disk Witness 1 GB) agar node
  yang tersisa tetap memegang mayoritas dan berhak menjalankan VM.

## Gladi resik wajib

- **Uji 4 / IP failover:** pastikan `hv_set_ifconfig` di VM-APP-01 benar-benar mengubah IP.
  Jalankan dari laptop: `scripts/08-chaos-tests/Test0-TestFailover.ps1`. Skrip membuat *Test Failover*
  di HV-DRC-01 (VM uji sementara, replikasi tidak terganggu), menyambungkan NIC VM uji ke SET-vSwitch,
  menunggu IP yang dilaporkan VM uji, lalu menghapus VM uji. LULUS jika IP berisi 10.20.20.100.
  Jika GAGAL, VM uji dibiarkan menyala: cek `/var/log/hv_set_ifconfig.log` di konsolnya, lalu
  `Stop-VMFailover -VMName VM-APP-01` di HV-DRC-01. Siapkan pengalihan IP manual sebagai cadangan.
- **RAM node 3 GB:** cek RAM bebas di node dengan PerfMon counter
  `Hyper-V Dynamic Memory Balancer\Available Memory`, bukan Task Manager.

## Pemulihan setelah uji

```powershell
# Laptop: sambungkan kembali Site A dan nyalakan node yang dimatikan
Connect-VMNetworkAdapter -VMName RTR-01 -Name SiteA -SwitchName vSW-SiteA
Start-VM -Name DC-01, HV-NODE-01, HV-NODE-02
```

Setelah Site A menyala lagi, replikasi biasanya **tidak langsung sehat**. Di gladi, status di node pemilik
VM-APP-01 menjadi `Error`/`WaitingForStartResynchronize` (Health `Critical`), lalu perlu dilanjutkan dan
diresinkronisasi sebelum kembali `Replicating`/`Normal`:

```powershell
# Di node pemilik VM-APP-01 (cek: Get-ClusterGroup VM-APP-01)
Get-VMReplication -VMName VM-APP-01                       # lihat State dan Health
Resume-VMReplication -VMName VM-APP-01                    # jika State = Error atau Suspended
Resume-VMReplication -VMName VM-APP-01 -Resynchronize     # jika State = WaitingForStartResynchronize
# Jika State = Resynchronizing: cukup tunggu. Ulangi Get-VMReplication sampai Replicating / Normal.
```

Hal yang sama terjadi setelah Uji 3 (node crash): cek dan pulihkan replikasi dengan cara di atas sebelum Uji 4.

Setelah Unplanned Failover, VM-APP-01 berjalan di HV-DRC-01. Saat Site A menyala lagi, cluster bisa
ikut menyalakan VM-APP-01 lama di Site A; matikan dulu salinan itu (`Stop-ClusterGroup VM-APP-01`)
sebelum memulihkan. Untuk kembali ke Site A, gunakan *Reverse Replication* lalu *Planned Failover*
(di luar cakupan video). Cluster sudah disiapkan sebagai Replica Server lewat broker, jadi di wizard
Reverse Replication (Hyper-V Manager di HV-DRC-01) isi Replica server `CLU-SITEA-RB.vdc.lab`, port 80, Kerberos.

> **Catatan IP saat failback:** `hv_set_ifconfig` menulis 10.20.20.100 secara permanen ke
> `/etc/network/interfaces` di VM-APP-01. Saat kembali ke Site A, VM tidak otomatis memakai 10.10.10.100 lagi.
> Atur Failover TCP/IP 10.10.10.100 (gateway 10.10.10.1, DNS 10.10.10.10) pada VM replika di sisi cluster
> setelah Reverse Replication, atau ubah IP-nya manual di konsol VM.
