# Source this file; do not execute it.
# Sets up the QNX SDP 8.0 environment and the paths the other scripts use.
#
# Override any of these before sourcing:
#   QNX_SDP_DIR  where QNX SDP 8.0 is installed       (default ~/qnx800)
#   TMR_VM_DIR   directory holding the mkqnximage VM  (default ~/qnx-vm)
#   TMR_SSH_KEY  private key the VM accepts for root  (default ~/.ssh/id_ed25519)

QNX_SDP_DIR="${QNX_SDP_DIR:-$HOME/qnx800}"
if [ ! -f "$QNX_SDP_DIR/qnxsdp-env.sh" ]; then
    echo "QNX SDP 8.0 not found at $QNX_SDP_DIR (set QNX_SDP_DIR)" >&2
    return 1 2>/dev/null || exit 1
fi
# shellcheck disable=SC1091
. "$QNX_SDP_DIR/qnxsdp-env.sh" >/dev/null

export TMR_VM_DIR="${TMR_VM_DIR:-$HOME/qnx-vm}"
export TMR_SSH_KEY="${TMR_SSH_KEY:-$HOME/.ssh/id_ed25519}"

# The options the VM's image is built with (scripts/vm-create.sh, scripts/image.sh): QEMU x86_64,
# 4 CPUs, 1 GB of RAM, slm on the image (the lander's fifth scene uses it), the host name the
# transcripts show, and the key the image trusts for root.
TMR_IMAGE_OPTS=(--type=qemu --arch=x86_64 --cpu=4 --ram=1G --slm=yes --hostname=tmr-qemu
                --ssh-ident="$TMR_SSH_KEY.pub")

# The VM is a throwaway on a private bridge and gets new host keys whenever
# the image is rebuilt, so host keys are not recorded.
TMR_SSH_OPTS=(-i "$TMR_SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5
              -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)

# Print the VM's IP address, or fail if it is not running.
tmr_vm_ip() {
    (cd "$TMR_VM_DIR" && mkqnximage --getip)
}

# tmr_ssh <ip> <command...>
tmr_ssh() {
    local ip="$1"
    shift
    ssh "${TMR_SSH_OPTS[@]}" "root@$ip" "$@"
}

# tmr_scp <ip> <local file...> <remote dir>
tmr_scp() {
    local ip="$1"
    shift
    local dest="${*: -1}"
    scp "${TMR_SSH_OPTS[@]}" "${@:1:$#-1}" "root@$ip:$dest"
}

# tmr_target_files: prints, one a line, every file that belongs on the target: the programs that were built,
# the scripts of the tests, the demos and the image, and the files of the directory TMR_TARGET_EXTRA if it is set.
# scripts/deploy.sh copies them to the running VM and scripts/image.sh lists them for the image, so the two cannot
# differ.
# The library archive is for the build host only.
tmr_target_files() {
    local root="$1" f
    for f in "$root"/build/x86_64/* ${TMR_TARGET_EXTRA:+"$TMR_TARGET_EXTRA"/*} "$root"/tests/target/*.sh \
        "$root"/demo/lander/*.sh "$root"/demo/pump/*.sh "$root"/image/*.sh; do
        if [ -f "$f" ] && [ "${f%.a}" = "$f" ]; then
            printf '%s\n' "$f"
        fi
    done
}

# One run at a time on the VM (PLAN.md 6.10.2). Every demo, sweep, campaign and test run stops all programs
# of the demo's names on the target at each scene, and they share one dash name and one record file there,
# so two runs at once stop each other's scenes. A run therefore holds the VM's lock, a directory on the target,
# /tmp/tmr-lock, that the run made with mkdir (it holds the lock if its mkdir succeeded), with one line in it:
#   <host>:<pid>:<seconds since 1970> <what the run is>
# tmr_lock_vm <what>: takes the lock for this script and gives it back when the script ends. A script that
# is started by one that holds it (TMR_LOCK_TOKEN in its environment) runs under its parent's lock. A lock
# whose holder is on this host and no longer exists (tmr_lock_holder_alive) is taken over, with a note that
# names the owner line it found. Any other lock is a
# refusal: "the VM is in use by ..." and status 1, and nothing on the target is touched.
# tmr_lock_holder_alive <pid> <seconds since 1970 at which the lock was taken>: is the process that took
# the lock still there? It is not if no process has that number, and not if the process that has it now
# started after the lock was taken: the number was given out again. A run takes the lock after it has
# started, so its own start is never later; two seconds are allowed for clocks read at different moments.
tmr_lock_holder_alive() {
    local pid="$1" since="$2" age
    kill -0 "$pid" 2>/dev/null || return 1
    age=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')
    case "$age:$since" in *[!0-9:]* | :* | *:) return 0 ;; esac   # cannot tell: take it for alive
    [ $(($(date +%s) - age)) -le $((since + 2)) ]
}

tmr_lock_vm() {
    local what="$1" ip token owner host rest pid since try old
    [ -n "${TMR_LOCK_TOKEN:-}" ] && return 0
    ip=$(tmr_vm_ip) || { echo "VM not reachable (is scripts/vm-run.sh running?)" >&2; return 1; }
    token="$(hostname):$$:$(date +%s)"
    for try in 1 2 3; do
        if tmr_ssh "$ip" "mkdir /tmp/tmr-lock 2>/dev/null && echo '$token $what' >/tmp/tmr-lock/owner"; then
            export TMR_LOCK_TOKEN="$token" TMR_LOCK_IP="$ip"
            old=$(trap -p EXIT | sed "s/^trap -- '\(.*\)' EXIT\$/\1/")
            # shellcheck disable=SC2064
            trap "tmr_unlock_vm; $old" EXIT
            trap 'exit 130' INT
            trap 'exit 143' TERM
            return 0
        fi
        owner=$(tmr_ssh "$ip" "cat /tmp/tmr-lock/owner 2>/dev/null")
        if [ -z "$owner" ]; then
            # The holder makes the directory and writes the line in one command; give it a moment.
            sleep 1
            owner=$(tmr_ssh "$ip" "cat /tmp/tmr-lock/owner 2>/dev/null")
        fi
        host=${owner%%:*}
        rest=${owner#*:}
        pid=${rest%%:*}
        since=${rest#*:}
        since=${since%% *}
        if [ -z "$owner" ] || { [ "$host" = "$(hostname)" ] && ! tmr_lock_holder_alive "$pid" "$since"; }; then
            echo "note: the VM's lock was left by a run that is gone (${owner:-no owner line}); taking it over" >&2
            tmr_ssh "$ip" "rm -rf /tmp/tmr-lock"
            continue
        fi
        [ "$host" = "$(hostname)" ] && host="this host"
        echo "the VM is in use by: ${owner#* } (process $pid on $host, since $(date -u -d "@$since" +%H:%M:%S 2>/dev/null || echo "$since") UTC)." >&2
        echo "Nothing was started. Wait for that run to end, or stop it, and start this one again." >&2
        return 1
    done
    echo "could not take the VM's lock" >&2
    return 1
}

# Gives the lock back, if this script holds it.
tmr_unlock_vm() {
    [ -n "${TMR_LOCK_TOKEN:-}" ] && [ -n "${TMR_LOCK_IP:-}" ] || return 0
    tmr_ssh "$TMR_LOCK_IP" "read t rest </tmp/tmr-lock/owner 2>/dev/null && [ \"\$t\" = '$TMR_LOCK_TOKEN' ] && rm -rf /tmp/tmr-lock" || true
}
