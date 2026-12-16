#!/usr/bin/env bash
# shared helpers sourced by all benchmark scripts.
# Do NOT execute directly.


if command -v tput >/dev/null 2>&1; then
  C_GRN="$(tput setaf 2)"; C_YLW="$(tput setaf 3)"
  C_BLU="$(tput setaf 4)"; C_RED="$(tput setaf 1)"
  C_BOLD="$(tput bold)";   C_RST="$(tput sgr0)"
else
  C_GRN=""; C_YLW=""; C_BLU=""; C_RED=""; C_BOLD=""; C_RST=""
fi

step() { echo -e "\n${C_BOLD}${C_BLU}==> $*${C_RST}"; }
ok()   { echo -e "${C_GRN}[ OK ]${C_RST} $*"; }
warn() { echo -e "${C_YLW}[WARN]${C_RST} $*"; }
fail() { echo -e "${C_RED}[FAIL]${C_RST} $*"; }
log()  { echo "[$(date '+%H:%M:%S')] $*"; }

BACKEND="${BACKEND:-all}"
FLOW_IDLE_TIMEOUT="${FLOW_IDLE_TIMEOUT:-15}"
CLONE_READY_TIMEOUT="${CLONE_READY_TIMEOUT:-60}"
PUBLIC_IP="${PUBLIC_IP:-192.168.1.10}"
PHASE_DATA_INTERVAL="${PHASE_DATA_INTERVAL:-3}"

export FLOW_IDLE_TIMEOUT CLONE_READY_TIMEOUT

CTRL_PID=""
NC_PIDS=()
KA_SENDER_PID=""

cleanup() {
  trap - EXIT INT TERM
  local interrupted="${1:-0}"
  [[ "$interrupted" == "1" ]] && { echo ""; warn "Interrupted — cleaning up..."; }

  [[ -n "$KA_SENDER_PID" ]] && { kill "$KA_SENDER_PID" 2>/dev/null || true; KA_SENDER_PID=""; }
  for pid in "${NC_PIDS[@]:-}"; do kill "$pid" 2>/dev/null || true; done
  NC_PIDS=()

  if [[ -n "$CTRL_PID" ]]; then
    kill "$CTRL_PID" 2>/dev/null || true
    CTRL_PID=""
  fi
  pkill -f "osken-manager controller.py" 2>/dev/null || true
  make clean >/dev/null 2>&1 || true

  if [[ "$interrupted" == "1" ]]; then
    warn "Cleanup complete."
    exit 130
  fi
  return 0
}

partial_reset() {
  log "  Partial reset (preserving snapshots)..."
  [[ -n "$KA_SENDER_PID" ]] && { kill "$KA_SENDER_PID" 2>/dev/null || true; KA_SENDER_PID=""; }
  for pid in "${NC_PIDS[@]:-}"; do kill "$pid" 2>/dev/null || true; done
  NC_PIDS=()

  if [[ -n "$CTRL_PID" ]]; then
    kill "$CTRL_PID" 2>/dev/null || true
    CTRL_PID=""
  fi
  pkill -f "osken-manager controller.py" 2>/dev/null || true

  sudo -E bash scripts/firecracker_teardown.sh all >/dev/null 2>&1 || true
  sudo -E bash scripts/docker_teardown.sh      all >/dev/null 2>&1 || true
  HN_SER=sshesame sudo -E bash scripts/docker_teardown.sh all >/dev/null 2>&1 || true
  HN_SER=nginx    sudo -E bash scripts/docker_teardown.sh all >/dev/null 2>&1 || true
  sudo -E bash scripts/podman_teardown.sh      all >/dev/null 2>&1 || true
  HN_SER=sshesame sudo -E bash scripts/podman_teardown.sh all >/dev/null 2>&1 || true
  HN_SER=nginx    sudo -E bash scripts/podman_teardown.sh all >/dev/null 2>&1 || true
  make namespace_cleanup >/dev/null 2>&1 || true
  sudo rm -rf "${ROOT_DIR}/tmp" 2>/dev/null || true
  sleep 1
}

