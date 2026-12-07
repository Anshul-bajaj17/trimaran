#!/bin/bash
# Build the QNX 8.0 x86_64 QEMU image with mkqnximage. Does not start it.
# Creates the ssh key the image trusts for root login if it does not exist.
#
# --slm=yes: the image has slm on it. The lander's fifth scene starts the
# proxy under an slm instance of its own (demo/lander/slm_proxy.sh).
#
# make image (scripts/image.sh) builds the same image with this project's
# programs in it and a check at every boot.
set -euo pipefail
. "$(dirname "$0")/env.sh"

if [ ! -f "$TMR_SSH_KEY.pub" ]; then
    mkdir -p "$(dirname "$TMR_SSH_KEY")"
    ssh-keygen -q -t ed25519 -N '' -f "$TMR_SSH_KEY"
    echo "created $TMR_SSH_KEY"
fi

mkdir -p "$TMR_VM_DIR"
cd "$TMR_VM_DIR"
# TMR_IMAGE_OPTS (scripts/env.sh) holds the options; scripts/image.sh builds with the same ones.
mkqnximage "${TMR_IMAGE_OPTS[@]}" --noprompt
