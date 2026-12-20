#!/bin/sh
# ============================================================================================
# RTR-01: router antar situs (Alpine Linux)
#
# Hasil: RTR-01 meneruskan paket antara Site A dan Site B ("jalur WAN" lab).
#   eth0 = vSW-SiteA -> 10.10.10.1/24      eth1 = vSW-SiteB -> 10.20.20.1/24
#   ip_forward=1, tanpa firewall di antara situs, tanpa gateway (RTR-01 sendiri gateway tiap situs).
#
# Cara kerja:
#   0. PEMERIKSAAN dulu, tanpa mengubah apa pun: root, Alpine sudah terinstal ke disk, eth0 dan eth1 ada,
#      dan alamat yang mungkin sudah diketik saat setup-alpine. Untuk tiap NIC:
#        - belum ada alamat statis  -> ditulis oleh skrip ini
#        - sudah ada dan sesuai     -> dipakai apa adanya
#        - sudah ada tetapi beda    -> skrip berhenti dan menjelaskan cara memperbaikinya
#      Semua masalah ditampilkan sekaligus. Skrip tidak pernah menimpa alamat yang berbeda.
#   1. /etc/network/interfaces (hanya jika ada NIC yang belum punya alamat; salinan lama disimpan
#      sebagai /etc/network/interfaces.sebelum-rtr-01-setup).
#   2. IP forwarding permanen, hostname RTR-01.
#
# Di video (Scene 2.2), alamat diketik manual saat setup-alpine:
#   "Which one do you want to initialize?" eth0 -> "Ip address for eth0?" 10.10.10.1 ->
#   netmask 255.255.255.0 -> gateway: kosongkan (none). Ulangi untuk eth1 dengan 10.20.20.1.
#   Skrip ini lalu memeriksa alamat itu dan hanya menambahkan IP forwarding + hostname.
#
# Urutan NIC: adapter "SiteA" dibuat lebih dulu oleh 00-Setup-Lab.ps1, jadi biasanya eth0.
#   Bandingkan MAC jika ragu:  Alpine: cat /sys/class/net/eth0/address
#                              laptop: Get-VMNetworkAdapter -VMName RTR-01 | Format-Table Name, MacAddress
#
# Video       : Scene 2.2 (Router RTR-01)
# Jalankan di : RTR-01 sebagai root, setelah setup-alpine menginstal Alpine ke disk (mode "sys") dan reboot
# Sebelumnya  : scripts/00-host/00-Setup-Lab.ps1 (laptop)
# Sesudahnya  : DC-01: scripts/01-active-directory/00-Set-LabIP.ps1 (atau manual seperti di video)
# Pemulihan   : salinan lama ada di /etc/network/interfaces.sebelum-rtr-01-setup (jika file ditulis ulang)
# Salinan     : 99-autobuild/rtr-01-install.sh memuat konfigurasi router yang sama (instal tanpa tanya-jawab).
#               Jika alamat/pengaturan di sini berubah, samakan di sana.
# ============================================================================================
set -u

IFACES="${IFACES:-/etc/network/interfaces}"   # bisa diganti untuk pengujian
SITE_A_IF=eth0; SITE_A_IP=10.10.10.1
SITE_B_IF=eth1; SITE_B_IP=10.20.20.1

STEP=pemeriksaan
PROBLEMS=0
CHECK_STOP=0
# Kesalahan tak terduga: tampilkan langkahnya, lalu berhenti.
on_exit() {
    rc=$?
    if [ "$rc" -ne 0 ] && [ "$CHECK_STOP" -eq 0 ]; then
        echo "[ERROR] Langkah \"$STEP\" gagal (kode $rc). Lihat pesan di atas dan README langkah 5." >&2
        echo "        Setelah penyebabnya diperbaiki, jalankan skrip ini lagi; yang sudah sesuai dilewati." >&2
    fi
}
trap on_exit EXIT
set -e

