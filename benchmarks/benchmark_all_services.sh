#!/usr/bin/env bash
# Run all services across all backends and modes
#
# Usage:
#   make benchmark-all-services
#
# ARGS:
#   Optional. Example: ARGS="--backend firecracker --rounds 10 --idle-timeout 20 --skip-long"

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$ROOT_DIR"
RESULTS_ROOT="${RESULTS_ROOT:-${ROOT_DIR}/results}"

if command -v tput >/dev/null 2>&1; then
  C_GRN="$(tput setaf 2)"; C_YLW="$(tput setaf 3)"
  C_BLU="$(tput setaf 4)"; C_BOLD="$(tput bold)"; C_RST="$(tput sgr0)"
else
  C_GRN=""; C_YLW=""; C_BLU=""; C_BOLD=""; C_RST=""
fi

step() { echo -e "\n${C_BOLD}${C_BLU}════════════════════════════════════════${C_RST}"; \
         echo -e "${C_BOLD}${C_BLU}  $*${C_RST}"; \
         echo -e "${C_BOLD}${C_BLU}════════════════════════════════════════${C_RST}"; }
ok()   { echo -e "${C_GRN}[ OK ]${C_RST} $*"; }
warn() { echo -e "${C_YLW}[WARN]${C_RST} $*"; }
log()  { echo "[$(date '+%H:%M:%S')] $*"; }

BACKEND="all"
SKIP_COWRIE=0
SKIP_SSHESAME=0
SKIP_NGINX=0
SKIP_TPOT=0
USER_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --backend)        BACKEND="$2"; USER_ARGS+=("$1" "$2"); shift 2 ;;
    --skip-cowrie)    SKIP_COWRIE=1;    shift ;;
    --skip-sshesame)  SKIP_SSHESAME=1;  shift ;;
    --skip-nginx)     SKIP_NGINX=1;     shift ;;
    --skip-tpot)      SKIP_TPOT=1;      shift ;;
    *)                USER_ARGS+=("$1"); shift ;;
  esac
done

supports_flag() {
  local mode="$1" flag="$2"
  case "${mode}:${flag}" in
    single:--backend|single:--rounds|single:--idle-timeout|single:--public-ip)
      return 0 ;;

    concurrent:--backend|concurrent:--rounds|concurrent:--concurrent-n|concurrent:--large-rounds|concurrent:--large-n|concurrent:--idle-timeout|concurrent:--public-ip|concurrent:--skip-large)
      return 0 ;;

    sustained:--backend|sustained:--keepalive-rounds|sustained:--long-rounds|sustained:--long-duration|sustained:--idle-timeout|sustained:--keepalive-mult|sustained:--keepalive-interval|sustained:--public-ip|sustained:--skip-keepalive|sustained:--skip-long-session)
      return 0 ;;

    phased:--backend|phased:--duration|phased:--interval|phased:--phases|phased:--idle-timeout|phased:--public-ip|phased:--skip-phases)
      return 0 ;;
  esac
  return 1
}

