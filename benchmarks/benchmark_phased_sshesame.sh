#!/usr/bin/env bash
# Stepped clone-count benchmark with sustained holds
#
# Usage:
#   make benchmark-sshesame-phased
#
# ARGS:
#   Optional. Example: ARGS="--backend firecracker --duration 600 --interval 10 --phases \"1 5 10 25\""

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$ROOT_DIR"
RESULTS_ROOT="${RESULTS_ROOT:-${ROOT_DIR}/results}"
source "${SCRIPT_DIR}/benchmark_common_sshesame.sh"


SESSION_DURATION=600
SAMPLE_INTERVAL=10
PHASES=(1 5 10 25)
KEEPALIVE_INTERVAL=5
SKIP_PHASES=""


while [[ $# -gt 0 ]]; do
  case "$1" in
    --backend)       BACKEND="$2";                       shift 2 ;;
    --duration)      SESSION_DURATION="$2";              shift 2 ;;
    --interval)      SAMPLE_INTERVAL="$2";               shift 2 ;;
    --phases)        read -ra PHASES <<< "$2";           shift 2 ;;
    --idle-timeout)  FLOW_IDLE_TIMEOUT="$2";             shift 2 ;;
    --public-ip)     PUBLIC_IP="$2";                     shift 2 ;;
    --skip-phases)   SKIP_PHASES="$2";                   shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done
export FLOW_IDLE_TIMEOUT


TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
RESULTS_DIR="${RESULTS_ROOT}/sshesame_phased_${TIMESTAMP}"
SUMMARY_FILE="${RESULTS_DIR}/summary.txt"
BENCH_LOG="${RESULTS_DIR}/benchmark.log"
mkdir -p "${RESULTS_DIR}"
exec > >(tee -a "${BENCH_LOG}") 2>&1

trap 'cleanup 0 || true' EXIT
trap 'cleanup 1' INT TERM


phase_skipped() {
  local n="$1"
  [[ -z "${SKIP_PHASES}" ]] && return 1
  local IFS=','
  for s in ${SKIP_PHASES}; do
    [[ "${s// /}" == "${n}" ]] && return 0
  done
  return 1
}


count_alive() {
  local backend="$1"
  local glob; glob="$(pid_glob "${backend}")"
  ls ${glob} 2>/dev/null | wc -l
}





sample_aggregate() {
  local csv_file="$1" label="$2" idx="$3" elapsed="$4" \
        n_req="$5" backend="$6"

  local n_alive; n_alive=$(count_alive "${backend}")


  local total_rss_kb=0
  case "${backend}" in
    firecracker)

      for pid_file in "${ROOT_DIR}"/tmp/clone_*.pid; do
        [[ -f "${pid_file}" ]] || continue
        local pid; pid=$(cat "${pid_file}" 2>/dev/null) || continue
        local rss; rss=$(awk '/^VmRSS/{print $2; exit}' "/proc/${pid}/status" 2>/dev/null || echo 0)
        (( total_rss_kb += rss )) || true
      done
      ;;
    docker)

      for pid_file in "${ROOT_DIR}"/tmp/docker_sshesame_clone_*.pid; do
        [[ -f "${pid_file}" ]] || continue
        local pid; pid=$(cat "${pid_file}" 2>/dev/null) || continue
        local rss; rss=$(awk '/^VmRSS/{print $2; exit}' "/proc/${pid}/status" 2>/dev/null || echo 0)
        (( total_rss_kb += rss )) || true
      done
      ;;
    podman)
      for pid_file in "${ROOT_DIR}"/tmp/podman_sshesame_clone_*.pid; do
        [[ -f "${pid_file}" ]] || continue
        local pid; pid=$(cat "${pid_file}" 2>/dev/null) || continue
        local rss; rss=$(awk '/^VmRSS/{print $2; exit}' "/proc/${pid}/status" 2>/dev/null || echo 0)
        (( total_rss_kb += rss )) || true
      done
      ;;
  esac

  local sys_avail_kb
  sys_avail_kb=$(awk '/^MemAvailable/{print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)

  printf '%s,%s,%d,%d,%d,%d,%d,%d\n' \
    "$(date '+%Y-%m-%dT%H:%M:%S')" \
    "${label}" \
    "${idx}" \
    "${elapsed}" \
    "${n_req}" \
    "${n_alive}" \
    "${total_rss_kb}" \
    "${sys_avail_kb}" \
    >> "${csv_file}"
}






