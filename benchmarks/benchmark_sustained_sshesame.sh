#!/usr/bin/env bash
# Keepalive and long-session rounds
#
# Usage:
#   make benchmark-sshesame-sustained
#
# ARGS:
#   Optional. Example: ARGS="--backend firecracker --keepalive-rounds 5 --long-rounds 3 --long-duration 120"

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$ROOT_DIR"
RESULTS_ROOT="${RESULTS_ROOT:-${ROOT_DIR}/results}"
source "${SCRIPT_DIR}/benchmark_common_sshesame.sh"


KEEPALIVE_ROUNDS=5
LONG_ROUNDS=3
LONG_SESSION_DURATION=180
KEEPALIVE_DURATION_MULT=3
KEEPALIVE_INTERVAL=3
SKIP_KEEPALIVE=0
SKIP_LONG=0


while [[ $# -gt 0 ]]; do
  case "$1" in
    --backend)             BACKEND="$2";                 shift 2 ;;
    --keepalive-rounds)    KEEPALIVE_ROUNDS="$2";        shift 2 ;;
    --long-rounds)         LONG_ROUNDS="$2";             shift 2 ;;
    --long-duration)       LONG_SESSION_DURATION="$2";   shift 2 ;;
    --idle-timeout)        FLOW_IDLE_TIMEOUT="$2";       shift 2 ;;
    --keepalive-mult)      KEEPALIVE_DURATION_MULT="$2"; shift 2 ;;
    --keepalive-interval)  KEEPALIVE_INTERVAL="$2";      shift 2 ;;
    --public-ip)           PUBLIC_IP="$2";               shift 2 ;;
    --skip-keepalive)      SKIP_KEEPALIVE=1;             shift ;;
    --skip-long-session)   SKIP_LONG=1;                  shift ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done
export FLOW_IDLE_TIMEOUT


TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
RESULTS_DIR="${RESULTS_ROOT}/sshesame_sustained_${TIMESTAMP}"
SUMMARY_FILE="${RESULTS_DIR}/summary.txt"
BENCH_LOG="${RESULTS_DIR}/benchmark.log"
mkdir -p "${RESULTS_DIR}"
exec > >(tee -a "${BENCH_LOG}") 2>&1

trap 'cleanup 0 || true' EXIT
trap 'cleanup 1' INT TERM



run_keepalive_round() {
  local backend="$1" round="$2" out_dir="$3"
  local target_port="${CLONE_SVC_PORT:-2222}"
  local hold=$(( FLOW_IDLE_TIMEOUT * KEEPALIVE_DURATION_MULT ))
  local OLD_FLOW_IDLE_TIMEOUT="${FLOW_IDLE_TIMEOUT}"


  FLOW_IDLE_TIMEOUT=$(( hold + 60 ))
  export FLOW_IDLE_TIMEOUT
  log "  Effective flow idle timeout for this round: ${FLOW_IDLE_TIMEOUT}s"

  log "Keepalive round ${round}: backend=${backend} hold=${hold}s (${KEEPALIVE_DURATION_MULT} x idle_timeout)"
  partial_reset
  make namespace_setup >/dev/null 2>&1
  start_controller "${backend}" || {
    warn "  Skipping keepalive round ${round} — controller failed"
    FLOW_IDLE_TIMEOUT="${OLD_FLOW_IDLE_TIMEOUT}"
    export FLOW_IDLE_TIMEOUT
    return 1
  }
  setup_testns

  local glob; glob="$(pid_glob "${backend}")"
  local nc_timeout=$(( CLONE_READY_TIMEOUT + 30 ))


  sudo ip netns exec testns \
    timeout "${nc_timeout}" \
    nc -w "${nc_timeout}" \
    "${PUBLIC_IP}" "${target_port}" \
    >/dev/null 2>&1 </dev/null &
  local nc1_pid=$!
  NC_PIDS=("${nc1_pid}")

  log "  Waiting for clone to spawn..."
  if ! wait_for_pids "${glob}" 1 $((CLONE_READY_TIMEOUT + 30)); then
    warn "  Clone did not spawn — skipping keepalive round ${round}"
    dump_ctrl_log "${backend}"
    kill "${nc1_pid}" 2>/dev/null || true
    NC_PIDS=()
    stop_controller
    FLOW_IDLE_TIMEOUT="${OLD_FLOW_IDLE_TIMEOUT}"
    export FLOW_IDLE_TIMEOUT
    return 1
  fi
  ok "  Clone spawned — pinned for ${hold}s"

  kill "${nc1_pid}" 2>/dev/null || true
  NC_PIDS=()

  sleep "${hold}"

  if ls ${glob} >/dev/null 2>&1; then
    ok "  PASS: clone still alive after ${hold}s pinned hold"
  else
    warn "  FAIL: clone disappeared during pinned hold"
  fi

  save_metrics "${out_dir}/round_$(printf '%02d' "${round}")" "${backend}"

  log "  Explicitly tearing down keepalive round..."
  stop_controller
  partial_reset

  FLOW_IDLE_TIMEOUT="${OLD_FLOW_IDLE_TIMEOUT}"
  export FLOW_IDLE_TIMEOUT

  ok "Keepalive round ${round} done"
}



