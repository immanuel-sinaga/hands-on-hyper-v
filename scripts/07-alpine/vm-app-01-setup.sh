#!/bin/sh
# VM-APP-01: workload uji (Alpine, nested di cluster CLU-SITEA).
#   - IP 10.10.10.100/24, gateway 10.10.10.1, DNS 10.10.10.10
#   - Hyper-V guest tools (hv_kvp_daemon, hv_vss_daemon, hv_fcopy_daemon)
#   - Web server kecil (busybox httpd) yang menampilkan hostname + IP saat ini
#   - hv_set_ifconfig agar IP failover 10.20.20.100 diterapkan otomatis di Site B
#
# Jalankan di: VM-APP-01 sebagai root, setelah `setup-alpine` menginstal Alpine ke disk.
# Butuh internet sementara untuk apk (lihat rtr-01-temp-internet.sh).
# Letakkan file hv_set_ifconfig di folder yang sama dengan skrip ini.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"

# --- Jaringan Site A ---
cat > /etc/network/interfaces <<'EOF'
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet static
    address 10.10.10.100
    netmask 255.255.255.0
    gateway 10.10.10.1
EOF
echo 'VM-APP-01' > /etc/hostname
hostname VM-APP-01
rc-service networking restart

# --- Paket (hvtools ada di repo main; init script-nya di hvtools-openrc) ---
# Saat NAT sementara aktif, pakai DNS publik dulu; dikembalikan ke DC di akhir.
echo 'nameserver 1.1.1.1' > /etc/resolv.conf
sed -i 's|^#\(.*/community\)$|\1|' /etc/apk/repositories
apk update
apk add hvtools hvtools-openrc busybox-extras

for svc in hv_kvp_daemon hv_vss_daemon hv_fcopy_daemon; do
    rc-update add "$svc" default
done

# --- hv_set_ifconfig ---
# hv_kvp_daemon memanggil skrip ini dari folder yang ditanam saat build (KVP_SCRIPTS_PATH).
# Folder itu bisa tersimpan di binary sebagai path lengkap (".../hv_set_ifconfig") atau sebagai
# format string (mis. "/usr/libexec/hypervkvpd/%s %s"), jadi keduanya dicari.
# `strings` ada di binutils (tidak terpasang di Alpine dasar): dipasang sementara lalu dihapus.
# Override manual: KVP_DIR=/path/folder sh vm-app-01-setup.sh
if [ -z "${KVP_DIR:-}" ]; then
    apk add --no-cache --virtual .kvp-detect binutils >/dev/null
    BIN="$(command -v hv_kvp_daemon)"
    KVP_DIR="$(strings "$BIN" | grep -o '/[^ %"]*/hv_set_ifconfig' | head -n1 | xargs -r dirname || true)"
    if [ -z "$KVP_DIR" ]; then
        KVP_DIR="$(strings "$BIN" | grep -io '/[^ %"]*hyperv[^ %"]*/' | head -n1 | sed 's|/$||' || true)"
    fi
    apk del .kvp-detect >/dev/null || true
fi
if [ -z "${KVP_DIR:-}" ]; then
    KVP_DIR=/usr/libexec/hypervkvpd
    echo "PERINGATAN: folder skrip KVP tidak terdeteksi, memakai default $KVP_DIR." >&2
    echo "Pastikan lewat Test Failover: /var/log/hv_set_ifconfig.log harus terisi." >&2
fi
mkdir -p "$KVP_DIR"
install -m 0755 "$HERE/hv_set_ifconfig" "$KVP_DIR/hv_set_ifconfig"
echo "hv_set_ifconfig dipasang di $KVP_DIR"

# --- Halaman web ---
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
busybox-extras httpd -p 80 -h /var/www/app
EOF
chmod +x /etc/local.d/webapp.start
rc-update add local default

# --- Selesai: DNS kembali ke DC Site A ---
echo 'nameserver 10.10.10.10' > /etc/resolv.conf
rc-service hv_kvp_daemon start || true
/etc/local.d/webapp.start

echo "VM-APP-01 siap. Buka http://10.10.10.100 dari VM lain di lab."