run_phase() {
  local backend="$1" n_clones="$2" phase_dir="$3" csv_file="$4"
  local label="${n_clones}_clones"
  local target_port="${CLONE_SVC_PORT:-2222}"
  local OLD_FLOW_IDLE_TIMEOUT="${FLOW_IDLE_TIMEOUT}"


  FLOW_IDLE_TIMEOUT=$(( SESSION_DURATION + 60 ))
  export FLOW_IDLE_TIMEOUT
  log "  Effective flow idle timeout for this round: ${FLOW_IDLE_TIMEOUT}s"

  step "Phase ${label}: backend=${backend}  hold=${SESSION_DURATION}s  interval=${SAMPLE_INTERVAL}s"
  partial_reset
  make namespace_setup >/dev/null 2>&1
  start_controller "${backend}" || {
    warn "  Controller failed — skipping phase ${label}"
    FLOW_IDLE_TIMEOUT="${OLD_FLOW_IDLE_TIMEOUT}"
    export FLOW_IDLE_TIMEOUT
    return 1
  }
  setup_testns

  local glob; glob="$(pid_glob "${backend}")"


  local nc_timeout=$(( CLONE_READY_TIMEOUT + 30 ))
  NC_PIDS=()

  log "  Opening ${n_clones} simultaneous trigger connection(s) to ${PUBLIC_IP}:${target_port}..."
  for (( i=1; i<=n_clones; i++ )); do
    sudo ip netns exec testns \
      timeout "${nc_timeout}" \
      nc -w "${nc_timeout}" \
      "${PUBLIC_IP}" "${target_port}" \
      >/dev/null 2>&1 </dev/null &
    NC_PIDS+=($!)
    sleep 0.1
  done

  local t_first_syn; t_first_syn=$(date '+%s%3N')
  log "  Waiting for ${n_clones} clone(s) to spawn (timeout: $((CLONE_READY_TIMEOUT + 60))s)..."

  if ! wait_for_pids "${glob}" "${n_clones}" $(( CLONE_READY_TIMEOUT + 60 )); then
    local found; found=$(count_alive "${backend}")
    warn "  Only ${found}/${n_clones} clone(s) spawned — continuing with what we have"
  fi

  local t_last_spawn; t_last_spawn=$(date '+%s%3N')
  local n_alive; n_alive=$(count_alive "${backend}")
  local span_ms=$(( t_last_spawn - t_first_syn ))
  ok "  ${n_alive}/${n_clones} clone(s) alive  spawn_span=${span_ms}ms — holding for ${SESSION_DURATION}s"


  for pid in "${NC_PIDS[@]:-}"; do kill "$pid" 2>/dev/null || true; done
  NC_PIDS=()

  local t_start; t_start=$SECONDS
  local t_end=$(( t_start + SESSION_DURATION ))
  local sample_idx=1
  local next_sample=$(( t_start + SAMPLE_INTERVAL ))

  while (( SECONDS < t_end )); do
    local elapsed=$(( SECONDS - t_start ))

    if (( SECONDS >= next_sample )); then
      n_alive=$(count_alive "${backend}")
      sample_aggregate "${csv_file}" "${label}" "${sample_idx}" "${elapsed}" \
                       "${n_clones}" "${backend}"
      log "  [${elapsed}s/${SESSION_DURATION}s] ${n_alive}/${n_clones} clones alive"
      (( sample_idx++ )) || true
      (( next_sample += SAMPLE_INTERVAL )) || true
    fi

    sleep 1
  done

  local final_elapsed=$(( SECONDS - t_start ))
  n_alive=$(count_alive "${backend}")
  sample_aggregate "${csv_file}" "${label}" "${sample_idx}" "${final_elapsed}" \
                   "${n_clones}" "${backend}"
  log "  Hold complete — ${n_alive}/${n_clones} clones still alive at ${final_elapsed}s"

  local extra
  extra=$(printf \
    '{"backend":"%s","n_requested":%d,"n_alive_at_end":%d,"span_ms":%d,"session_duration_s":%d,"sample_interval_s":%d}' \
    "${backend}" "${n_clones}" "${n_alive}" "${span_ms}" "${SESSION_DURATION}" "${SAMPLE_INTERVAL}")

  save_metrics "${phase_dir}" "${backend}" "${extra}"

  log "  Explicitly tearing down phase resources..."
  stop_controller
  partial_reset

  FLOW_IDLE_TIMEOUT="${OLD_FLOW_IDLE_TIMEOUT}"
  export FLOW_IDLE_TIMEOUT

  ok "Phase ${label} done"
}