build_args_for_mode() {
  local mode="$1"
  FILTERED_ARGS=()

  local idx=0
  while (( idx < ${#USER_ARGS[@]} )); do
    local flag="${USER_ARGS[idx]}"

    [[ "${flag}" == "--skip-long" ]] && flag="--skip-long-session"

    case "${flag}" in
      --backend|--rounds|--concurrent-n|--large-rounds|--large-n|--idle-timeout|--public-ip|--keepalive-rounds|--long-rounds|--long-duration|--keepalive-mult|--keepalive-interval|--duration|--interval|--phases|--skip-phases)
        if supports_flag "${mode}" "${flag}"; then
          if (( idx + 1 < ${#USER_ARGS[@]} )); then
            FILTERED_ARGS+=("${flag}" "${USER_ARGS[idx+1]}")
          fi
        fi
        (( idx += 2 ))
        ;;

      --skip-large|--skip-keepalive|--skip-long-session)
        if supports_flag "${mode}" "${flag}"; then
          FILTERED_ARGS+=("${flag}")
        fi
        (( idx += 1 ))
        ;;

      *)
        (( idx += 1 ))
        ;;
    esac
  done
}

TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
mkdir -p "${RESULTS_ROOT}"
ALL_LOG="${RESULTS_ROOT}/all_services_${TIMESTAMP}.log"

run_script() {
  local label="$1" script="$2"
  local mode="$3"
  shift 3

  build_args_for_mode "${mode}"

  step "${label}"
  if bash "${SCRIPT_DIR}/${script}" "${FILTERED_ARGS[@]}" "$@"; then
    ok "${script} complete"
    return 0
  else
    warn "${script} exited with non-zero status — continuing"
    FAILED+=("${label}")
    return 1
  fi
}

{
  echo ""
  echo "${C_BOLD}All-Services Benchmark${C_RST}"
  echo "  Backend(s)   : ${BACKEND}"
  echo "  Extra args   : ${USER_ARGS[*]:-none}"
  echo "  Skip cowrie  : $( (( SKIP_COWRIE ))   && echo yes || echo no)"
  echo "  Skip sshesame: $( (( SKIP_SSHESAME )) && echo yes || echo no)"
  echo "  Skip nginx   : $( (( SKIP_NGINX ))    && echo yes || echo no)"
  echo "  Skip tpot    : $( (( SKIP_TPOT ))     && echo yes || echo no)"
  echo "  Log          : ${ALL_LOG}"
  echo ""
  echo "  Services run in order: cowrie -> sshesame -> nginx -> tpot"
  echo "  Each service completes all modes before the next begins."
  echo ""

  FAILED=()

  if (( SKIP_COWRIE == 0 )); then
    log "Starting cowrie benchmarks..."
    run_script "cowrie — single"     "benchmark_single.sh"     "single"     || true
    run_script "cowrie — concurrent" "benchmark_concurrent.sh" "concurrent" || true
    run_script "cowrie — sustained"  "benchmark_sustained.sh"  "sustained"  || true
    run_script "cowrie — phased"     "benchmark_phased.sh"     "phased"     || true
  else
    log "Skipping cowrie benchmarks (--skip-cowrie)"
  fi

  if (( SKIP_SSHESAME == 0 )); then
    log "Starting sshesame benchmarks..."
    run_script "sshesame — single"     "benchmark_single_sshesame.sh"     "single"     || true
    run_script "sshesame — concurrent" "benchmark_concurrent_sshesame.sh" "concurrent" || true
    run_script "sshesame — sustained"  "benchmark_sustained_sshesame.sh"  "sustained"  || true
    run_script "sshesame — phased"     "benchmark_phased_sshesame.sh"     "phased"     || true
  else
    log "Skipping sshesame benchmarks (--skip-sshesame)"
  fi

  if (( SKIP_NGINX == 0 )); then
    log "Starting nginx benchmarks..."
    run_script "nginx — single"     "benchmark_single_nginx.sh"     "single"     || true
    run_script "nginx — concurrent" "benchmark_concurrent_nginx.sh" "concurrent" || true
    run_script "nginx — sustained"  "benchmark_sustained_nginx.sh"  "sustained"  || true
    run_script "nginx — phased"     "benchmark_phased_nginx.sh"     "phased"     || true
  else
    log "Skipping nginx benchmarks (--skip-nginx)"
  fi

  if (( SKIP_TPOT == 0 )); then
    log "Starting T-Pot Cowrie baseline benchmarks..."
    run_script "tpot — baseline" "benchmark_tpot.sh" "tpot" || true
  else
    log "Skipping T-Pot benchmarks (--skip-tpot)"
  fi

  echo ""
  echo "========================================"
  echo " All-services benchmark complete"
  echo " Finished : $(date)"
  if [[ ${#FAILED[@]} -eq 0 ]]; then
    ok "All scripts passed"
  else
    warn "The following stages reported errors:"
    for f in "${FAILED[@]}"; do echo "    - ${f}"; done
  fi
  echo ""
  echo " Results directory : ${RESULTS_ROOT}/"
  echo " This log          : ${ALL_LOG}"
  echo ""
  echo " Run the metrics report across all results:"
  echo "   python3 -m metrics.report ${RESULTS_ROOT}/"
  echo "========================================"

} 2>&1 | tee "${ALL_LOG}"