run_long_session_round() {
  local backend="$1" round="$2" out_dir="$3"
  local target_port="${CLONE_SVC_PORT:-2222}"
  local OLD_FLOW_IDLE_TIMEOUT="${FLOW_IDLE_TIMEOUT}"


  FLOW_IDLE_TIMEOUT=$(( LONG_SESSION_DURATION + 60 ))
  export FLOW_IDLE_TIMEOUT
  log "  Effective flow idle timeout for this round: ${FLOW_IDLE_TIMEOUT}s"

  log "Long-session round ${round}: backend=${backend} duration=${LONG_SESSION_DURATION}s"
  partial_reset
  make namespace_setup >/dev/null 2>&1
  start_controller "${backend}" || {
    warn "  Skipping long-session round ${round} — controller failed"
    FLOW_IDLE_TIMEOUT="${OLD_FLOW_IDLE_TIMEOUT}"
    export FLOW_IDLE_TIMEOUT
    return 1
  }
  setup_testns

  local glob; glob="$(pid_glob "${backend}")"
  local nc_timeout=$(( CLONE_READY_TIMEOUT + 30 ))


  sudo ip netns exec testns \
    timeout "${nc_timeout}" \
    nc -w "${nc_timeout}" \
    "${PUBLIC_IP}" "${target_port}" \
    >/dev/null 2>&1 </dev/null &
  local nc_pid=$!
  NC_PIDS=("${nc_pid}")

  log "  Waiting for clone to spawn..."
  if ! wait_for_pids "${glob}" 1 $((CLONE_READY_TIMEOUT + 30)); then
    warn "  Clone did not spawn — skipping long-session round ${round}"
    dump_ctrl_log "${backend}"
    kill "${nc_pid}" 2>/dev/null || true
    NC_PIDS=()
    stop_controller
    FLOW_IDLE_TIMEOUT="${OLD_FLOW_IDLE_TIMEOUT}"
    export FLOW_IDLE_TIMEOUT
    return 1
  fi
  ok "  Clone spawned — pinned for ${LONG_SESSION_DURATION}s"

  kill "${nc_pid}" 2>/dev/null || true
  NC_PIDS=()

  local t_end=$(( SECONDS + LONG_SESSION_DURATION ))
  while (( SECONDS < t_end )); do
    local remaining=$(( t_end - SECONDS ))
    sleep $(( remaining < 30 ? remaining : 30 ))
  done

  save_metrics "${out_dir}/round_$(printf '%02d' "${round}")" "${backend}"

  log "  Explicitly tearing down long-session round..."
  stop_controller
  partial_reset

  FLOW_IDLE_TIMEOUT="${OLD_FLOW_IDLE_TIMEOUT}"
  export FLOW_IDLE_TIMEOUT

  ok "Long-session round ${round} done"
}



