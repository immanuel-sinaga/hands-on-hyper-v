#!/bin/sh
# Uji cepat: instal Alpine ke disk RTR-01 tanpa tanya-jawab, sebagai router antar situs
# (salinan konfigurasi old/scripts/01-router/rtr-01-setup.sh; samakan jika salah satu berubah). Dipanggil dari konsol RTR-01
# (live ISO) oleh Build-Lab.ps1 fase 2, SETELAH NIC Site A diberi 10.10.10.1/24.
# Butuh internet lewat NAT sementara di laptop (10.10.10.254).
#
# NIC Site A dikenali dari alamat 10.10.10.1 yang baru diketik; NIC lain menjadi Site B.
# Gateway ke laptop dipakai selama build (VM-APP-01 mengunduh paket lewat RTR-01). Setelah
# Build-Lab menghapus NAT, rute itu tidak membawa ke mana pun dan tidak mengganggu lab.
set -eu
DISK="${DISK:-/dev/sda}"
LAPTOP="${LAPTOP:-10.10.10.254}"

A=""; B=""
for n in /sys/class/net/eth*; do
    n="${n##*/}"
    if [ -z "$A" ] && ip -4 addr show dev "$n" | grep -q 'inet 10\.10\.10\.1/24'; then A="$n"
    elif [ -z "$B" ]; then B="$n"; fi
done
[ -n "$A" ] || { echo "Tidak ada NIC dengan 10.10.10.1/24. Ketik ulang baris pertama." >&2; exit 1; }
[ -n "$B" ] || { echo "NIC kedua (Site B) tidak ditemukan." >&2; exit 1; }
echo "Site A = $A (10.10.10.1), Site B = $B (10.20.20.1)"

cat > /tmp/answers <<EOF
KEYMAPOPTS=none
HOSTNAMEOPTS=RTR-01
INTERFACESOPTS="auto lo
iface lo inet loopback

# Site A (vSW-SiteA)
auto $A
iface $A inet static
    address 10.10.10.1
    netmask 255.255.255.0
    gateway $LAPTOP

# Site B (vSW-SiteB)
auto $B
iface $B inet static
    address 10.20.20.1
    netmask 255.255.255.0
"
DNSOPTS="-d vdc.lab -n 1.1.1.1"
TIMEZONEOPTS=UTC
PROXYOPTS=none
APKREPOSOPTS="-1 -c"
USEROPTS=none
SSHDOPTS=none
NTPOPTS=none
DISKOPTS="-m sys $DISK"
LBUOPTS=none
APKCACHEOPTS=none
EOF

export ERASE_DISKS="$DISK"
setup-alpine -e -f /tmp/answers

# Cari partisi root (ext4) yang baru dibuat di disk.
ROOT="$(blkid | grep "^$DISK" | grep 'TYPE="ext4"' | head -n 1 | cut -d: -f1)"
[ -n "$ROOT" ] || { echo "Partisi root di $DISK tidak ditemukan." >&2; exit 1; }
mount "$ROOT" /mnt

# IP forwarding permanen (tanpa firewall antara Site A dan Site B, sesuai blueprint).
mkdir -p /mnt/etc/sysctl.d
echo 'net.ipv4.ip_forward=1' > /mnt/etc/sysctl.d/90-ip-forward.conf
ln -sf /etc/init.d/sysctl /mnt/etc/runlevels/boot/sysctl

umount /mnt
echo "Instalasi selesai. RTR-01 dimatikan; Build-Lab.ps1 melanjutkan."
sleep 3
poweroff
