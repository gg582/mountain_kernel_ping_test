#!/usr/bin/env bash
set -euo pipefail

# Ask whether this run is on vanilla kernel
read -r -p "vanilla? <Y/N> " ans
case "$ans" in
    Y|y) KTYPE="vanilla" ;;
    N|n) KTYPE="modified" ;;
    *) echo "Please answer Y or N" >&2; exit 1 ;;
esac

# Configuration (override with environment variables if needed)
LOCAL_TARGET="${LOCAL_TARGET:-192.168.168.102}"
WAN_TARGET="${WAN_TARGET:-1.1.1.1}"
PING_COUNT="${PING_COUNT:-1000}"
PING_INTERVAL="${PING_INTERVAL:-0.1}"   # seconds between pings
PING_WAIT_TIME="${PING_WAIT_TIME:-5}"

RESULT_DIR="${RESULT_DIR:-results_net_test}"
mkdir -p "$RESULT_DIR"

TS="$(date +%Y%m%d-%H%M%S)"
KERNEL="$(uname -r | tr ' ' '_')"
PREFIX="${RESULT_DIR}/${TS}_${KTYPE}_${KERNEL}"

echo "========================================"
echo " Kernel type      : $KTYPE"
echo " Kernel version   : $KERNEL"
echo " Local ping target: $LOCAL_TARGET"
echo " WAN ping target  : $WAN_TARGET"
echo " Result prefix    : $PREFIX"
echo "========================================"
echo

########################################
# 1. Long local ping test
########################################
echo "[1/4] Running long local ping test..."
echo "      ping -i ${PING_INTERVAL} -c ${PING_COUNT} ${LOCAL_TARGET}" -w ${PING_WAIT_TIME}
ping -i "$PING_INTERVAL" -c "$PING_COUNT" "$LOCAL_TARGET" \
    > "${PREFIX}_ping_local.log"
echo "      Saved to ${PREFIX}_ping_local.log"
echo

########################################
# 2. Long WAN ping test
########################################
echo "[2/4] Running long WAN ping test..."
echo "      ping -i ${PING_INTERVAL} -c ${PING_COUNT} ${WAN_TARGET}"
ping -i "$PING_INTERVAL" -c "$PING_COUNT" "$WAN_TARGET" \
    > "${PREFIX}_ping_wan.log"
echo "      Saved to ${PREFIX}_ping_wan.log"
echo

########################################
# 3. Throughput test with iperf3 (optional)
#    Set IPERF_TARGET to enable, e.g.:
#    export IPERF_TARGET=192.168.168.200
########################################
if command -v iperf3 >/dev/null 2>&1 && [ -n "${IPERF_TARGET:-}" ]; then
    echo "[3/4] Running iperf3 throughput tests to ${IPERF_TARGET}..."
    echo "      Reverse direction (server -> client)..."
    iperf3 -c "$IPERF_TARGET" -t 60 -R \
        > "${PREFIX}_iperf3_reverse.log"
    echo "      Saved to ${PREFIX}_iperf3_reverse.log"

    echo "      Forward direction (client -> server)..."
    iperf3 -c "$IPERF_TARGET" -t 60 \
        > "${PREFIX}_iperf3_forward.log"
    echo "      Saved to ${PREFIX}_iperf3_forward.log"
else
    echo "[3/4] Skipping iperf3 tests."
    echo "      Reason: iperf3 not installed or IPERF_TARGET not set."
    echo "iperf3 skipped: missing binary or IPERF_TARGET" \
        > "${PREFIX}_iperf3_skipped.txt"
fi
echo

########################################
# 4. Combined CPU stats + ping (turbostat)
########################################
if command -v turbostat >/dev/null 2>&1; then
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        SUDO="sudo"
        echo "[4/4] turbostat found, will use sudo."
    else
        SUDO=""
        echo "[4/4] turbostat found, running as root."
    fi

    echo "      Collecting turbostat for 120 seconds..."
    echo "      and running ping to ${LOCAL_TARGET} at the same time."
    echo

    # Start turbostat in background
    ${SUDO} turbostat --interval 1 --num_iterations 120 \
        > "${PREFIX}_turbostat_120s.log" 2>&1 &
    TSTAT_PID=$!

    # While turbostat is running, run 600 pings (120s * 0.2s interval)
    ping -i 0.2 -c 600 "$LOCAL_TARGET" \
        > "${PREFIX}_ping_local_during_turbostat.log"

    # Wait for turbostat to finish
    wait "$TSTAT_PID" || true

    echo "      turbostat log: ${PREFIX}_turbostat_120s.log"
    echo "      ping log     : ${PREFIX}_ping_local_during_turbostat.log"
else
    echo "[4/4] turbostat not found, skipping CPU stats."
    echo "turbostat skipped: binary not found" \
        > "${PREFIX}_turbostat_skipped.txt"
fi

echo
echo "All tests finished."
echo "Result files are under: ${RESULT_DIR}"
echo "You can now reboot into the other kernel and run this script again."