problem() {   # problem <apa> <ditemukan> <seharusnya> <perbaiki>
    PROBLEMS=$((PROBLEMS + 1))
    printf "[GAGAL] %s: ditemukan '%s', seharusnya '%s'.\n        Perbaiki: %s\n" "$1" "$2" "$3" "$4"
}

# Isi stanza "iface <nic>" di file interfaces: alamat (tanpa /prefix), prefix/netmask, gateway, mode.
iface_field() {   # iface_field <nic> <address|mask|gateway|mode>
    [ -f "$IFACES" ] || return 0
    awk -v ifc="$1" -v want="$2" '
        $1 == "iface" { cur = $2; if (cur == ifc) mode = $4; next }
        $1 == "auto" || $1 == "allow-hotplug" { next }
        cur == ifc && $1 == "address" { split($2, p, "/"); addr = p[1]; if (p[2] != "") mask = p[2] }
        cur == ifc && $1 == "netmask" { mask = $2 }
        cur == ifc && $1 == "gateway" { gw = $2 }
        END {
            if (want == "address") print addr
            else if (want == "mask") print mask
            else if (want == "gateway") print gw
            else if (want == "mode") print mode
        }' "$IFACES"
}

# Hasil per NIC: keep | write | problem
check_nic() {   # check_nic <nic> <ip-seharusnya> <ip-situs-lain>
    nic=$1; want=$2; other=$3
    addr=$(iface_field "$nic" address); mask=$(iface_field "$nic" mask)
    gw=$(iface_field "$nic" gateway);  mode=$(iface_field "$nic" mode)
    fix="setup-interfaces, pilih $nic, ketik $want, netmask 255.255.255.0, gateway kosong (none); lalu jalankan skrip ini lagi"
    if [ -z "$addr" ]; then
        echo write; return
    fi
    if [ "$addr" = "$other" ]; then
        problem "Alamat $nic" "$addr" "$want" "eth0/eth1 tertukar? Bandingkan MAC (lihat header skrip). Jika memang tertukar: $fix"
        echo problem; return
    fi
    if [ "$addr" != "$want" ]; then
        problem "Alamat $nic" "$addr" "$want" "$fix"; echo problem; return
    fi
    if [ "$mode" != "static" ]; then
        problem "Mode $nic" "$mode" "static" "$fix"; echo problem; return
    fi
    if [ "$mask" != "24" ] && [ "$mask" != "255.255.255.0" ]; then
        problem "Netmask $nic" "${mask:-(tidak ada)}" "255.255.255.0 (/24)" "$fix"; echo problem; return
    fi
    if [ -n "$gw" ]; then
        problem "Gateway $nic" "$gw" "(tidak ada; RTR-01 sendiri gateway kedua situs)" "hapus baris 'gateway $gw' di $IFACES, atau $fix"
        echo problem; return
    fi
    echo keep
}

# ================================================================= 0. PEMERIKSAAN
echo "Pemeriksaan awal..."
if [ "$(id -u)" -ne 0 ]; then
    problem "Pengguna" "$(id -un)" "root" "login sebagai root, lalu jalankan skrip ini lagi"
fi
if [ ! -f /etc/alpine-release ]; then
    problem "Sistem operasi" "bukan Alpine" "Alpine Linux" "jalankan skrip ini di RTR-01"
fi
root_fs=$(awk '$2 == "/" { print $3 }' /proc/mounts | tail -n 1)
if [ "$root_fs" = "tmpfs" ]; then
    problem "Alpine" "masih berjalan dari ISO (live)" "terinstal ke disk" \
        "jalankan setup-alpine, pilih disk sda mode sys, reboot, lalu jalankan skrip ini lagi"
fi
for nic in "$SITE_A_IF" "$SITE_B_IF"; do
    if [ ! -e "/sys/class/net/$nic" ]; then
        problem "NIC $nic" "tidak ada" "ada (adapter SiteA dan SiteB)" \
            "di laptop, cek: Get-VMNetworkAdapter -VMName RTR-01 (harus ada SiteA ke vSW-SiteA dan SiteB ke vSW-SiteB)"
    fi
