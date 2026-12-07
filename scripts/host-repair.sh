#!/bin/bash
# Put the host side of the VM right again under WSL2. Changes nothing
# permanent; run it whenever scripts/vm-run.sh refuses to start. As root:
#
#     wsl.exe -d Ubuntu-24.04 -u root -- /home/<you>/trimaran/scripts/host-repair.sh
#
# It repairs two things, both described in PLAN.md section 1.4:
#   1. /dev/kvm. All WSL2 distros share /dev, and another distro can leave the
#      device with a group id that is not "kvm" in this one. On the machine
#      this project is developed on, the user has also been a member of the
#      group with that other id since 24 November 2026 (PLAN.md 1.4), so
#      there this step is no longer what gives KVM back; it does no harm.
#   2. virbr0. The bridge outlives a restart of this distro but its DHCP
#      server does not, and libvirt then will not start its network because
#      the bridge "is already in use". The stale bridge is removed and the
#      network started. A VM that is running at that moment loses its network
#      and must be restarted, so the script refuses to do this under a
#      running QEMU.
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "run as root" >&2
    exit 1
fi

chgrp kvm /dev/kvm
chmod 660 /dev/kvm

if virsh net-list --name | grep -qx default; then
    echo "libvirt network 'default' is active"
else
    if pgrep -x qemu-system-x86 >/dev/null || pgrep -f 'qemu-system-x86_64 .*br=virbr0' >/dev/null; then
        echo "the libvirt network is down but a QEMU VM is running on virbr0;" >&2
        echo "stop the VM first (mkqnximage --stop in the VM directory), then run this again" >&2
        exit 1
    fi
    if ip link show virbr0 >/dev/null 2>&1; then
        ip link delete virbr0
        echo "removed the stale virbr0 bridge"
    fi
    virsh net-start default
fi

echo "== result =="
ls -l /dev/kvm
virsh net-list --all