run_backend() {
  local backend="$1"
  local ka_dir="${RESULTS_DIR}/${backend}/keepalive"
  local ls_dir="${RESULTS_DIR}/${backend}/long_session"
  mkdir -p "${ka_dir}" "${ls_dir}"

  step "sshesame sustained benchmark — backend=${backend}"
  build_backend "${backend}" || { warn "build_backend failed for ${backend} — skipping"; return 1; }

  if (( SKIP_KEEPALIVE == 0 )); then
    for (( r=1; r<=KEEPALIVE_ROUNDS; r++ )); do
      run_keepalive_round "${backend}" "${r}" "${ka_dir}" || true
    done
  else
    log "  Skipping keepalive rounds (--skip-keepalive)"
  fi

  if (( SKIP_LONG == 0 )); then
    for (( r=1; r<=LONG_ROUNDS; r++ )); do
      run_long_session_round "${backend}" "${r}" "${ls_dir}" || true
    done
  else
    log "  Skipping long-session rounds (--skip-long-session)"
  fi

  ok "backend=${backend} sustained rounds complete"
}



generate_report() {
  {
    echo "========================================"
    echo " sshesame Sustained Benchmark Summary"
    echo " Date             : $(date)"
    echo " Backend          : ${BACKEND}"
    echo " Keepalive rounds : ${KEEPALIVE_ROUNDS}  hold=$((FLOW_IDLE_TIMEOUT * KEEPALIVE_DURATION_MULT))s"
    echo " Long-session     : ${LONG_ROUNDS} x ${LONG_SESSION_DURATION}s"
    echo " Idle timeout     : ${FLOW_IDLE_TIMEOUT}s"
    echo "========================================"
    for backend_dir in "${RESULTS_DIR}"/*/; do
      local b; b=$(basename "${backend_dir}")
      local ka_count ls_count
      ka_count=$(find "${backend_dir}keepalive"    -name "*.metrics.jsonl" 2>/dev/null | wc -l)
      ls_count=$(find "${backend_dir}long_session" -name "*.metrics.jsonl" 2>/dev/null | wc -l)
      echo ""
      echo "  [${b}]"
      echo "    Keepalive metrics files    : ${ka_count}"
      echo "    Long-session metrics files : ${ls_count}"
    done
    echo ""
    echo " Full results -> ${RESULTS_DIR}"
    echo "========================================"
  } 2>&1 | tee "${SUMMARY_FILE}"
  ok "Summary -> ${SUMMARY_FILE}"
}



echo ""
echo "${C_BOLD}sshesame Sustained (Single-Clone) Benchmark${C_RST}"
echo "  Backend(s)   : ${BACKEND}"
echo "  Keepalive    : ${KEEPALIVE_ROUNDS} rounds  hold=$(( FLOW_IDLE_TIMEOUT * KEEPALIVE_DURATION_MULT ))s  interval=${KEEPALIVE_INTERVAL}s  $( (( SKIP_KEEPALIVE )) && echo '[SKIP]' || true)"
echo "  Long session : ${LONG_ROUNDS} rounds  ${LONG_SESSION_DURATION}s each  $( (( SKIP_LONG )) && echo '[SKIP]' || true)"
echo "  Idle timeout : ${FLOW_IDLE_TIMEOUT}s"
echo "  Results      : ${RESULTS_DIR}"
echo ""

_exit_code=0
case "${BACKEND}" in
  firecracker) run_backend firecracker || _exit_code=1 ;;
  docker)      run_backend docker      || _exit_code=1 ;;
  podman)      run_backend podman      || _exit_code=1 ;;
  all)
    run_backend firecracker || { warn "Firecracker backend failed - continuing"; _exit_code=1; }
    run_backend docker      || { warn "Docker backend failed - continuing";      _exit_code=1; }
    run_backend podman      || { warn "Podman backend failed - continuing";       _exit_code=1; }
    ;;
  *) echo "Unknown backend: ${BACKEND}" >&2; exit 1 ;;
esac
(( _exit_code == 0 )) || exit 1

generate_report
echo ""
ok "benchmark_sustained_sshesame.sh complete"
