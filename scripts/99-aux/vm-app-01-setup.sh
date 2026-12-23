#!/bin/sh
# ============================================================================================
# VM-APP-01: beban uji (Alpine, nested di cluster CLU-SITEA)
#
# Hasil:
#   - eth0 10.10.10.100/24, gateway 10.10.10.1, DNS 10.10.10.10, hostname VM-APP-01
#   - Hyper-V guest tools: hv_kvp_daemon, hv_vss_daemon, hv_fcopy_daemon
#   - web server kecil (busybox httpd, port 80) yang menampilkan hostname + IP saat ini;
#     halaman inilah yang dipantau sepanjang uji chaos
#   - hv_set_ifconfig: menerapkan IP failover 10.20.20.100 di Site B (lihat file itu)
#
# Langkah kecil yang mudah terlewat: Hyper-V mengirim IP failover ke dalam VM lewat KVP, tetapi Alpine
# tidak punya penerimanya. hv_kvp_daemon memanggil skrip bernama hv_set_ifconfig dari folder yang
# ditanam saat build; skrip ini mencari folder itu di dalam binary dan memasang hv_set_ifconfig di sana.
# WAJIB diuji sebelum merekam: 07-replica (Test Failover) harus melaporkan IP 10.20.20.100.
#
# Cara kerja:
#   0. PEMERIKSAAN dulu: root, Alpine terinstal ke disk, eth0 ada, hv_set_ifconfig ada di folder yang
#      sama, dan alamat eth0 yang mungkin sudah diketik saat setup-alpine:
#        belum ada/DHCP -> ditulis; sesuai -> dipakai; beda -> berhenti dengan cara memperbaikinya.
#   1. Jaringan dan hostname (hanya yang belum sesuai).
#   2. Paket (hanya jika belum terpasang; butuh internet sementara lewat RTR-01).
#   3. hv_set_ifconfig, halaman web, layanan saat boot.
#   Aman dijalankan ulang: yang sudah sesuai dilewati. Tidak ada pertanyaan interaktif (skrip ini juga
#   salinan ini dijalankan otomatis saat boot pertama oleh vm-app-01-install.sh).
#
# Video       : Scene 5.3 (VM-APP-01), dengan skrip
# Jalankan di : VM-APP-01 sebagai root, setelah setup-alpine (disk sda mode sys) dan reboot
# Sebelumnya  : 05-cluster/02-New-AppVM.ps1; di RTR-01: sh rtr-01-temp-internet.sh on
# Sesudahnya  : di RTR-01: sh rtr-01-temp-internet.sh off; lepas ISO dari VM-APP-01;
#               uji dari DC-01: http://10.10.10.100
# Pemulihan   : salinan lama ada di /etc/network/interfaces.sebelum-vm-app-01-setup (jika file ditulis ulang)
# Salinan     : SALINAN dari old-scripts/05-cluster/vm-app-01-setup.sh untuk Build-Lab.ps1. Samakan jika salah satu berubah.
# ============================================================================================
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
IFACES="${IFACES:-/etc/network/interfaces}"
APP_IP=10.10.10.100; APP_GW=10.10.10.1; APP_DNS=10.10.10.10
PACKAGES="hvtools hvtools-openrc busybox-extras"

