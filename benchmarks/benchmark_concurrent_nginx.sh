#!/usr/bin/env bash
# Concurrent nginx clone rounds
#
# Usage:
#   make benchmark-nginx-concurrent
#
# ARGS:
#   Optional. Example: ARGS="--backend firecracker --rounds 10 --concurrent-n 5 --large-n 25"

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$ROOT_DIR"
RESULTS_ROOT="${RESULTS_ROOT:-${ROOT_DIR}/results}"
source "${SCRIPT_DIR}/benchmark_common_nginx.sh"


ROUNDS=10
CONCURRENT_N=5
LARGE_ROUNDS=3
LARGE_CONCURRENT_N=25
SKIP_LARGE=0


while [[ $# -gt 0 ]]; do
  case "$1" in
    --backend)         BACKEND="$2";            shift 2 ;;
    --rounds)          ROUNDS="$2";             shift 2 ;;
    --concurrent-n)    CONCURRENT_N="$2";       shift 2 ;;
    --large-rounds)    LARGE_ROUNDS="$2";       shift 2 ;;
    --large-n)         LARGE_CONCURRENT_N="$2"; shift 2 ;;
    --idle-timeout)    FLOW_IDLE_TIMEOUT="$2";  shift 2 ;;
    --public-ip)       PUBLIC_IP="$2";          shift 2 ;;
    --skip-large)      SKIP_LARGE=1;            shift ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done
export FLOW_IDLE_TIMEOUT


TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
RESULTS_DIR="${RESULTS_ROOT}/nginx_concurrent_${TIMESTAMP}"
SUMMARY_FILE="${RESULTS_DIR}/summary.txt"
BENCH_LOG="${RESULTS_DIR}/benchmark.log"
mkdir -p "${RESULTS_DIR}"
exec > >(tee -a "${BENCH_LOG}") 2>&1

trap 'cleanup 0 || true' EXIT
trap 'cleanup 1' INT TERM



run_immediate_round() {
  local backend="$1" round="$2" n_clones="$3" out_dir="$4"
  log "Immediate round ${round}: backend=${backend} clones=${n_clones}"
  partial_reset
  make namespace_setup >/dev/null 2>&1
  start_controller "${backend}" || { warn "  Skipping round ${round} — controller failed"; return 1; }
  setup_testns

  local glob; glob="$(pid_glob "${backend}")"

  log "  Firing ${n_clones} simultaneous nc connection(s)..."
  NC_PIDS=()
  for (( i=0; i<n_clones; i++ )); do
    sudo ip netns exec testns timeout $((CLONE_READY_TIMEOUT + 30)) \
      nc -w $((CLONE_READY_TIMEOUT + 30)) "${PUBLIC_IP}" "${CLONE_SVC_PORT}" 2>/dev/null &
    NC_PIDS+=($!)
  done

  wait_for_pids "${glob}" "${n_clones}" $((CLONE_READY_TIMEOUT + 30)) || {
    local found; found=$(ls ${glob} 2>/dev/null | wc -l)
    warn "  Only ${found}/${n_clones} clones spawned"
  }

  local spawned; spawned=$(ls ${glob} 2>/dev/null | wc -l)
  for pid in "${NC_PIDS[@]:-}"; do kill "$pid" 2>/dev/null || true; done
  NC_PIDS=()
  ok "  ${spawned}/${n_clones} clone(s) spawned — nc dropped, flows go idle in ${FLOW_IDLE_TIMEOUT}s"

  wait_for_teardown || true
  save_metrics "${out_dir}/round_$(printf '%02d' "${round}")" "${backend}"
  stop_controller
  ok "Round ${round} done"
}



