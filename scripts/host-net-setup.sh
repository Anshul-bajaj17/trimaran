#!/bin/bash
# One-time host setup for mkqnximage's QEMU networking on Ubuntu 24.04.
# Run as root:  sudo scripts/host-net-setup.sh /home/<you>/qnx800
#
# What it changes on the host:
#   1. Installs libvirt, which provides the virbr0 NAT bridge with DHCP and
#      brings it up at every boot.
#   2. Runs net.sh from the SDP, the setup of the QEMU bridge for the VM.
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "run as root" >&2
    exit 1
fi
SDP="${1:?usage: host-net-setup.sh <path to qnx800>}"
NET_SH="$SDP/host/common/mkqnximage/qemu/net.sh"
if [ ! -x "$NET_SH" ]; then
    echo "cannot find $NET_SH" >&2
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q libvirt-daemon-system libvirt-clients

systemctl enable --now libvirtd
virsh net-autostart default
# Start the default network if it is not active yet, then insist on virbr0.
virsh net-start default >/dev/null 2>&1 || true
if ! ip link show virbr0 >/dev/null 2>&1; then
    echo "virbr0 did not come up; check 'virsh net-list --all'" >&2
    exit 1
fi

helper=$(qemu-system-x86_64 --help | grep qemu-bridge-helper | head -n 1 | sed 's/.*default=\([^)]*\)).*/\1/')
conf=$(strings "$helper" | grep /bridge.conf)
"$NET_SH" "$helper" "$conf" nat

echo "== result =="
brctl show
ls -l "$helper"
echo "$conf:"
cat "$conf"