STEP=pemeriksaan
PROBLEMS=0
CHECK_STOP=0
on_exit() {
    rc=$?
    if [ "$rc" -ne 0 ] && [ "$CHECK_STOP" -eq 0 ]; then
        echo "[ERROR] Langkah \"$STEP\" gagal (kode $rc). Lihat pesan di atas dan README langkah 16." >&2
        echo "        Setelah penyebabnya diperbaiki, jalankan skrip ini lagi; yang sudah sesuai dilewati." >&2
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
        echo "$1 Perbaiki $PROBLEMS masalah di atas, lalu jalankan skrip ini lagi."
        CHECK_STOP=1
        exit 1
    fi
}
iface_field() {   # iface_field <nic> <address|mask|gateway|mode>
    [ -f "$IFACES" ] || return 0
    awk -v ifc="$1" -v want="$2" '
        $1 == "iface" { cur = $2; if (cur == ifc) mode = $4; next }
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

# ================================================================= 0. PEMERIKSAAN
echo "Pemeriksaan awal..."
if [ "$(id -u)" -ne 0 ]; then
    problem "Pengguna" "$(id -un)" "root" "login sebagai root, lalu jalankan skrip ini lagi"
fi
if [ ! -f /etc/alpine-release ]; then
    problem "Sistem operasi" "bukan Alpine" "Alpine Linux" "jalankan skrip ini di VM-APP-01"
fi
if [ "$(awk '$2 == "/" { print $3 }' /proc/mounts | tail -n 1)" = "tmpfs" ]; then
    problem "Alpine" "masih berjalan dari ISO (live)" "terinstal ke disk" \
        "jalankan setup-alpine, pilih disk sda mode sys, reboot, lalu jalankan skrip ini lagi"
fi
if [ ! -e /sys/class/net/eth0 ]; then
    problem "NIC eth0" "tidak ada" "ada (terhubung ke SET-vSwitch)" "di node cluster: Get-VMNetworkAdapter -VMName VM-APP-01 harus terhubung ke SET-vSwitch"
fi
if [ ! -f "$HERE/hv_set_ifconfig" ]; then
    problem "File hv_set_ifconfig" "tidak ada di $HERE" "di folder yang sama dengan skrip ini" \
        "salin juga hv_set_ifconfig dari folder 05-cluster repo ke $HERE"
fi

net_plan="write"
addr=$(iface_field eth0 address)
if [ -n "$addr" ]; then
    mask=$(iface_field eth0 mask); gw=$(iface_field eth0 gateway); mode=$(iface_field eth0 mode)
    fix="setup-interfaces, pilih eth0, ketik $APP_IP, netmask 255.255.255.0, gateway $APP_GW; lalu jalankan skrip ini lagi"
    if [ "$addr" = "10.20.20.100" ]; then
        problem "Alamat eth0" "$addr (IP failover Site B)" "$APP_IP" \
            "VM ini sedang berjalan sebagai replika di Site B; skrip ini untuk VM-APP-01 di Site A"
    elif [ "$addr" != "$APP_IP" ]; then
        problem "Alamat eth0" "$addr" "$APP_IP" "$fix"
    elif [ "$mode" != "static" ]; then
        problem "Mode eth0" "$mode" "static" "$fix"
    elif [ "$mask" != "24" ] && [ "$mask" != "255.255.255.0" ]; then
        problem "Netmask eth0" "${mask:-(tidak ada)}" "255.255.255.0 (/24)" "$fix"
    elif [ -n "$gw" ] && [ "$gw" != "$APP_GW" ]; then
        problem "Gateway eth0" "$gw" "$APP_GW" "$fix"
    elif [ -z "$gw" ]; then
        net_plan="write"
    else
        net_plan="keep"
    fi
fi
stop_if_problems "Tidak ada yang diubah."
echo "  Semua pemeriksaan lulus."

# ================================================================= 1. JARINGAN & HOSTNAME
STEP="jaringan"
echo
echo "[1/3] Jaringan dan hostname"
if [ "$net_plan" = keep ]; then
    echo "  > eth0 $APP_IP/24 gateway $APP_GW sudah ada dan sesuai."
else
    [ -f "$IFACES" ] && cp "$IFACES" "$IFACES.sebelum-vm-app-01-setup"
    cat > "$IFACES" <<EOF
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet static
    address $APP_IP
    netmask 255.255.255.0
    gateway $APP_GW
EOF
    rc-service networking restart
    echo "  > $IFACES ditulis (eth0 $APP_IP/24, gateway $APP_GW)."
fi
if [ "$(cat /etc/hostname 2>/dev/null)" = "VM-APP-01" ]; then
    echo "  > hostname sudah VM-APP-01."
else
    echo 'VM-APP-01' > /etc/hostname
    hostname VM-APP-01
    echo "  > hostname diubah ke VM-APP-01."
fi

# ================================================================= 2. PAKET
STEP="paket"
echo
echo "[2/3] Paket"
# shellcheck disable=SC2086  # daftar paket sengaja dipecah per kata
if apk info -e $PACKAGES >/dev/null 2>&1; then
    echo "  > $PACKAGES sudah terpasang."
else
    # Saat NAT sementara aktif, pakai DNS publik dulu; dikembalikan ke DC di akhir.
    echo 'nameserver 1.1.1.1' > /etc/resolv.conf
    if ! ping -c 1 -W 3 1.1.1.1 >/dev/null 2>&1; then
        echo "nameserver $APP_DNS" > /etc/resolv.conf
        problem "Internet sementara" "tidak ada (ping 1.1.1.1 gagal)" "aktif lewat RTR-01" \
            "di RTR-01: sh rtr-01-temp-internet.sh on (NIC Temp-Internet harus ada di laptop), lalu jalankan skrip ini lagi"
        stop_if_problems "Jaringan dan hostname sudah diatur; paket belum dipasang."
    fi
    # hvtools ada di repo main; init script-nya di hvtools-openrc. busybox-extras (httpd) di community.
    sed -i 's|^#\(.*/community\)$|\1|' /etc/apk/repositories
    apk update
    # shellcheck disable=SC2086
    apk add $PACKAGES
fi
for svc in hv_kvp_daemon hv_vss_daemon hv_fcopy_daemon; do
    if rc-update show default | grep -q "^ *$svc "; then :; else rc-update add "$svc" default; fi
done

# ================================================================= 3. KVP, HALAMAN WEB, BOOT
STEP="hv_set_ifconfig"
echo
echo "[3/3] hv_set_ifconfig, halaman web, layanan saat boot"
# hv_kvp_daemon memanggil hv_set_ifconfig dari folder yang ditanam saat build (KVP_SCRIPTS_PATH).
# Folder itu bisa tersimpan di binary sebagai path lengkap (".../hv_set_ifconfig") atau sebagai
# format string (mis. "/usr/libexec/hypervkvpd/%s %s"), jadi keduanya dicari.
# `strings` ada di binutils (tidak terpasang di Alpine dasar): dipasang sementara lalu dihapus.
# Override manual: KVP_DIR=/path/folder sh vm-app-01-setup.sh
if [ -z "${KVP_DIR:-}" ]; then
    if apk add --no-cache --virtual .kvp-detect binutils >/dev/null 2>&1; then
        BIN="$(command -v hv_kvp_daemon)"
        KVP_DIR="$(strings "$BIN" | grep -o '/[^ %"]*/hv_set_ifconfig' | head -n1 | xargs -r dirname || true)"
        if [ -z "$KVP_DIR" ]; then
            KVP_DIR="$(strings "$BIN" | grep -io '/[^ %"]*hyperv[^ %"]*/' | head -n1 | sed 's|/$||' || true)"
        fi
        apk del .kvp-detect >/dev/null || true
    fi
fi
if [ -z "${KVP_DIR:-}" ]; then
    KVP_DIR=/usr/libexec/hypervkvpd
    echo "  PERINGATAN: folder skrip KVP tidak terdeteksi (butuh internet untuk binutils), memakai default $KVP_DIR." >&2
    echo "  Pastikan lewat Test Failover: /var/log/hv_set_ifconfig.log harus terisi." >&2
fi
mkdir -p "$KVP_DIR"
if cmp -s "$HERE/hv_set_ifconfig" "$KVP_DIR/hv_set_ifconfig"; then
    echo "  > hv_set_ifconfig sudah terpasang di $KVP_DIR."
else
    install -m 0755 "$HERE/hv_set_ifconfig" "$KVP_DIR/hv_set_ifconfig"
    echo "  > hv_set_ifconfig dipasang di $KVP_DIR."
fi

STEP="halaman web"
mkdir -p /var/www/app
cat > /usr/local/bin/webapp-page <<'EOF'
#!/bin/sh
IP="$(ip -4 -o addr show eth0 | awk '{print $4}')"
cat > /var/www/app/index.html <<HTML
<!doctype html>
<html><head><meta charset="utf-8"><title>VM-APP-01</title></head>
<body style="font-family:sans-serif;text-align:center;margin-top:15%">
<h1>VM-APP-01 masih hidup</h1>
<p>Hostname: $(hostname)</p>
<p>IP: <b>$IP</b></p>
<p>Diperbarui: $(date '+%F %T')</p>
</body></html>
HTML
EOF
chmod +x /usr/local/bin/webapp-page

cat > /etc/local.d/webapp.start <<'EOF'
#!/bin/sh
/usr/local/bin/webapp-page
pgrep -f 'httpd -p 80' >/dev/null || busybox-extras httpd -p 80 -h /var/www/app
EOF
chmod +x /etc/local.d/webapp.start
if rc-update show default | grep -q '^ *local '; then :; else rc-update add local default; fi

STEP="selesai"
# DNS kembali ke DC Site A.
echo "nameserver $APP_DNS" > /etc/resolv.conf
rc-service hv_kvp_daemon start >/dev/null 2>&1 || true
/etc/local.d/webapp.start

echo
echo "VM-APP-01 siap. Buka http://$APP_IP dari VM lain di lab (mis. browser di DC-01)."
echo "Jangan lupa: di RTR-01 sh rtr-01-temp-internet.sh off, dan lepas ISO dari VM-APP-01."
