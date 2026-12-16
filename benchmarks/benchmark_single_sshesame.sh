#!/usr/bin/env bash
# Single-clone sshesame rounds
#
# Usage:
#   make benchmark-sshesame-single
#
# ARGS:
#   Optional. Example: ARGS="--backend firecracker --rounds 20 --idle-timeout 15"

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$ROOT_DIR"
RESULTS_ROOT="${RESULTS_ROOT:-${ROOT_DIR}/results}"
source "${SCRIPT_DIR}/benchmark_common_sshesame.sh"


ROUNDS=20


while [[ $# -gt 0 ]]; do
  case "$1" in
    --backend)      BACKEND="$2";            shift 2 ;;
    --rounds)       ROUNDS="$2";             shift 2 ;;
    --idle-timeout) FLOW_IDLE_TIMEOUT="$2";  shift 2 ;;
    --public-ip)    PUBLIC_IP="$2";          shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done
export FLOW_IDLE_TIMEOUT


TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
RESULTS_DIR="${RESULTS_ROOT}/sshesame_single_${TIMESTAMP}"
SUMMARY_FILE="${RESULTS_DIR}/summary.txt"
BENCH_LOG="${RESULTS_DIR}/benchmark.log"
mkdir -p "${RESULTS_DIR}"
exec > >(tee -a "${BENCH_LOG}") 2>&1

trap 'cleanup 0 || true' EXIT
trap 'cleanup 1' INT TERM



run_single_round() {
  local backend="$1" round="$2" out_dir="$3"
  log "Round ${round}: backend=${backend}"
  partial_reset
  make namespace_setup >/dev/null 2>&1
  start_controller "${backend}" || { warn "  Skipping round ${round} — controller failed"; return 1; }
  setup_testns

  local glob; glob="$(pid_glob "${backend}")"
  local spawned=0
  local trigger_deadline=$(( SECONDS + CLONE_READY_TIMEOUT + 30 ))
  NC_PIDS=()

  log "  Triggering clone via TCP..."
  while (( SECONDS < trigger_deadline )); do
    sudo ip netns exec testns timeout $((CLONE_READY_TIMEOUT + 30)) \
      nc -w $((CLONE_READY_TIMEOUT + 30)) "${PUBLIC_IP}" 2222 2>/dev/null &
    NC_PIDS+=($!)

    local check_end=$(( SECONDS + 10 ))
    while (( SECONDS < check_end )); do
      ls ${glob} >/dev/null 2>&1 && { spawned=1; break 2; }
      sleep 0.5
    done
  done

  for pid in "${NC_PIDS[@]:-}"; do kill "$pid" 2>/dev/null || true; done
  NC_PIDS=()

  if (( spawned == 0 )); then
    warn "  Clone did not spawn within $((CLONE_READY_TIMEOUT + 30))s — skipping round ${round}"
    dump_ctrl_log "${backend}"
    local diag_dir="${out_dir}/round_$(printf '%02d' "${round}")_FAILED"
    mkdir -p "${diag_dir}"
    local ctrl_log="${ROOT_DIR}/tmp/controller_${backend}.log"
    [[ -f "${ctrl_log}" ]] && cp "${ctrl_log}" "${diag_dir}/controller.log" || true
    return 1
  fi
  ok "  Clone spawned ($(ls ${glob} 2>/dev/null | wc -l) pid file(s)) — nc disconnected, flow will go idle in ${FLOW_IDLE_TIMEOUT}s"

  wait_for_teardown || true
  save_metrics "${out_dir}/round_$(printf '%02d' "${round}")" "${backend}"
  stop_controller
  ok "Round ${round} done"
}



run_backend() {
  local backend="$1"
  local out_dir="${RESULTS_DIR}/${backend}/single"
  mkdir -p "${out_dir}"

  step "sshesame single benchmark — backend=${backend}  rounds=${ROUNDS}"
  build_backend "${backend}" || { warn "build_backend failed for ${backend} — skipping"; return 1; }

  local passed=0 failed=0
  for (( r=1; r<=ROUNDS; r++ )); do
    if run_single_round "${backend}" "${r}" "${out_dir}"; then
      (( passed++ )) || true
    else
      (( failed++ )) || true
    fi
  done

  ok "backend=${backend}  passed=${passed}  failed=${failed}"
}



generate_report() {
  {
    echo "========================================"
    echo " sshesame Single-Clone Benchmark Summary"
    echo " Date    : $(date)"
    echo " Backend : ${BACKEND}"
    echo " Rounds  : ${ROUNDS}"
    echo "========================================"
    for backend_dir in "${RESULTS_DIR}"/*/; do
      local b; b=$(basename "${backend_dir}")
      local total passed failed
      total=$(find "${backend_dir}" -name "*.metrics.jsonl" | wc -l)
      passed=$(find "${backend_dir}" -maxdepth 3 -name "round_[0-9]*" -type d \
               ! -name "*FAILED" | wc -l)
      failed=$(find "${backend_dir}" -maxdepth 3 -name "*FAILED" -type d | wc -l)
      echo ""
      echo "  [${b}]"
      echo "    Rounds passed : ${passed}"
      echo "    Rounds failed : ${failed}"
      echo "    Metrics files : ${total}"
    done
    echo ""
    echo " Full results -> ${RESULTS_DIR}"
    echo "========================================"
  } 2>&1 | tee "${SUMMARY_FILE}"
  ok "Summary -> ${SUMMARY_FILE}"
}



echo ""
echo "${C_BOLD}sshesame Single-Clone Benchmark${C_RST}"
echo "  Backend(s)   : ${BACKEND}"
echo "  Rounds       : ${ROUNDS}"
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
ok "benchmark_single_sshesame.sh complete"
