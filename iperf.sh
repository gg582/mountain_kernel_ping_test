#!/usr/bin/env bash
set -euo pipefail

# Public iPerf3 CC switch benchmark: bbr3 -> bbr3vanilla -> bbr3
# This script selects the best server once and fixes it for the entire session.
# Logs: iperf3 forward/reverse + ping during load (WAN_PING_TARGET)

########################################
# Config (override via env vars)
########################################
WAN_PING_TARGET="${WAN_PING_TARGET:-8.8.8.8}"

# iPerf3 parameters
DURATION="${DURATION:-30}"
PARALLEL="${PARALLEL:-4}"
WARMUP="${WARMUP:-3}"
MAX_RETRIES=5          # Retries per direction if server is busy
RETRY_DELAY=5         # Seconds to wait between retries

# Ping parameters
PING_INTERVAL="${PING_INTERVAL:-0.2}"
PING_TIMEOUT="${PING_TIMEOUT:-2}"

# CC sequence: bbr3 -> bbr3vanilla -> bbr3
CC_SEQ=("bbr3" "bbr3vanilla" "bbr3")

# Result directory
RESULT_DIR="${RESULT_DIR:-results_bbr_fixed_session}"
mkdir -p "$RESULT_DIR"

########################################
# Server Candidates (Prioritizing KR/JP)
########################################
SERVER_CANDIDATES=(
  "146.56.145.150 5201 KR-Oracle-Seoul"
  "kr.iperf.biz 5201 KR-Community-Node"
  "iperf.idcf.jp 5201 JP-Tokyo-IDCF"
  "speedtest.tokyo.linode.com 5201 JP-Tokyo-Linode"
#  "speedtest.uztelecom.uz 5201 UZ-Tele"
  "bouygues.iperf.fr 9201 FR-Bytel-BBR"
  "ping.online.net  5200 FR-Scaleway"
  "ping.online.net  5200 FR-Moji"
)

########################################
# Helpers
########################################
log() { echo -e "[$(date +'%H:%M:%S')] $1"; }

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || { log "[!] Missing command: $1"; exit 1; }
}

as_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then log "[!] Please run as root"; exit 1; fi
}

sysctlw() { sysctl -w "$1" >/dev/null 2>&1 || true; }
sysctlq() { sysctl -n "$1" 2>/dev/null || echo "unknown"; }

tcp_probe() {
  local host="$1" port="$2"
  timeout 2 bash -c "cat < /dev/null > /dev/tcp/${host}/${port}" >/dev/null 2>&1
}

ping_avg_ms() {
  local host="$1"
  local out avg
  out="$(ping -c 3 -W 1 "$host" 2>/dev/null || true)"
  avg="$(echo "$out" | awk -F'/' '/rtt|round-trip/ {print $5}')"
  echo "${avg:-999999}"
}

########################################
# Server Selection (Fixed for the session)
########################################
pick_and_fix_server() {
  local best_host="" best_port="" best_label="" best_rtt="999999"
  log "Scanning candidates to fix a server for this session..."

  for entry in "${SERVER_CANDIDATES[@]}"; do
    read -r host port label <<< "$entry"

    if ! getent hosts "$host" >/dev/null 2>&1; then continue; fi
    if ! tcp_probe "$host" "$port"; then continue; fi

    local rtt
    rtt=$(ping_avg_ms "$host")
    log "  Found: $label ($host) - RTT: ${rtt}ms"

    if awk "BEGIN{exit !($rtt < $best_rtt)}"; then
      best_rtt=$rtt; best_host=$host; best_port=$port; best_label=$label
    fi
  done

  if [[ -z "$best_host" ]]; then
    log "Error: No reachable servers found."
    exit 1
  fi

  FIXED_HOST=$best_host
  FIXED_PORT=$best_port
  FIXED_LABEL=$best_label
  log "==> SERVER FIXED: $FIXED_LABEL ($FIXED_HOST:$FIXED_PORT)"
}

########################################
# Benchmark Core with Retry
########################################
run_bench() {
  local outdir="$1"
  local direction="$2"
  local attempt=1
  local success=0

  local json_flag=""
  iperf3 -h 2>&1 | grep -q -- '--json' && json_flag="--json"

  local ping_count
  ping_count="$(awk "BEGIN{print int(($DURATION / $PING_INTERVAL) + 10)}")"

  while [ $attempt -le $MAX_RETRIES ]; do
    log "    -> [$direction] Attempt $attempt/$MAX_RETRIES"

    # Background ping during load
    ping -i "$PING_INTERVAL" -W "$PING_TIMEOUT" -c "$ping_count" "$WAN_PING_TARGET" \
      > "${outdir}/ping_${direction}.log" 2>&1 &
    local ppid=$!

    # Run iperf3
    local cmd="iperf3 -c $FIXED_HOST -p $FIXED_PORT -t $DURATION -P $PARALLEL $json_flag"
    [[ "$direction" == "reverse" ]] && cmd="$cmd -R"

    set +e
    $cmd > "${outdir}/iperf3_${direction}.log" 2> "${outdir}/iperf3_${direction}.err"
    local rc=$?
    set -e

    wait "$ppid" >/dev/null 2>&1 || true

    if [[ $rc -eq 0 ]]; then
      log "       Success!"
      success=1; break
    else
      log "       Server Busy or Network Error. Waiting ${RETRY_DELAY}s..."
      sleep "$RETRY_DELAY"
    fi
    ((attempt++))
  done

  if [[ $success -eq 0 ]]; then
    log "    [!] Failed $direction after $MAX_RETRIES attempts."
    return 1
  fi
}

########################################
# Main Execution
########################################
as_root
need_cmd ip; need_cmd ping; need_cmd iperf3; need_cmd awk; need_cmd bc

# Load modules
modprobe tcp_bbr >/dev/null 2>&1 || true
modprobe tcp_bbr3 >/dev/null 2>&1 || true
modprobe tcp_bbr3vanilla >/dev/null 2>&1 || true

# Interface optimization
iface=$(ip route get "$WAN_PING_TARGET" 2>/dev/null | awk '{for(i=1;i<=NF;i++)if($i=="dev"){print $(i+1);exit}}')
if [[ -n "$iface" ]]; then
  log "Setting fq qdisc on $iface"
  tc qdisc replace dev "$iface" root fq 2>/dev/null || true
fi

# 1. Lock server for consistency
pick_and_fix_server

TS="$(date +%Y%m%d-%H%M%S)"
RUN_DIR="${RESULT_DIR}/${TS}_$(uname -r | tr ' ' '_')"
mkdir -p "$RUN_DIR"

# 2. Loop CC sequence
for cc in "${CC_SEQ[@]}"; do
  # Use sub-timestamp to avoid folder collision for repeated CCs
  cc_dir="${RUN_DIR}/${cc}_$(date +%H%M%S)"
  mkdir -p "$cc_dir"

  log "--------------------------------------------"
  log "Switching CC -> $cc"
  sysctlw "net.ipv4.tcp_congestion_control=$cc"
  
  actual=$(sysctlq net.ipv4.tcp_congestion_control)
  log "Current Kernel CC: $actual"
  
  sleep "$WARMUP"

  # Forward Test
  log "Running Forward (TX) test..."
  run_bench "$cc_dir" "forward"

  # Reverse Test
  log "Running Reverse (RX) test..."
  run_bench "$cc_dir" "reverse"
done

# Reset to default
sysctlw "net.ipv4.tcp_congestion_control=bbr3"
log "All tests finished. Results: $RUN_DIR"
