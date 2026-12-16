#!/bin/bash
# Restore one or more Firecracker clones from a snapshot.

set -euo pipefail

ROOT_DIR="$(dirname "$(dirname "$0")")"
SNAP_DIR="${ROOT_DIR}/snapshots"
STATE_DIR="${ROOT_DIR}/tmp"
mkdir -p "${STATE_DIR}" "${SNAP_DIR}"

source "${ROOT_DIR}/scripts/service_map.sh"


ARG1=${1:-}
ARG2=${2:-}
SNAPSHOT_ID="${SNAPSHOT_ID:-}"
NUM_CLONES=1

is_number() { [[ "$1" =~ ^[0-9]+$ ]]; }

if [ -z "${SNAPSHOT_ID}" ]; then
  if [ -n "${ARG1}" ] && ! is_number "${ARG1}"; then
    SNAPSHOT_ID="${ARG1}"
  fi
fi
if [ -n "${ARG1}" ] && is_number "${ARG1}"; then
  NUM_CLONES="${ARG1}"
fi
if [ -n "${ARG2}" ] && is_number "${ARG2}"; then
  NUM_CLONES="${ARG2}"
fi
if [ -n "${N:-}" ] && is_number "${N}" ; then
  NUM_CLONES="${N}"
fi
if [ -n "${NUMBER:-}" ] && is_number "${NUMBER}"; then
  NUM_CLONES="${NUMBER}"
fi

