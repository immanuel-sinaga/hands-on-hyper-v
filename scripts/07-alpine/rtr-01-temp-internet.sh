#!/bin/sh
# Internet SEMENTARA untuk seluruh lab lewat RTR-01 (NAT), hanya untuk mengunduh paket
# (mis. hvtools untuk VM-APP-01). Lab tetap offline saat demo.
#
# Persiapan di laptop: tambahkan NIC ketiga ke RTR-01 di "Default Switch":
#   Add-VMNetworkAdapter -VMName RTR-01 -Name Temp-Internet -SwitchName 'Default Switch'
# NIC baru biasanya muncul sebagai eth2.
#
# Pemakaian (di RTR-01 sebagai root):
#   sh rtr-01-temp-internet.sh on
#   sh rtr-01-temp-internet.sh off
# Setelah "off", hapus NIC di laptop:
#   Remove-VMNetworkAdapter -VMName RTR-01 -Name Temp-Internet
set -eu

WAN="${WAN:-eth2}"

case "${1:-}" in
  on)
    ip link set "$WAN" up
    udhcpc -i "$WAN" -q
    apk add --no-cache iptables
    iptables -t nat -A POSTROUTING -o "$WAN" -j MASQUERADE
    echo "NAT aktif lewat $WAN. VM lab bisa mengakses internet (DNS: pakai 1.1.1.1 sementara)."
    ;;
  off)
    iptables -t nat -D POSTROUTING -o "$WAN" -j MASQUERADE 2>/dev/null || true
    ip link set "$WAN" down
    echo "NAT dimatikan. Lab kembali offline."
    ;;
  *)
    echo "Pemakaian: $0 on|off" >&2
    exit 1
    ;;
esac
