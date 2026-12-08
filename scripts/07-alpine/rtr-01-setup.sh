#!/bin/sh
# RTR-01: router antar situs (Alpine Linux).
#   eth0 = vSW-SiteA -> 10.10.10.1/24
#   eth1 = vSW-SiteB -> 10.20.20.1/24
# Tanpa firewall di antara Site A dan Site B (sesuai blueprint).
#
# Jalankan di: RTR-01 sebagai root, setelah `setup-alpine` menginstal Alpine ke disk.
# Cek urutan NIC dulu: bandingkan MAC dari `ip link` dengan
#   Get-VMNetworkAdapter -VMName RTR-01 | Format-Table Name, MacAddress   (di laptop)
# NIC "SiteA" dibuat pertama, jadi biasanya eth0.
set -eu

cat > /etc/network/interfaces <<'EOF'
auto lo
iface lo inet loopback

# Site A (vSW-SiteA)
auto eth0
iface eth0 inet static
    address 10.10.10.1
    netmask 255.255.255.0

# Site B (vSW-SiteB)
auto eth1
iface eth1 inet static
    address 10.20.20.1
    netmask 255.255.255.0
EOF

echo 'net.ipv4.ip_forward=1' > /etc/sysctl.d/90-ip-forward.conf
sysctl -p /etc/sysctl.d/90-ip-forward.conf

echo 'RTR-01' > /etc/hostname
hostname RTR-01

rc-update add sysctl boot
rc-service networking restart

echo "RTR-01 siap:"
ip -4 addr show | grep inet
sysctl net.ipv4.ip_forward