done

# check_nic dijalankan di subshell; jumlah masalahnya dihitung dari baris [GAGAL] yang dicetak.
out_a=$(check_nic "$SITE_A_IF" "$SITE_A_IP" "$SITE_B_IP")
out_b=$(check_nic "$SITE_B_IF" "$SITE_B_IP" "$SITE_A_IP")
plan_a=$(printf '%s\n' "$out_a" | tail -n 1); plan_b=$(printf '%s\n' "$out_b" | tail -n 1)
printf '%s\n' "$out_a" "$out_b" | grep -v -e '^keep$' -e '^write$' -e '^problem$' || true
PROBLEMS=$((PROBLEMS + $(printf '%s\n' "$out_a" "$out_b" | grep -c '^\[GAGAL\]' || true)))

if [ "$PROBLEMS" -gt 0 ]; then
    echo
    echo "Tidak ada yang diubah. Perbaiki $PROBLEMS masalah di atas, lalu jalankan skrip ini lagi."
    CHECK_STOP=1
    exit 1
fi
echo "  Semua pemeriksaan lulus."
for nic in "$SITE_A_IF" "$SITE_B_IF"; do
    echo "  > $nic MAC $(cat "/sys/class/net/$nic/address")"
done

# ================================================================= 1. ALAMAT
STEP="alamat NIC"
echo
echo "[1/2] Alamat NIC"
if [ "$plan_a" = keep ] && [ "$plan_b" = keep ]; then
    echo "  > $SITE_A_IF $SITE_A_IP dan $SITE_B_IF $SITE_B_IP sudah ada dan sesuai, dipakai apa adanya."
else
    [ -f "$IFACES" ] && cp "$IFACES" "$IFACES.sebelum-rtr-01-setup"
    cat > "$IFACES" <<EOF
auto lo
iface lo inet loopback

# Site A (vSW-SiteA)
auto $SITE_A_IF
iface $SITE_A_IF inet static
    address $SITE_A_IP
    netmask 255.255.255.0

# Site B (vSW-SiteB)
auto $SITE_B_IF
iface $SITE_B_IF inet static
    address $SITE_B_IP
    netmask 255.255.255.0
EOF
    echo "  > $IFACES ditulis ($SITE_A_IF $SITE_A_IP, $SITE_B_IF $SITE_B_IP)."
    rc-service networking restart
fi

# ================================================================= 2. FORWARDING & HOSTNAME
STEP="IP forwarding dan hostname"
echo
echo "[2/2] IP forwarding dan hostname"
if grep -qs '^net.ipv4.ip_forward=1$' /etc/sysctl.d/90-ip-forward.conf; then
    echo "  > ip_forward permanen sudah ada, dilewati."
else
    echo 'net.ipv4.ip_forward=1' > /etc/sysctl.d/90-ip-forward.conf
    echo "  > ip_forward permanen ditulis."
fi
sysctl -q -p /etc/sysctl.d/90-ip-forward.conf
if rc-update show boot | grep -q '^ *sysctl '; then
    echo "  > layanan sysctl saat boot sudah aktif, dilewati."
else
    rc-update add sysctl boot
fi
if [ "$(cat /etc/hostname 2>/dev/null)" = "RTR-01" ]; then
    echo "  > hostname sudah RTR-01, dilewati."
else
    echo 'RTR-01' > /etc/hostname
    hostname RTR-01
    echo "  > hostname diubah ke RTR-01."
fi

echo
echo "RTR-01 siap:"
ip -4 addr show | grep inet
echo "ip_forward = $(sysctl -n net.ipv4.ip_forward)"
echo "Selanjutnya: DC-01 (IP 10.10.10.10, gateway 10.10.10.1). Ping 10.10.10.1 dari DC-01 harus berhasil."
