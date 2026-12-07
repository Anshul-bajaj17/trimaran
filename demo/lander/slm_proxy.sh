# slm_proxy.sh: to be sourced. The proxy under slm, for the lander's fifth scene (tmr_proxy -k): the demo starts
# an slm instance of its own, with an access point of its own (-n /dev/slm-proxy), from a copy of the program
# named lander_slm, so that no script here stops another slm by name. Its configuration asks slm to start tmr_proxy
# with the proxy's security type (<SLM:type>) and no <SLM:user> (the proxy expects to open its record as
# root and gives up root itself), and to start it again whenever it ends (<SLM:repair>restart</SLM:repair>). The limit on starts (-R) is
# set far above anything a run here does.
#
#   slm_proxy_start <proxy log> <tmr_proxy arguments...>   the log is appended to at every start
#   slm_proxy_stop
#   slm_proxy_starts <proxy log>                           how often the proxy was started
SLM_BIN=${SLM_BIN:-/proc/boot/slm}
SLM_PROXY_PID=

slm_proxy_start() {
    sp_log=$1
    shift
    if ! [ -x ./lander_slm ]; then
        cp "$SLM_BIN" ./lander_slm 2>/dev/null || { echo "slm is not on this image ($SLM_BIN); see scripts/vm-create.sh"; return 1; }
    fi
    : >"$sp_log"
    cat >slm.proxy.xml <<SLMEOF
<SLM:system>
  <SLM:component name="proxy">
    <SLM:command>$PWD/tmr_proxy</SLM:command>
    <SLM:args>$*</SLM:args>
    <SLM:stdout iomode="a">$PWD/$sp_log</SLM:stdout>
    <SLM:stderr iomode="a">$PWD/$sp_log</SLM:stderr>
    <SLM:repair>restart</SLM:repair>
    <SLM:type>tmr_proxy_t</SLM:type>
  </SLM:component>
</SLM:system>
SLMEOF
    ./lander_slm -n /dev/slm-proxy -V -R 1000/min "$PWD/slm.proxy.xml" >slm.proxy.log 2>&1 &
    SLM_PROXY_PID=$!
}

# Sends this demo's slm SIGTERM, waits up to three seconds, then SIGKILL; the scene's stop stops what is left.
slm_proxy_stop() {
    if [ -n "$SLM_PROXY_PID" ] && [ -e "/proc/$SLM_PROXY_PID" ]; then
        kill -TERM "$SLM_PROXY_PID" 2>/dev/null
        sp_i=0
        while [ "$sp_i" -lt 30 ] && [ -e "/proc/$SLM_PROXY_PID" ]; do
            sleep 0.1
            sp_i=$((sp_i + 1))
        done
        kill -KILL "$SLM_PROXY_PID" 2>/dev/null
    fi
    SLM_PROXY_PID=
    return 0
}

slm_proxy_starts() {
    grep -c '^tmr_proxy: keep: record=' "$1"
}