run_large_round() {
  local backend="$1" round="$2" out_dir="$3"
  log "Large-batch round ${round}: backend=${backend} clones=${LARGE_CONCURRENT_N}"
  partial_reset
  make namespace_setup >/dev/null 2>&1
  start_controller "${backend}" || { warn "  Skipping large round ${round} — controller failed"; return 1; }
  setup_testns

  local glob; glob="$(pid_glob "${backend}")"
  local t_first_syn; t_first_syn=$(date '+%s%3N')

  log "  Firing ${LARGE_CONCURRENT_N} simultaneous nc connection(s)..."
  NC_PIDS=()
  for (( i=0; i<LARGE_CONCURRENT_N; i++ )); do
    sudo ip netns exec testns timeout $((CLONE_READY_TIMEOUT + 60)) \
      nc -w $((CLONE_READY_TIMEOUT + 60)) "${PUBLIC_IP}" "${CLONE_SVC_PORT}" 2>/dev/null &
    NC_PIDS+=($!)
  done

  wait_for_pids "${glob}" "${LARGE_CONCURRENT_N}" $((CLONE_READY_TIMEOUT + 60)) || {
    local found; found=$(ls ${glob} 2>/dev/null | wc -l)
    warn "  Only ${found}/${LARGE_CONCURRENT_N} clones spawned within timeout"
  }

  local t_last_spawn; t_last_spawn=$(date '+%s%3N')
  local spawned; spawned=$(ls ${glob} 2>/dev/null | wc -l)
  local span_ms=$(( t_last_spawn - t_first_syn ))

  for pid in "${NC_PIDS[@]:-}"; do kill "$pid" 2>/dev/null || true; done
  NC_PIDS=()

  ok "  ${spawned}/${LARGE_CONCURRENT_N} clone(s) spawned  span=${span_ms}ms — nc dropped"

  local extra
  extra=$(printf '{"backend":"%s","requested":%d,"spawned":%d,"first_syn_ms":%d,"last_spawn_ms":%d,"span_ms":%d}' \
    "${backend}" "${LARGE_CONCURRENT_N}" "${spawned}" "${t_first_syn}" "${t_last_spawn}" "${span_ms}")

  wait_for_teardown || true
  save_metrics "${out_dir}/large_round_$(printf '%02d' "${round}")" "${backend}" "${extra}"
  stop_controller
  ok "Large round ${round} done  span=${span_ms}ms"
}



run_backend() {
  local backend="$1"
  local imm_dir="${RESULTS_DIR}/${backend}/immediate"
  local lrg_dir="${RESULTS_DIR}/${backend}/large"
  mkdir -p "${imm_dir}" "${lrg_dir}"

  step "nginx concurrent benchmark — backend=${backend}"
  build_backend "${backend}" || { warn "build_backend failed for ${backend} — skipping"; return 1; }

  for (( r=1; r<=ROUNDS; r++ )); do
    run_immediate_round "${backend}" "${r}" "${CONCURRENT_N}" "${imm_dir}" || true
  done

  if (( SKIP_LARGE == 0 )); then
    for (( r=1; r<=LARGE_ROUNDS; r++ )); do
      run_large_round "${backend}" "${r}" "${lrg_dir}" || true
    done
  else
    log "  Skipping large-batch rounds (--skip-large)"
  fi

  ok "backend=${backend} concurrent rounds complete"
}



generate_report() {
  {
    echo "========================================"
    echo " nginx Concurrent Benchmark Summary"
    echo " Date             : $(date)"
    echo " Backend          : ${BACKEND}"
    echo " Immediate rounds : ${ROUNDS} x ${CONCURRENT_N} clones"
    echo " Large rounds     : ${LARGE_ROUNDS} x ${LARGE_CONCURRENT_N} clones"
    echo " Idle timeout     : ${FLOW_IDLE_TIMEOUT}s"
    echo "========================================"
    for backend_dir in "${RESULTS_DIR}"/*/; do
      local b; b=$(basename "${backend_dir}")
      local imm_metrics lrg_metrics
      imm_metrics=$(find "${backend_dir}immediate" -name "*.metrics.jsonl" 2>/dev/null | wc -l)
      lrg_metrics=$(find "${backend_dir}large"     -name "*.metrics.jsonl" 2>/dev/null | wc -l)
      echo ""
      echo "  [${b}]"
      echo "    Immediate metrics files : ${imm_metrics}"
      echo "    Large-batch metrics     : ${lrg_metrics}"
    done
    echo ""
    echo " Full results -> ${RESULTS_DIR}"
    echo "========================================"
  } 2>&1 | tee "${SUMMARY_FILE}"
  ok "Summary -> ${SUMMARY_FILE}"
}



echo ""
echo "${C_BOLD}nginx Concurrent Benchmark${C_RST}"
echo "  Backend(s)       : ${BACKEND}"
echo "  Immediate rounds : ${ROUNDS} x ${CONCURRENT_N} clones"
echo "  Large rounds     : ${LARGE_ROUNDS} x ${LARGE_CONCURRENT_N} clones  $( (( SKIP_LARGE )) && echo '[SKIP]' || true)"
echo "  Idle timeout     : ${FLOW_IDLE_TIMEOUT}s"
echo "  Results          : ${RESULTS_DIR}"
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
ok "benchmark_concurrent_nginx.sh complete"
