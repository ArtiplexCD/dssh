#!/usr/bin/env bash
# Run all benchmarks in sequence
#
# Usage:
#   make benchmark-all
#
# ARGS:
#   Optional. Example: ARGS="--backend firecracker --rounds 10 --long-duration 300"

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$ROOT_DIR"
RESULTS_ROOT="${RESULTS_ROOT:-${ROOT_DIR}/results}"

if command -v tput >/dev/null 2>&1; then
  C_GRN="$(tput setaf 2)"; C_BLU="$(tput setaf 4)"
  C_BOLD="$(tput bold)";   C_RST="$(tput sgr0)"
else
  C_GRN=""; C_BLU=""; C_BOLD=""; C_RST=""
fi
step() { echo -e "\n${C_BOLD}${C_BLU}==> $*${C_RST}"; }
ok()   { echo -e "${C_GRN}[ OK ]${C_RST} $*"; }
log()  { echo "[$(date '+%H:%M:%S')] $*"; }

BACKEND="all"
PASS_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --backend) BACKEND="$2"; PASS_ARGS+=("$1" "$2"); shift 2 ;;
    *)         PASS_ARGS+=("$1"); shift ;;
  esac
done

TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
mkdir -p "${RESULTS_ROOT}"
ALL_LOG="${RESULTS_ROOT}/all_${TIMESTAMP}.log"

SCRIPTS=(
  benchmark_single.sh
  benchmark_concurrent.sh
  benchmark_sustained.sh
  benchmark_phased.sh
)

{
  echo ""
  echo "${C_BOLD}Running all benchmarks${C_RST}"
  echo "  Backend  : ${BACKEND}"
  echo "  Extra    : ${PASS_ARGS[*]:-none}"
  echo "  Log      : ${ALL_LOG}"
  echo ""

  FAILED=()

  for script in "${SCRIPTS[@]}"; do
    step "Starting ${script}"
    if bash "${SCRIPT_DIR}/${script}" "${PASS_ARGS[@]}"; then
      ok "${script} complete"
    else
      echo "[WARN] ${script} exited with non-zero status — continuing"
      FAILED+=("${script}")
    fi
    echo ""
  done

  echo "========================================"
  echo " All benchmarks done"
  echo " Finished : $(date)"
  if [[ ${#FAILED[@]} -eq 0 ]]; then
    ok "All scripts passed"
  else
    echo "[WARN] The following scripts reported errors:"
    for f in "${FAILED[@]}"; do echo "  - ${f}"; done
  fi
  echo " Individual results : ${RESULTS_ROOT}/"
  echo " This log           : ${ALL_LOG}"
  echo "========================================"

} 2>&1 | tee "${ALL_LOG}"