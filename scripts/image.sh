#!/bin/bash
# make image: build the QNX 8.0 QEMU image with this project's programs in it (PLAN.md section 8).
#
# The image is the one scripts/vm-create.sh builds, with two additions made through mkqnximage's own
# hooks for local files, the snippets in <VM directory>/local/snippets:
#
#   data_files.custom   every program and script of this repository (the files make deploy
#                       copies), at /tmp/tmr on the target, with a file BUILD that names the commit;
#   post_start.custom   image/post_start.custom, our block that asks the image to run
#                       /tmp/tmr/boot_check.sh at the end of every boot (image/boot_check.sh), which starts the proxy with three
#                       replicas, kills one under load, checks the result and prints its verdict on
#                       the console.
#
# Each addition is written between two marker lines, so whatever else those files hold is kept, and
# running this again replaces the block and nothing else.
#
# The script refuses to run while the VM is running, since the build writes the VM's disk file again.
# Afterwards: scripts/vm-run.sh.
# Needs the programs to be built (make image does that first) and, on a host that has never built an
# image, the one-time network setup (sudo scripts/host-net-setup.sh ~/qnx800). No root is needed here.
#
# A third addition, unless --no-policy is given (PLAN.md 6.14):
#
#   ifs_files.custom    the QNX security policy image/tmr.secpol, compiled, as /proc/boot/secpol.bin, with
#                       secpolpush and secpol from the SDP; our post_start block runs secpolpush with it
#                       before the boot check, at every boot. The image is still built with
#                       mkqnximage's --secpol=no; our policy names only the proxy and its replicas.
#
#   scripts/image.sh              build the image
#   scripts/image.sh --no-policy  build it without the security policy
#   scripts/image.sh --plain      take the additions out again and build the image without them
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/env.sh"

PLAIN=0
POLICY=1
[ "${1:-}" = --plain ] && PLAIN=1
[ "${1:-}" = --no-policy ] && POLICY=0

PIDFILE="$TMR_VM_DIR/output/qemu.pid"
if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
    echo "the VM is running (QEMU pid $(cat "$PIDFILE")); this script does not build its disk while it runs." >&2
    echo "Stop it first: (cd $TMR_VM_DIR && mkqnximage --stop), or Ctrl-A then X in its terminal." >&2
    exit 1
fi

mapfile -t files < <(tmr_target_files "$ROOT")
if [ $PLAIN -eq 0 ] && [ ! -f "$ROOT/build/x86_64/tmr_proxy" ]; then
    echo "nothing to put into the image; run make first (make image does)" >&2
    exit 1
fi

# Without <VM directory>/local/snippets, scripts/vm-create.sh is run first.
if [ ! -d "$TMR_VM_DIR/local/snippets" ]; then
    "$ROOT/scripts/vm-create.sh"
fi
SNIP="$TMR_VM_DIR/local/snippets"
BEGIN='# >>> qnx-tmr-proxy (written by scripts/image.sh; do not edit between these two lines)'
END='# <<< qnx-tmr-proxy'

# put_block <snippet file> <file with the new block, or empty for none>
put_block() {
    local file="$1" block="$2" tmp
    tmp=$(mktemp)
    if [ -f "$file" ]; then
        awk -v b="$BEGIN" -v e="$END" '$0 == b {skip = 1; next} $0 == e {skip = 0; next} !skip' "$file" >"$tmp"
    fi
    if [ -n "$block" ]; then
        { echo "$BEGIN"; cat "$block"; echo "$END"; } >>"$tmp"
    fi
    cat "$tmp" >"$file"
    rm -f "$tmp"
}

if [ $PLAIN -eq 1 ]; then
    put_block "$SNIP/data_files.custom" ""
    put_block "$SNIP/post_start.custom" ""
    put_block "$SNIP/ifs_files.custom" ""
    echo "image: the project's additions are taken out"
else
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    if [ -n "$(git -C "$ROOT" status --porcelain -- . ':!reports' 2>/dev/null)" ]; then
        dirty=" with uncommitted changes"
    else
        dirty=""
    fi
    # The image keeps its own copy of the files as they are now, so that a later build of the image
    # does not depend on what the tree holds then.
    stage="$TMR_VM_DIR/local/tmr_files"
    rm -rf "$stage"
    mkdir -p "$stage"
    echo "Trimaran commit $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)$dirty, image built $(date -u +'%Y-%m-%d %H:%M UTC')" >"$stage/BUILD"
    cp "${files[@]}" "$stage/"
    {
        # Our files go to var/tmp/tmr in the data partition; the scripts use them as /tmp/tmr.
        echo "[uid=0 gid=0 dperms=755 type=dir] var/tmp/tmr"
        for f in "$stage"/*; do
            if [ -x "$f" ]; then
                echo "[uid=0 gid=0 perms=755] var/tmp/tmr/$(basename "$f") = $f"
            else
                echo "[uid=0 gid=0 perms=644] var/tmp/tmr/$(basename "$f") = $f"
            fi
        done
    } >"$work/data"
    put_block "$SNIP/data_files.custom" "$work/data"
    put_block "$SNIP/post_start.custom" "$ROOT/image/post_start.custom"
    echo "image: $(($(wc -l <"$work/data") - 1)) files for /tmp/tmr, and the boot check in post_start"
    if [ $POLICY -eq 1 ]; then
        # Compiled here, from the file as it is now, and kept beside the image like the programs.
        pol="$TMR_VM_DIR/local/tmr_policy"
        rm -rf "$pol"
        mkdir -p "$pol"
        secpolcompile -o "$pol/secpol.bin" "$ROOT/image/tmr.secpol"
        {
            echo "secpol.bin=$pol/secpol.bin"
            echo "bin/secpolpush"
            echo "bin/secpol"
        } >"$work/ifs"
        put_block "$SNIP/ifs_files.custom" "$work/ifs"
        echo "image: the security policy image/tmr.secpol as /proc/boot/secpol.bin, pushed at every boot"
    else
        put_block "$SNIP/ifs_files.custom" ""
        echo "image: no security policy (--no-policy)"
    fi
fi

# The options of scripts/vm-create.sh, and --build.
cd "$TMR_VM_DIR"
mkqnximage "${TMR_IMAGE_OPTS[@]}" --noprompt --build
echo "image: built in $TMR_VM_DIR. Boot it with scripts/vm-run.sh; the boot check's verdict is on its console."