run_backend() {
  local backend="$1"
  local backend_dir="${RESULTS_DIR}/${backend}"
  mkdir -p "${backend_dir}"

  local csv_file="${backend_dir}/phase_aggregate.csv"

  echo "timestamp,phase_label,sample_index,elapsed_s,n_requested,n_alive,fc_total_rss_kb,system_mem_available_kb" \
    > "${csv_file}"

  step "sshesame Phased benchmark — backend=${backend}  phases=(${PHASES[*]})  duration=${SESSION_DURATION}s"
  build_backend "${backend}" || {
    warn "build_backend failed for ${backend} — skipping all phases"
    return 1
  }

  for count in "${PHASES[@]}"; do
    if phase_skipped "${count}"; then
      log "Skipping phase ${count} (--skip-phases)"
      continue
    fi

    local phase_dir="${backend_dir}/phase_${count}_clones"
    mkdir -p "${phase_dir}"

    run_phase "${backend}" "${count}" "${phase_dir}" "${csv_file}" || true

    log "Inter-phase rest: 15s ..."
    sleep 15
  done

  ok "backend=${backend} all phases complete"
  log "  Aggregate CSV -> ${csv_file}"
}



generate_report() {
  {
    echo "========================================"
    echo " sshesame Phased Load Benchmark Summary"
    echo " Date             : $(date)"
    echo " Backend(s)       : ${BACKEND}"
    echo " Phases (clones)  : ${PHASES[*]}"
    echo " Session duration : ${SESSION_DURATION}s per phase"
    echo " Sample interval  : ${SAMPLE_INTERVAL}s"
    echo " Idle timeout     : ${FLOW_IDLE_TIMEOUT}s"
    echo " Keepalive write  : every ${KEEPALIVE_INTERVAL}s"
    echo "========================================"

    for backend_dir in "${RESULTS_DIR}"/*/; do
      [[ -d "${backend_dir}" ]] || continue
      local b; b=$(basename "${backend_dir}")
      [[ "${b}" == "csv_"* ]] && continue

      echo ""
      echo "  [${b}]"

      local csv_file="${backend_dir}/phase_aggregate.csv"
      if [[ -f "${csv_file}" ]]; then
        echo "    Aggregate CSV : ${csv_file}"
      fi

      for phase_dir in "${backend_dir}"phase_*/; do
        [[ -d "${phase_dir}" ]] || continue
        local phase_label; phase_label=$(basename "${phase_dir}")
        local n_jsonl; n_jsonl=$(find "${phase_dir}" -name "*.metrics.jsonl" | wc -l)
        local ann="${phase_dir}/annotations.json"
        local ann_str=""
        if [[ -f "${ann}" ]]; then
          ann_str=$(python3 -c "
import json, sys
d = json.load(open('${ann}'))
print(f\"n_requested={d.get('n_requested','?')}  n_alive_at_end={d.get('n_alive_at_end','?')}  span_ms={d.get('span_ms','?')}\")
" 2>/dev/null || echo "")
        fi
        echo "    ${phase_label}: ${n_jsonl} metrics file(s)  ${ann_str}"
      done


    done

    echo ""
    echo " Full results : ${RESULTS_DIR}"
    echo "========================================"
  } 2>&1 | tee "${SUMMARY_FILE}"
  ok "Summary -> ${SUMMARY_FILE}"
}



echo ""
echo "${C_BOLD}sshesame Phased Load Benchmark${C_RST}"
echo "  Backend(s)       : ${BACKEND}"
echo "  Phases (clones)  : ${PHASES[*]}"
echo "  Session duration : ${SESSION_DURATION}s per phase"
echo "  Sample interval  : ${SAMPLE_INTERVAL}s"
echo "  Keepalive write  : every ${KEEPALIVE_INTERVAL}s"
echo "  Idle timeout     : ${FLOW_IDLE_TIMEOUT}s"
echo "  Estimated time   : ~$(( (SESSION_DURATION + 15) * ${#PHASES[@]} / 60 )) min per backend"
echo "  Results          : ${RESULTS_DIR}"
echo ""

case "${BACKEND}" in
  firecracker) run_backend firecracker ;;
  docker)      run_backend docker      ;;
  podman)      run_backend podman      ;;
  all)         run_backend firecracker; run_backend docker; run_backend podman ;;
  *) echo "Unknown backend: ${BACKEND}" >&2; exit 1 ;;
esac

generate_report
echo ""
ok "benchmark_phased_sshesame.sh complete"
