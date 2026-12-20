#!/bin/sh
# ============================================================================================
# Internet SEMENTARA untuk lab lewat RTR-01 (NAT), hanya untuk mengunduh paket (mis. hvtools untuk
# VM-APP-01). Lab tetap offline saat demo dan saat uji chaos.
#
# Persiapan di laptop (PowerShell sebagai Administrator): NIC ketiga untuk RTR-01 di "Default Switch":
#   Add-VMNetworkAdapter -VMName RTR-01 -Name Temp-Internet -SwitchName 'Default Switch'
# NIC baru biasanya muncul sebagai eth2 (ganti dengan WAN=ethX jika berbeda).
#
# Pemakaian (di RTR-01 sebagai root):
#   sh rtr-01-temp-internet.sh on     # DHCP di NIC sementara + NAT (MASQUERADE)
#   sh rtr-01-temp-internet.sh off    # NAT dilepas, NIC sementara dimatikan
# Setelah "off", hapus NIC di laptop:
#   Remove-VMNetworkAdapter -VMName RTR-01 -Name Temp-Internet
#
# Cara kerja: semua diperiksa dulu (root, RTR-01 sudah disiapkan, NIC sementara ada). Jika ada yang
# tidak sesuai, skrip menjelaskan cara memperbaikinya dan berhenti tanpa mengubah apa pun.
# "on" dan "off" aman dijalankan berulang: aturan NAT tidak pernah dobel.
#
# VM lab memakai DNS publik (1.1.1.1) selama internet sementara aktif; vm-app-01-setup.sh
# mengaturnya sendiri dan mengembalikan DNS ke DC di akhir.
#
# Video       : Scene 5.3 (VM-APP-01), di luar kamera
# Jalankan di : RTR-01 sebagai root
# Sebelumnya  : rtr-01-setup.sh; NIC Temp-Internet ditambahkan di laptop
# Sesudahnya  : vm-app-01-setup.sh di VM-APP-01, lalu "off" dan hapus NIC di laptop
# Pemulihan   : "off" mengembalikan RTR-01 ke kondisi tanpa internet
# ============================================================================================
set -u

WAN="${WAN:-eth2}"
ACTION="${1:-}"
STEP=pemeriksaan
PROBLEMS=0
CHECK_STOP=0
on_exit() {
    rc=$?
    if [ "$rc" -ne 0 ] && [ "$CHECK_STOP" -eq 0 ]; then
        echo "[ERROR] Langkah \"$STEP\" gagal (kode $rc). Lihat pesan di atas dan README langkah 18/20." >&2
    fi
}
trap on_exit EXIT
set -e

problem() {   # problem <apa> <ditemukan> <seharusnya> <perbaiki>
    PROBLEMS=$((PROBLEMS + 1))
    printf "[GAGAL] %s: ditemukan '%s', seharusnya '%s'.\n        Perbaiki: %s\n" "$1" "$2" "$3" "$4"
}
stop_if_problems() {
    if [ "$PROBLEMS" -gt 0 ]; then
        echo
        echo "Tidak ada yang diubah. Perbaiki $PROBLEMS masalah di atas, lalu jalankan skrip ini lagi."
        CHECK_STOP=1
        exit 1
    fi
}
nat_rule_exists() { command -v iptables >/dev/null 2>&1 && iptables -t nat -C POSTROUTING -o "$WAN" -j MASQUERADE 2>/dev/null; }

case "$ACTION" in
  on|off) ;;
  *) echo "Pemakaian: sh $0 on|off" >&2; CHECK_STOP=1; exit 1 ;;
esac

# ================================================================= PEMERIKSAAN
if [ "$(id -u)" -ne 0 ]; then
    problem "Pengguna" "$(id -un)" "root" "login sebagai root, lalu jalankan skrip ini lagi"
fi

if [ "$ACTION" = on ]; then
    if [ "$(cat /etc/hostname 2>/dev/null)" != "RTR-01" ] || [ "$(sysctl -n net.ipv4.ip_forward)" != 1 ]; then
        problem "RTR-01" "belum disiapkan (hostname/ip_forward)" "RTR-01 dengan ip_forward=1" "jalankan rtr-01-setup.sh dulu"
    fi
    if [ ! -e "/sys/class/net/$WAN" ]; then
        found=''; for p in /sys/class/net/*; do n=${p##*/}; [ "$n" = lo ] || found="$found$n "; done
        problem "NIC sementara $WAN" "tidak ada (NIC yang ada: $found)" "NIC ketiga di Default Switch" \
            "di laptop: Add-VMNetworkAdapter -VMName RTR-01 -Name Temp-Internet -SwitchName 'Default Switch'; jika muncul dengan nama lain, jalankan: WAN=ethX sh $0 on"
    fi
    stop_if_problems

    STEP="DHCP di $WAN"
    ip link set "$WAN" up
    if ! udhcpc -i "$WAN" -q -n -t 5 >/dev/null 2>&1; then
        problem "Alamat DHCP di $WAN" "tidak ada" "alamat dari Default Switch" \
            "pastikan laptop terhubung ke internet dan NIC Temp-Internet memakai 'Default Switch', lalu jalankan lagi"
        ip link set "$WAN" down
        stop_if_problems
    fi
    echo "  > $WAN: $(ip -4 -o addr show "$WAN" | awk '{print $4}')"

    STEP="iptables"
    if command -v iptables >/dev/null 2>&1; then
        echo "  > iptables sudah terpasang."
    else
        apk add --no-cache iptables
    fi

    STEP="NAT"
    if nat_rule_exists; then
        echo "  > NAT lewat $WAN sudah aktif, dilewati."
    else
        iptables -t nat -A POSTROUTING -o "$WAN" -j MASQUERADE
        echo "  > NAT lewat $WAN diaktifkan."
    fi

    if ping -c 1 -W 3 1.1.1.1 >/dev/null 2>&1; then
        echo "Internet sementara aktif. VM lab bisa mengunduh paket (DNS: 1.1.1.1 sementara)."
    else
        echo "PERINGATAN: NAT aktif, tetapi ping 1.1.1.1 dari RTR-01 gagal. Cek koneksi internet laptop." >&2
    fi
else
    stop_if_problems
    STEP="melepas NAT"
    if nat_rule_exists; then
        iptables -t nat -D POSTROUTING -o "$WAN" -j MASQUERADE
        echo "  > NAT lewat $WAN dilepas."
    else
        echo "  > NAT lewat $WAN tidak aktif, dilewati."
    fi
    if [ -e "/sys/class/net/$WAN" ]; then
        ip addr flush dev "$WAN"
        ip link set "$WAN" down
        echo "  > $WAN dimatikan."
    fi
    echo "Lab kembali offline. Di laptop: Remove-VMNetworkAdapter -VMName RTR-01 -Name Temp-Internet"
fi
