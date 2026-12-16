#!/usr/bin/env bash
# nginx baseline helpers sourced by nginx benchmark scripts.
# Do NOT execute directly.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

source "${SCRIPT_DIR}/benchmark_common.sh"

CLONE_SVC_PORT=8080
export CLONE_SVC_PORT

build_backend() {
  local backend="$1"

  if [[ "${backend}" == "docker" ]]; then
    log "Building Docker image (nginx-baseline:latest)..."
    make docker_nginx_image
    ok "Docker nginx image ready"
  fi

  if [[ "${backend}" == "podman" ]]; then
    log "Building Podman image (nginx-baseline-podman:latest)..."
    make podman_nginx_image
    ok "Podman nginx image ready"
  fi

  if [[ "${backend}" == "firecracker" ]]; then
    log "Building Firecracker nginx snapshot (takes ~2 min)..."
    make clean >/dev/null 2>&1 || true
    make namespace_setup >/dev/null 2>&1
    if [[ ! -f "${ROOT_DIR}/images/nginx.ext4" ]]; then
      make firecracker_build_nginx_rootfs
    fi
    make firecracker_parent  c
    make firecracker_snapshot c
    make firecracker_teardown c
    make namespace_cleanup >/dev/null 2>&1 || true
    if [[ ! -f "${ROOT_DIR}/snapshots/parent_nginx.snap" || \
          ! -f "${ROOT_DIR}/snapshots/parent_nginx.mem" ]]; then
      warn "Snapshot files not found — aborting Firecracker nginx benchmark"
      return 1
    fi
    ok "Snapshot ready at ${ROOT_DIR}/snapshots/parent_nginx.snap"
  fi
}

start_controller() {
  local backend="$1"
  local ctrl_log="${ROOT_DIR}/tmp/controller_${backend}.log"
  mkdir -p "${ROOT_DIR}/tmp"
  log "  Starting ${backend} nginx controller..."

  if [[ "${backend}" == "firecracker" ]]; then
    nohup make firecracker_nginx_controller >"${ctrl_log}" 2>&1 &
  elif [[ "${backend}" == "podman" ]]; then
    nohup make podman_nginx_controller      >"${ctrl_log}" 2>&1 &
  else
    nohup make docker_nginx_controller      >"${ctrl_log}" 2>&1 &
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

pid_glob() {
  local backend="$1"
  case "${backend}" in
    firecracker) echo "${ROOT_DIR}/tmp/clone_*.pid" ;;
    docker)      echo "${ROOT_DIR}/tmp/docker_nginx_clone_*.pid" ;;
    podman)      echo "${ROOT_DIR}/tmp/podman_nginx_clone_*.pid" ;;
    *)           echo "${ROOT_DIR}/tmp/clone_*.pid" ;;
  esac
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

wait_for_teardown() {
  local deadline=$(( SECONDS + FLOW_IDLE_TIMEOUT + 90 ))
  while (( SECONDS < deadline )); do
    local active=0
    ls "${ROOT_DIR}/tmp"/clone_*.pid                  >/dev/null 2>&1 && active=1
    ls "${ROOT_DIR}/tmp"/docker*clone_*.pid           >/dev/null 2>&1 && active=1
    ls "${ROOT_DIR}/tmp"/podman*clone_*.pid           >/dev/null 2>&1 && active=1
    ls "${ROOT_DIR}/tmp"/docker_nginx_clone_*.pid     >/dev/null 2>&1 && active=1
    ls "${ROOT_DIR}/tmp"/podman_nginx_clone_*.pid     >/dev/null 2>&1 && active=1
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

open_fifo_nc() {
  local _fifo="$1" duration="$2" interval="$3" _nc_timeout="$4"

  _FIFO_SENDER_PID=""
  (
    local t_end=$(( SECONDS + duration ))
    while (( SECONDS < t_end )); do
      sudo ip netns exec testns \
        curl -s --max-time 5 --connect-timeout 5 \
          "http://${PUBLIC_IP}:${CLONE_SVC_PORT}/" >/dev/null 2>&1 || true
      sleep "${interval}"
    done
  ) &
  _FIFO_NC_PID=$!
}
