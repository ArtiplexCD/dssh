#!/usr/bin/env bash
set -euo pipefail

if [ $# -ne 1 ]; then
  echo "Usage: podman_teardown.sh <clone_id|all>" >&2
  exit 1
fi

TARGET="$1"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="${ROOT_DIR}/tmp"

VETH_NET_CLASS="${VETH_NET_CLASS:-10}"
CA_NET_CLASS="${CA_NET_CLASS:-192.168}"
OVS_DB_SOCK="${OVS_DB_SOCK:-unix:/var/run/openvswitch-hn/db.sock}"
HN_SER="${HN_SER:-cowrie}"

case "${HN_SER}" in
  sshesame)
    CONTAINER_PREFIX="sshesame_pc"
    INDEX_FILE="${STATE_DIR}/podman_sshesame_clone_index"
    CID_PREFIX="podman_sshesame_clone"
    ;;
  nginx)
    CONTAINER_PREFIX="nginx_pc"
    INDEX_FILE="${STATE_DIR}/podman_nginx_clone_index"
    CID_PREFIX="podman_nginx_clone"
    ;;
  cowrie|*)
    CONTAINER_PREFIX="cowrie_pc"
    INDEX_FILE="${STATE_DIR}/podman_clone_index"
    CID_PREFIX="podman_clone"
    ;;
esac

echo "[+] podman_teardown: service=${HN_SER}  target=${TARGET}"

calc_clone_address() {
  local idx="$1"
  local octet2=$(( idx / 30 ))
  local octet3=$(( (idx % 30) * 8 ))
  echo "${CA_NET_CLASS}.${octet2}.$((octet3 + 3))"
}

teardown_one() {
  local id_padded="$1"
  local idx
  idx=$(( 10#${id_padded} - 1 ))

  local container_name="${CONTAINER_PREFIX}_${id_padded}"
  local veth_host="pveth$((idx + 1))"
  local ca_ip
  ca_ip=$(calc_clone_address "${idx}")

  echo "[+] Tearing down Podman clone ${id_padded} (container: ${container_name})"

  sudo podman stop "${container_name}" 2>/dev/null || true
  sudo podman rm   "${container_name}" 2>/dev/null || true

  sudo ip netns exec honeynet \
    ovs-vsctl --db="${OVS_DB_SOCK}" --if-exists del-port br0 "${veth_host}" 2>/dev/null || true
  sudo ip netns exec honeynet ip link delete "${veth_host}" 2>/dev/null || true

  sudo ip route del "${ca_ip}/32" 2>/dev/null || true

  rm -f "${STATE_DIR}/${CID_PREFIX}_${id_padded}.pid" \
        "${STATE_DIR}/${CID_PREFIX}_${id_padded}.cid" \
        2>/dev/null || true

  echo "[+] Podman clone ${id_padded} (${HN_SER}) torn down."
}

if [ "${TARGET}" = "all" ]; then
  echo "[+] Tearing down all Podman ${HN_SER} clones..."

  for pid_file in "${STATE_DIR}"/${CID_PREFIX}_*.pid; do
    [ -e "${pid_file}" ] || continue
    id_padded=$(basename "${pid_file}" .pid | sed "s/^${CID_PREFIX}_//")
    teardown_one "${id_padded}" || true
  done

  while IFS= read -r name; do
    [ -z "${name}" ] && continue
    id_padded="${name#${CONTAINER_PREFIX}_}"
    if [ ! -f "${STATE_DIR}/${CID_PREFIX}_${id_padded}.pid" ]; then
      teardown_one "${id_padded}" 2>/dev/null || true
    fi
  done < <(sudo podman ps -a --format '{{.Names}}' \
             --filter "name=${CONTAINER_PREFIX}_" 2>/dev/null || true)

  echo 0 > "${INDEX_FILE}" 2>/dev/null || true
  echo "[+] All Podman ${HN_SER} clones torn down."
else
  id_padded="${TARGET}"
  if [[ "${TARGET}" =~ ^[0-9]+$ ]] && [ "${#TARGET}" -lt 3 ]; then
    id_padded=$(printf "%03d" "${TARGET}")
  fi

  if ! [[ "${id_padded}" =~ ^[0-9]{3}$ ]]; then
    echo "[!] Invalid clone_id '${TARGET}'. Expected 3-digit form, e.g. 001" >&2
    exit 1
  fi
  teardown_one "${id_padded}"
fi