start_controller() {
  local backend="$1"
  local ctrl_log="${ROOT_DIR}/tmp/controller_${backend}.log"
  mkdir -p "${ROOT_DIR}/tmp"
  log "  Starting ${backend} controller..."

  if [[ "${backend}" == "firecracker" ]]; then
    nohup make firecracker_cowrie_controller >"${ctrl_log}" 2>&1 &
  elif [[ "${backend}" == "podman" ]]; then
    nohup make podman_cowrie_controller      >"${ctrl_log}" 2>&1 &
  else
    nohup make docker_cowrie_controller      >"${ctrl_log}" 2>&1 &
  fi
  CTRL_PID=$!

  local deadline=$(( SECONDS + 30 ))
  while (( SECONDS < deadline )); do
    grep -q "Installing table-miss flow" "${ctrl_log}" 2>/dev/null && { ok "  Controller connected"; return 0; }
    kill -0 "$CTRL_PID" 2>/dev/null || { warn "  Controller process died — check ${ctrl_log}"; return 1; }
    sleep 0.5
  done
  warn "  Controller did not connect within 30 s — check ${ctrl_log}"
  return 1
}

setup_testns() {
  log "  Setting up testns..."
  if ! make namespace_test 2>&1 | tee -a "${BENCH_LOG}" | grep -v '^$' | tail -3; then
    warn "  make namespace_test returned non-zero"
  fi
  if ! ip netns list 2>/dev/null | awk '{print $1}' | grep -qx "testns"; then
    warn "  testns does not exist after namespace_test — trigger may fail"
    return 1
  fi
  ok "  testns ready"
}

pid_glob() {
  local backend="$1"
  case "${backend}" in
    firecracker) echo "${ROOT_DIR}/tmp/clone_*.pid" ;;
    docker)      echo "${ROOT_DIR}/tmp/docker*clone_*.pid" ;;
    podman)      echo "${ROOT_DIR}/tmp/podman*clone_*.pid" ;;
    *)           echo "${ROOT_DIR}/tmp/clone_*.pid" ;;
  esac
}

wait_for_pids() {
  local pattern="$1" count="${2:-1}" timeout="${3:-90}"
  local deadline=$(( SECONDS + timeout ))
  while (( SECONDS < deadline )); do
    local found; found=$(ls ${pattern} 2>/dev/null | wc -l)
    (( found >= count )) && return 0
    sleep 0.5
  done
  return 1
}

wait_for_teardown() {
  local deadline=$(( SECONDS + FLOW_IDLE_TIMEOUT + 90 ))
  while (( SECONDS < deadline )); do
    local active=0
  ls "${ROOT_DIR}/tmp"/clone_*.pid                >/dev/null 2>&1 && active=1
  ls "${ROOT_DIR}/tmp"/docker*clone_*.pid         >/dev/null 2>&1 && active=1
  ls "${ROOT_DIR}/tmp"/podman*clone_*.pid         >/dev/null 2>&1 && active=1
  ls "${ROOT_DIR}/tmp"/docker_nginx_clone_*.pid   >/dev/null 2>&1 && active=1
  ls "${ROOT_DIR}/tmp"/podman_nginx_clone_*.pid   >/dev/null 2>&1 && active=1
  ip netns list 2>/dev/null | grep -qE '^fc[0-9]+'              && active=1
  docker ps -q --filter "name=_dc_"     2>/dev/null | grep -q . && active=1
  docker ps -q --filter "name=nginx_dc_" 2>/dev/null | grep -q . && active=1
  sudo podman ps -q --filter "name=_pc_"     2>/dev/null | grep -q . && active=1
  sudo podman ps -q --filter "name=nginx_pc_" 2>/dev/null | grep -q . && active=1
    [[ $active -eq 0 ]] && return 0
    sleep 1
  done
  warn "  Teardown did not complete within $(( FLOW_IDLE_TIMEOUT + 90 ))s"
  return 1
}