if [ -z "${SNAPSHOT_ID}" ]; then
  mapfile -t snaps < <(ls -1 "${SNAP_DIR}"/*.snap 2>/dev/null || true)
  if [ "${#snaps[@]}" -eq 1 ]; then
    base=$(basename "${snaps[0]}")
    SNAPSHOT_ID="${base%.snap}"
  else
    echo "Usage: $0 <snapshot_id> [num_clones] or set SNAPSHOT_ID env" >&2
    exit 1
  fi
fi

if ! resolve_service "$SNAPSHOT_ID"; then
  echo "[!] Unknown service ID: $SNAPSHOT_ID" >&2
  exit 1
fi
SNAPSHOT_ID="$PARENT_ID"
echo "[+] Resolved snapshot ID: $SNAPSHOT_ID"

SNAP_PATH="${SNAP_DIR}/${SNAPSHOT_ID}.snap"
MEM_PATH="${SNAP_DIR}/${SNAPSHOT_ID}.mem"
if [ ! -f "${SNAP_PATH}" ] || [ ! -f "${MEM_PATH}" ]; then
  echo "[!] Snapshot artifacts missing: ${SNAP_PATH} / ${MEM_PATH}" >&2
  exit 1
fi


STATE_FILE="${STATE_DIR}/clone_index_${SNAPSHOT_ID}"
LOCK_FILE="${STATE_FILE}.lock"
exec 8>"${LOCK_FILE}"
flock 8

START_IDX=$(cat "$STATE_FILE" 2>/dev/null || echo 0)
USE_IDS=()
for idx in $(seq $START_IDX $((START_IDX + NUM_CLONES - 1))); do
  id_padded=$(printf "%03d" $((idx+1)))
  USE_IDS+=("$id_padded")
done
echo $((START_IDX + NUM_CLONES)) > "$STATE_FILE"

flock -u 8
exec 8>&-

TAP_NAME_ORIG="${TAP_NAME_ORIG:-tap_${SERVICE_NAME}}"
TAP_IP="${TAP_IP:-192.168.241.1/29}"
GUEST_IP="${GUEST_IP:-192.168.241.2/29}"
VETH_NET_CLASS="${VETH_NET_CLASS:-10}"
CA_NET_CLASS="${CA_NET_CLASS:-192.168}"
OVS_DB_SOCK="${OVS_DB_SOCK:-unix:/var/run/openvswitch-hn/db.sock}"

FIRECRACKER_BIN="../firecracker/build/cargo_target/x86_64-unknown-linux-musl/debug/firecracker"
if ! [ -x "${FIRECRACKER_BIN}" ]; then
  echo "[!] Firecracker binary not found/executable: ${FIRECRACKER_BIN}" >&2
  exit 1
fi

calc_veth_ips() {
  local idx="$1"
  local a=$(( idx / 30 ))
  local b=$(( (idx % 30) * 8 ))
  local host_ip="${VETH_NET_CLASS}.${a}.${b}.1"
  local ns_ip="${VETH_NET_CLASS}.${a}.${b}.2"
  local subnet="${VETH_NET_CLASS}.${a}.${b}.0/29"
  echo "${host_ip} ${ns_ip} ${subnet}"
}

calc_clone_address() {
  local idx="$1"
  local octet2=$(( idx / 30 ))
  local octet3=$(( (idx % 30) * 8 ))
  local ca_ip="${CA_NET_CLASS}.${octet2}.$((octet3 + 3))"
  echo "${ca_ip}"
}

restore_clone() {
  local idx="$1"
  local id_padded
  id_padded=$(printf "%03d" $((idx+1)))
  local ns="fc${idx}"
  local api_socket
  api_socket="$(readlink -f "${STATE_DIR}/clone_${id_padded}.socket")"
  local log_file="${STATE_DIR}/clone_${id_padded}.log"
  local pid_file="${STATE_DIR}/clone_${id_padded}.pid"

  echo ""
  echo "[+] Restoring clone ${id_padded} in namespace ${ns}";
  echo "    Using TAP_NAME_ORIG='${TAP_NAME_ORIG}', TAP_IP='${TAP_IP}', GUEST_IP='${GUEST_IP}'"

  local t_clone_start t_snapshot_load_start t_snapshot_load_end t_vm_resumed t_guest_ready
  t_clone_start=$(date +%s%3N)
  t_snapshot_load_start=0
  t_snapshot_load_end=0
  t_vm_resumed=0
  t_guest_ready=0

  sudo ip netns add "${ns}" 2>/dev/null || true

  sudo ip netns exec "${ns}" ip tuntap add name "${TAP_NAME_ORIG}" mode tap 2>/dev/null || true
  sudo ip netns exec "${ns}" ip addr add "${TAP_IP}" dev "${TAP_NAME_ORIG}" 2>/dev/null || true
  sudo ip netns exec "${ns}" ip link set "${TAP_NAME_ORIG}" up

  local veth_host="veth$((idx+1))" veth_ns="veth0"
  if ! ip link show "${veth_host}" >/dev/null 2>&1 \
     && ! sudo ip netns exec honeynet ip link show "${veth_host}" >/dev/null 2>&1 \
     && ! sudo ip netns exec "${ns}" ip link show "${veth_ns}" >/dev/null 2>&1; then
    sudo ip link add name "${veth_host}" type veth peer name "${veth_ns}"
    sudo ip link set "${veth_host}" netns honeynet
    sudo ip link set "${veth_ns}" netns "${ns}"
  fi

  read -r host_ip ns_ip subnet <<<"$(calc_veth_ips "${idx}")"
  sudo ip netns exec honeynet ip addr add "${host_ip}/29" dev "${veth_host}" 2>/dev/null || true
  sudo ip netns exec honeynet ip link set "${veth_host}" up
  sudo ip netns exec honeynet ovs-vsctl --db="${OVS_DB_SOCK}" --may-exist add-port br0 "${veth_host}"
  sudo ip netns exec "${ns}" ip addr add "${ns_ip}/29" dev "${veth_ns}" 2>/dev/null || true
  sudo ip netns exec "${ns}" ip link set "${veth_ns}" up
  sudo ip netns exec "${ns}" ip link set "${veth_ns}" promisc on
  veth_ns_mac=$(sudo ip netns exec "${ns}" ip link show "${veth_ns}" | awk '/link\/ether/{print $2}')
  veth_host_mac=$(sudo ip netns exec honeynet ip link show "${veth_host}" | awk '/link\/ether/{print $2}')
  sudo ip netns exec "${ns}" ip neigh replace "${host_ip}" lladdr "${veth_host_mac}" dev "${veth_ns}" nud permanent
  sudo ip netns exec "${ns}" ip route add default via "${host_ip}" 2>/dev/null || true

  ca_ip=$(calc_clone_address "${idx}")
  guest_ip_bare="${GUEST_IP%%/*}"

  local snat_err
  snat_err=$(sudo ip netns exec "${ns}" iptables -t nat -A POSTROUTING -o veth0 \
       -s "${guest_ip_bare}" -j SNAT --to-source "${ca_ip}" 2>&1) || {
    echo "[!] SNAT rule add failed in namespace ${ns}: $snat_err" >&2
  }

  local dnat_err
    dnat_err=$(sudo ip netns exec "${ns}" iptables -t nat -A PREROUTING -i veth0 \
      -j DNAT --to-destination "${guest_ip_bare}:${CLONE_SVC_PORT}" 2>&1) || {
    echo "[!] DNAT rule add failed in namespace ${ns}: $dnat_err" >&2
  }
  
  sudo ip netns exec "${ns}" sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1

  guest_subnet="${guest_ip_bare%.*}.0/29"
  sudo ip netns exec "${ns}" ip route add "${guest_subnet}" dev "${TAP_NAME_ORIG}" 2>/dev/null || true

  sudo ip route add "${ca_ip}/32" via "${ns_ip%%/*}" 2>/dev/null || true

  [ -S "${api_socket}" ] && rm -f "${api_socket}" || true
  sudo ip netns exec "${ns}" nohup "${FIRECRACKER_BIN}" --api-sock "${api_socket}" >"${log_file}" 2>&1 &
  local fcpid=$!
  echo "${fcpid}" > "${pid_file}"

  for _ in {1..50}; do [ -S "${api_socket}" ] && break; sleep 0.1; done
  if [ ! -S "${api_socket}" ]; then
    echo "[!] API socket not ready for clone ${id_padded}. See ${log_file}" >&2
    return 1
  fi

  local real_fc_pid=""
  for _ in {1..20}; do
    real_fc_pid=$(ip netns pids "${ns}" 2>/dev/null \
      | xargs -I{} sh -c \
        'comm=$(cat /proc/{}/comm 2>/dev/null); [ "$comm" = "firecracker" ] && echo {}' \
      | head -1)
    [ -n "${real_fc_pid}" ] && break
    sleep 0.1
  done
  if [ -n "${real_fc_pid}" ]; then
    echo "${real_fc_pid}" > "${pid_file}"
    fcpid="${real_fc_pid}"
  else
    echo "[!] Warning: could not find Firecracker PID inside ${ns}, metrics namespace resolution may be incorrect" >&2
  fi

  t_snapshot_load_start=$(date +%s%3N)

  if ! sudo ip netns exec "${ns}" curl --silent --show-error --fail --unix-socket "${api_socket}" -X PUT \
    -H "Content-Type: application/json" \
    -d "{\"snapshot_path\":\"${SNAP_PATH}\",\"mem_backend\":{\"type\":\"File\",\"path\":\"${MEM_PATH}\"}}" \
    http://localhost/snapshot/load 2>/dev/null; then
    if ! sudo ip netns exec "${ns}" curl --silent --show-error --fail --unix-socket "${api_socket}" -X PUT \
      -H "Content-Type: application/json" \
      -d "{\"snapshot_path\":\"${SNAP_PATH}\",\"mem_backend\":{\"backend_type\":\"File\",\"backend_path\":\"${MEM_PATH}\"}}" \
      http://localhost/snapshot/load 2>/dev/null; then
      sudo ip netns exec "${ns}" curl --silent --show-error --fail --unix-socket "${api_socket}" -X PUT \
        -H "Content-Type: application/json" \
        -d "{\"snapshot_path\":\"${SNAP_PATH}\",\"mem_file_path\":\"${MEM_PATH}\",\"enable_diff_snapshots\":false}" \
        http://localhost/snapshot/load
    fi
  fi

  t_snapshot_load_end=$(date +%s%3N)

  sudo ip netns exec "${ns}" curl --silent --show-error --fail \
    --unix-socket "${api_socket}" -X PATCH \
    -H "Content-Type: application/json" \
    -d '{"state":"Resumed"}' \
    http://localhost/vm 2>/dev/null || \
  sudo ip netns exec "${ns}" curl --silent --show-error --fail \
    --unix-socket "${api_socket}" -X PUT \
    -H "Content-Type: application/json" \
    -d '{"action_type":"InstanceStart"}' \
    http://localhost/actions 2>/dev/null || true

  t_vm_resumed=$(date +%s%3N)
  echo "[+] Clone ${id_padded} VM resumed"

  local _clone_ready_timeout="${CLONE_READY_TIMEOUT:-30}"
  local _probe_start="${SECONDS}"
  local _deadline=$(( _probe_start + _clone_ready_timeout ))
  local _elapsed=0
  local _ready=0
  while [ "${SECONDS}" -lt "${_deadline}" ]; do
    if sudo ip netns exec "${ns}" nc -z "${guest_ip_bare}" "${CLONE_SVC_PORT}" 2>/dev/null; then
      _elapsed=$(( SECONDS - _probe_start ))
      t_guest_ready=$(date +%s%3N)
      echo "[+] Clone ${id_padded} guest ready on ${guest_ip_bare}:${CLONE_SVC_PORT} (after ${_elapsed}s)"
      echo "    Host veth IP: ${host_ip}  Namespace veth IP: ${ns_ip}  TAP IP: ${TAP_IP}  Guest IP: ${GUEST_IP} (inside snapshot)  Clone Address: ${ca_ip}"
      echo "clone_id=${id_padded} netns=${ns} host_veth=${veth_host} host_ip=${host_ip} ns_ip=${ns_ip} tap_name=${TAP_NAME_ORIG} guest_ip=${GUEST_IP} ca_ip=${ca_ip} subnet=${subnet} tap_ip=${TAP_IP} ns_veth_mac=${veth_ns_mac} t_clone_start_ms=${t_clone_start} t_snapshot_load_ms=$((t_snapshot_load_end - t_snapshot_load_start)) t_vm_resumed_ms=$((t_vm_resumed - t_clone_start)) t_guest_ready_ms=$((t_guest_ready - t_clone_start))"
      _ready=1
      break
    fi
    sleep 0.5
  done
  if [ "${_ready}" -eq 0 ]; then
    echo "[!] Warning: clone ${id_padded} guest did not become reachable on ${guest_ip_bare}:${CLONE_SVC_PORT} within ${_clone_ready_timeout}s" >&2
    echo "clone_id=${id_padded} netns=${ns} host_veth=${veth_host} host_ip=${host_ip} ns_ip=${ns_ip} tap_name=${TAP_NAME_ORIG} guest_ip=${GUEST_IP} ca_ip=${ca_ip} subnet=${subnet} tap_ip=${TAP_IP} ns_veth_mac=${veth_ns_mac} t_clone_start_ms=${t_clone_start} t_snapshot_load_ms=$((t_snapshot_load_end - t_snapshot_load_start)) t_vm_resumed_ms=$((t_vm_resumed - t_clone_start)) t_guest_ready_ms=-1"
  fi
}

for id_padded in "${USE_IDS[@]}"; do
  idx=$((10#$id_padded - 1))
  restore_clone "$idx"
done
echo ""
echo "[+] Successfully restored ${NUM_CLONES} clone(s) from snapshot '${SNAPSHOT_ID}' (clones: ${USE_IDS[*]})."