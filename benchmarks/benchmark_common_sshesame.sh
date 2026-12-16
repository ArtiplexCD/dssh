#!/usr/bin/env bash
# sshesame helpers sourced by sshesame benchmark scripts.
# Do NOT execute directly.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

source "${SCRIPT_DIR}/benchmark_common.sh"

build_backend() {
  local backend="$1"

  if [[ "${backend}" == "docker" ]]; then
    log "Building Docker image (sshesame-docker:latest)..."
    make docker_sshesame_image
    ok "Docker sshesame image ready"
  fi

  if [[ "${backend}" == "podman" ]]; then
    log "Building Podman image (sshesame-podman:latest)..."
    make podman_sshesame_image
    ok "Podman sshesame image ready"
  fi

  if [[ "${backend}" == "firecracker" ]]; then
    log "Building Firecracker sshesame snapshot (takes ~2 min)..."
    make clean >/dev/null 2>&1 || true
    make namespace_setup >/dev/null 2>&1
    make firecracker_build_sshesame_rootfs
    make firecracker_parent  b
    make firecracker_snapshot b
    make firecracker_teardown b
    make namespace_cleanup >/dev/null 2>&1 || true
    if [[ ! -f "${ROOT_DIR}/snapshots/parent_sshesame.snap" || \
          ! -f "${ROOT_DIR}/snapshots/parent_sshesame.mem" ]]; then
      warn "Snapshot files not found — aborting Firecracker sshesame benchmark"
      return 1
    fi
    ok "Snapshot ready at ${ROOT_DIR}/snapshots/parent_sshesame.snap"
  fi
}

start_controller() {
  local backend="$1"
  local ctrl_log="${ROOT_DIR}/tmp/controller_${backend}.log"
  mkdir -p "${ROOT_DIR}/tmp"
  log "  Starting ${backend} sshesame controller..."

  if [[ "${backend}" == "firecracker" ]]; then
    nohup make firecracker_sshesame_controller >"${ctrl_log}" 2>&1 &
  elif [[ "${backend}" == "podman" ]]; then
    nohup make podman_sshesame_controller      >"${ctrl_log}" 2>&1 &
  else
    nohup make docker_sshesame_controller      >"${ctrl_log}" 2>&1 &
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
    docker)      echo "${ROOT_DIR}/tmp/docker_sshesame_clone_*.pid" ;;
    podman)      echo "${ROOT_DIR}/tmp/podman_sshesame_clone_*.pid" ;;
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
    docker ps -q --filter "name=_dc_"      2>/dev/null | grep -q . && active=1
    docker ps -q --filter "name=nginx_dc_" 2>/dev/null | grep -q . && active=1
    sudo podman ps -q --filter "name=_pc_"      2>/dev/null | grep -q . && active=1
    sudo podman ps -q --filter "name=nginx_pc_" 2>/dev/null | grep -q . && active=1
    [[ $active -eq 0 ]] && return 0
    sleep 1
  done
  warn "  Teardown did not complete within $(( FLOW_IDLE_TIMEOUT + 90 ))s"
  return 1
}