save_metrics() {
  local round_dir="$1" backend="${2:-unknown}" extra="${3:-}"
  mkdir -p "${round_dir}"
  cp "${ROOT_DIR}/tmp/"*.metrics.jsonl "${round_dir}/" 2>/dev/null || true
  local ctrl_log="${ROOT_DIR}/tmp/controller_${backend}.log"
  [[ -f "${ctrl_log}" ]] && cp "${ctrl_log}" "${round_dir}/controller.log" || true
  [[ -n "${extra}" ]] && echo "${extra}" > "${round_dir}/annotations.json"
  local saved; saved=$(ls "${round_dir}"/*.metrics.jsonl 2>/dev/null | wc -l)
  log "  Saved ${saved} metrics file(s) to ${round_dir}"
}

dump_ctrl_log() {
  local backend="$1"
  local ctrl_log="${ROOT_DIR}/tmp/controller_${backend}.log"
  if [[ -f "${ctrl_log}" ]]; then
    warn "  Last 20 lines of controller log (${ctrl_log}):"
    tail -n 20 "${ctrl_log}" | sed 's/^/    /' >&2
  else
    warn "  Controller log not found: ${ctrl_log}"
  fi
}

stop_controller() {
  if [[ -n "$CTRL_PID" ]]; then kill "$CTRL_PID" 2>/dev/null || true; CTRL_PID=""; fi
  pkill -f "osken-manager controller.py" 2>/dev/null || true
  sleep 1
}

build_backend() {
  local backend="$1"

  if [[ "${backend}" == "docker" ]]; then
    log "Building Docker image (cowrie:latest)..."
    make docker_cowrie_image
    ok "Docker image ready"
  fi

  if [[ "${backend}" == "podman" ]]; then
    log "Building Podman image (cowrie-podman:latest)..."
    make podman_cowrie_image
    ok "Podman image ready"
  fi

  if [[ "${backend}" == "firecracker" ]]; then
    log "Building Firecracker snapshot (takes ~2 min)..."
    make clean >/dev/null 2>&1 || true
    make namespace_setup >/dev/null 2>&1
    make firecracker_parent a
    make firecracker_snapshot a
    make firecracker_teardown a
    make namespace_cleanup >/dev/null 2>&1 || true
    if [[ ! -f "${ROOT_DIR}/snapshots/parent_cowrie.snap" || \
          ! -f "${ROOT_DIR}/snapshots/parent_cowrie.mem" ]]; then
      warn "Snapshot files not found — aborting Firecracker benchmark"
      return 1
    fi
    ok "Snapshot ready at ${ROOT_DIR}/snapshots/parent_cowrie.snap"
  fi
}

_FIFO_SENDER_PID=""
_FIFO_NC_PID=""

open_fifo_nc() {
  local _fifo="$1" duration="$2" interval="$3" _nc_timeout="$4"
  local key="${ROOT_DIR}/tmp/bench_ssh_key"
  [[ -f "${key}" ]] || ssh-keygen -t ed25519 -f "${key}" -N '' -q 2>/dev/null

  _FIFO_SENDER_PID=""
  (
    _ssh_child=""
    trap '[[ -n "$_ssh_child" ]] && kill "$_ssh_child" 2>/dev/null; exit' TERM INT
    local t_end=$(( SECONDS + duration ))
    while (( SECONDS < t_end )); do
      sudo ip netns exec testns \
        ssh -i "${key}" \
          -o StrictHostKeyChecking=no \
          -o UserKnownHostsFile=/dev/null \
          -o BatchMode=yes \
          -o ServerAliveInterval="${interval}" \
          -o ServerAliveCountMax=99999 \
          -o ConnectTimeout=10 \
          -p 2222 \
          root@"${PUBLIC_IP}" \
          "sleep ${duration}" 2>/dev/null &
      _ssh_child=$!
      wait "$_ssh_child" 2>/dev/null; rc=$?
      _ssh_child=""
      (( rc == 0 )) && break
      sleep 2
    done
  ) &
  _FIFO_NC_PID=$!
}