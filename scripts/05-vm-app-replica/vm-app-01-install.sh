#!/bin/sh
# Menginstal Alpine ke disk VM-APP-01 tanpa tanya-jawab. Dipanggil dari konsol VM-APP-01 (live ISO) dengan
# 3 baris yang ditampilkan Prepare-VMApp.ps1. Setelah boot dari disk, vm-app-01-setup.sh berjalan sekali
# secara otomatis. Butuh internet lewat RTR-01 dan NAT di laptop.
set -eu
BASE="${BASE:-http://10.10.10.254:8080}"
DISK="${DISK:-/dev/sda}"

cat > /tmp/answers <<'EOF'
KEYMAPOPTS=none
HOSTNAMEOPTS=VM-APP-01
INTERFACESOPTS="auto lo
iface lo inet loopback

auto eth0
iface eth0 inet static
    address 10.10.10.100
    netmask 255.255.255.0
    gateway 10.10.10.1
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
sed -i "s|\$DISK|$DISK|" /tmp/answers

export ERASE_DISKS="$DISK"
setup-alpine -e -f /tmp/answers

# Cari partisi root (ext4) yang baru dibuat di disk.
ROOT="$(blkid | grep "^$DISK" | grep 'TYPE="ext4"' | head -n 1 | cut -d: -f1)"
[ -n "$ROOT" ] || { echo "Partisi root di $DISK tidak ditemukan." >&2; exit 1; }
mount "$ROOT" /mnt

mkdir -p /mnt/root/lab
wget -qO /mnt/root/lab/vm-app-01-setup.sh "$BASE/vm-app-01-setup.sh"
wget -qO /mnt/root/lab/hv_set_ifconfig    "$BASE/hv_set_ifconfig"

mkdir -p /mnt/etc/local.d
cat > /mnt/etc/local.d/00-firstboot.start <<'EOF'
#!/bin/sh
if [ -f /root/lab/vm-app-01-setup.sh ] && [ ! -f /root/lab/.done ]; then
    sh /root/lab/vm-app-01-setup.sh > /var/log/firstboot.log 2>&1 && touch /root/lab/.done
fi
EOF
chmod +x /mnt/etc/local.d/00-firstboot.start
ln -sf /etc/init.d/local /mnt/etc/runlevels/default/local

umount /mnt
echo "Instalasi selesai. VM-APP-01 dimatikan; Prepare-VMApp.ps1 melanjutkan."
sleep 3
poweroff
