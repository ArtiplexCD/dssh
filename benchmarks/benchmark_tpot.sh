#!/usr/bin/env bash
# T-Pot Cowrie baseline benchmark
#
# Usage:
#   make benchmark-tpot
#
# ARGS:
#   Optional. Example: ARGS="--rounds 5 --duration 60 --interval 2"

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$ROOT_DIR"
RESULTS_ROOT="${RESULTS_ROOT:-${ROOT_DIR}/results}"
source "${SCRIPT_DIR}/benchmark_common.sh"

ROUNDS=5
DURATION=60
INTERVAL=2
TPOT_PORT=2222
TPOT_IMAGE="${TPOT_IMAGE:-ghcr.io/telekom-security/cowrie:24.04.1}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rounds)   ROUNDS="$2";    shift 2 ;;
    --duration) DURATION="$2";  shift 2 ;;
    --interval) INTERVAL="$2";  shift 2 ;;
    --port)     TPOT_PORT="$2"; shift 2 ;;
    --image)    TPOT_IMAGE="$2";shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done




if ss -tlnp 2>/dev/null | grep -q ":${TPOT_PORT} "; then
  echo ""
  echo "ERROR: Port ${TPOT_PORT} is already open on this host before the benchmark started."
  echo ""
  echo "  This would corrupt every startup measurement (~300ms instead of the real true value)"
  echo "  because the readiness check sees the pre-existing listener and reports 'ready' immediately."
  echo ""
  echo "  What is using the port:"
  sudo ss -tlnp | grep ":${TPOT_PORT} " || true
  echo ""
  echo "  To fix:"
  echo "    docker rm -f tpot_probe 2>/dev/null || true
  echo "    docker ps | grep ${TPOT_PORT}
  echo "    docker stop <container-id>"
  echo "    sudo systemctl stop tpot
  echo ""
  exit 1
fi

TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
RESULTS_DIR="${RESULTS_ROOT}/tpot_${TIMESTAMP}"
mkdir -p "${RESULTS_DIR}"
BENCH_LOG="${RESULTS_DIR}/benchmark.log"
exec > >(tee -a "${BENCH_LOG}") 2>&1

tpot_cleanup() {
  docker stop tpot_cowrie_bench 2>/dev/null || true
  docker rm   tpot_cowrie_bench 2>/dev/null || true
  kill "${COLLECTOR_PID:-}" 2>/dev/null || true
  rm -f "${ROOT_DIR}/tmp/"*.metrics.jsonl
}
trap 'tpot_cleanup' EXIT INT TERM


step "Pulling ${TPOT_IMAGE}..."
docker pull "${TPOT_IMAGE}"
ok "Image ready"


run_tpot_round() {
  local round="$1"
  local out_dir="${RESULTS_DIR}/round_$(printf '%02d' "${round}")"
  mkdir -p "${out_dir}" "${ROOT_DIR}/tmp"

  rm -f "${ROOT_DIR}/tmp/"*.metrics.jsonl


  if nc -z 127.0.0.1 "${TPOT_PORT}" 2>/dev/null; then
    warn "  Round ${round}: port ${TPOT_PORT} still open at round start — skipping (stale container?)"
    return 1
  fi

  log "Round ${round}: starting T-Pot Cowrie..."
  local t_start; t_start=$(date '+%s%3N')

  local CID
  CID=$(docker run -d \
    --name tpot_cowrie_bench \
    -p "${TPOT_PORT}:22" \
    -w /home/cowrie/cowrie \
    --tmpfs /tmp/cowrie:uid=2000,gid=2000,mode=1777 \
    --tmpfs /tmp/cowrie/data:uid=2000,gid=2000,mode=1777 \
    --tmpfs /home/cowrie/cowrie/etc:uid=2000,gid=2000,mode=0775 \
    "${TPOT_IMAGE}")

  sleep 1
  if ! docker ps --format '{{.Names}}' | grep -qx 'tpot_cowrie_bench'; then
    warn "  Round ${round}: container exited immediately"
    docker logs tpot_cowrie_bench || true
    docker rm -f tpot_cowrie_bench 2>/dev/null || true
    return 1
  fi

  local PID
  PID=$(docker inspect --format '{{.State.Pid}}' "${CID}")





  local deadline=$(( SECONDS + 60 ))
  local ready=0
  while (( SECONDS < deadline )); do
    if timeout 1 bash -c \
        "exec 3<>/dev/tcp/127.0.0.1/${TPOT_PORT}; IFS= read -r -t 1 banner <&3; [[ \$banner == SSH* ]]" \
        2>/dev/null; then
      ready=1; break
    fi
    sleep 0.2
  done
  local t_ready; t_ready=$(date '+%s%3N')
  local startup_ms=$(( t_ready - t_start ))

  if (( ready == 0 )); then
    warn "  Round ${round}: Cowrie did not accept SSH within 60s — skipping"
    echo "[diag] docker ps -a:"
    docker ps -a --filter "name=tpot_cowrie_bench" || true
    echo "[diag] docker logs:"
    docker logs --tail 200 tpot_cowrie_bench || true
    echo "[diag] listeners inside container:"
    docker exec tpot_cowrie_bench ss -tlnp || true
    docker stop tpot_cowrie_bench 2>/dev/null || true
    docker rm   tpot_cowrie_bench 2>/dev/null || true
    return 1
  fi
  ok "  SSH accepted in ${startup_ms}ms (PID=${PID})"


  local clone_id; clone_id="tpot_$(printf '%03d' "${round}")"
  python3 "${SCRIPT_DIR}/tpot_collector.py" \
    --pid "${PID}" \
    --clone-id "${clone_id}" \
    --duration "${DURATION}" \
    --interval "${INTERVAL}" \
    --out-dir  "${ROOT_DIR}/tmp/" \
    --technology tpot \
    --boot-ms "${startup_ms}" &
  COLLECTOR_PID=$!

  wait "${COLLECTOR_PID}" || true
  COLLECTOR_PID=""


  docker stop tpot_cowrie_bench 2>/dev/null || true
  docker rm   tpot_cowrie_bench 2>/dev/null || true


  local extra
  extra=$(printf '{"backend":"tpot","startup_ms":%d,"duration_s":%d}' \
    "${startup_ms}" "${DURATION}")
  save_metrics "${out_dir}" "tpot" "${extra}"
  rm -f "${ROOT_DIR}/tmp/"*.metrics.jsonl
  ok "Round ${round} done — startup_ms=${startup_ms}"
}


step "T-Pot Cowrie Benchmark  rounds=${ROUNDS}  duration=${DURATION}s"
for (( r=1; r<=ROUNDS; r++ )); do
  run_tpot_round "${r}" || true
done

echo "========================================"
echo " T-Pot Benchmark Complete"
echo " Results: ${RESULTS_DIR}"
echo " Run:  python3 -m metrics.report ${RESULTS_DIR}/"
echo "========================================"
