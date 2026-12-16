#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="${ROOT_DIR}/tmp"
mkdir -p "${STATE_DIR}"

HN_SER="${HN_SER:-cowrie}"

case "${HN_SER}" in
  sshesame)
    DOCKER_IMAGE="${D_SSHE_I:-sshesame-docker:latest}"
    CONTAINER_PREFIX="sshesame_dc"
    INDEX_FILE="${STATE_DIR}/docker_sshesame_clone_index"
    LOG_BASE="${D_SSHE_LD:-${STATE_DIR}/docker_sshesame_logs}"
    CID_PREFIX="docker_sshesame_clone"
    CLONE_SVC_PORT="${CLONE_SVC_PORT:-2222}"
    ;;
  nginx)
    DOCKER_IMAGE="${DOCKER_NGINX_IMAGE:-nginx-baseline:latest}"
    CONTAINER_PREFIX="nginx_dc"
    INDEX_FILE="${STATE_DIR}/docker_nginx_clone_index"
    LOG_BASE="${DOCKER_NGINX_LOG_DIR:-${STATE_DIR}/docker_nginx_logs}"
    CID_PREFIX="docker_nginx_clone"
    CLONE_SVC_PORT="${CLONE_SVC_PORT:-8080}"
    ;;
  cowrie|*)
    DOCKER_IMAGE="${DOCKER_COWRIE_IMAGE:-cowrie:latest}"
    CONTAINER_PREFIX="cowrie_dc"
    INDEX_FILE="${STATE_DIR}/docker_clone_index"
    LOG_BASE="${DOCKER_LOG_DIR:-${STATE_DIR}/docker_logs}"
    CID_PREFIX="docker_clone"
    CLONE_SVC_PORT="${CLONE_SVC_PORT:-2222}"
    ;;
esac

mkdir -p "${LOG_BASE}"

VETH_NET_CLASS="${VETH_NET_CLASS:-10}"
CA_NET_CLASS="${CA_NET_CLASS:-192.168}"
OVS_DB_SOCK="${OVS_DB_SOCK:-unix:/var/run/openvswitch-hn/db.sock}"
CLONE_READY_TIMEOUT="${CLONE_READY_TIMEOUT:-60}"

NUM_CLONES="${1:-1}"
if ! [[ "${NUM_CLONES}" =~ ^[0-9]+$ ]]; then
  NUM_CLONES=1
fi

echo "[+] docker_clone: service=${HN_SER}  image=${DOCKER_IMAGE}  num_clones=${NUM_CLONES}"

# START_IDX=0
# if [ -f "${INDEX_FILE}" ]; then
#   START_IDX=$(cat "${INDEX_FILE}")
# fi
# echo $((START_IDX + NUM_CLONES)) > "${INDEX_FILE}"

LOCK_FILE="${INDEX_FILE}.lock"
exec 9>"${LOCK_FILE}"
flock 9

START_IDX=0
if [ -f "${INDEX_FILE}" ]; then
  START_IDX=$(cat "${INDEX_FILE}")
fi
echo $((START_IDX + NUM_CLONES)) > "${INDEX_FILE}"

flock -u 9
exec 9>&-

calc_veth_ips() {
  local idx="$1"
  local a=$(( idx / 30 ))
  local b=$(( (idx % 30) * 8 ))
  echo "${VETH_NET_CLASS}.${a}.${b}.1 ${VETH_NET_CLASS}.${a}.${b}.2 ${VETH_NET_CLASS}.${a}.${b}.0/29"
}

calc_clone_address() {
  local idx="$1"
  local octet2=$(( idx / 30 ))
  local octet3=$(( (idx % 30) * 8 ))
  echo "${CA_NET_CLASS}.${octet2}.$((octet3 + 3))"
}

spawn_docker_clone() {
  local idx="$1"
  local id_padded
  id_padded=$(printf "%03d" $((idx + 1)))

  local container_name="${CONTAINER_PREFIX}_${id_padded}"
  local veth_host="dveth$((idx + 1))"
  local veth_tmp="dvtmp${idx}"

  local t_start
  t_start=$(date +%s%3N)

  echo ""
  echo "[+] Spawning Docker clone ${id_padded} (service=${HN_SER})"
  echo "    container=${container_name}  image=${DOCKER_IMAGE}"

  read -r host_ip container_ip subnet <<<"$(calc_veth_ips "${idx}")"
  local ca_ip
  ca_ip=$(calc_clone_address "${idx}")

  echo "    host_ip=${host_ip}  container_ip=${container_ip}  ca_ip=${ca_ip}"

  docker rm -f "${container_name}" 2>/dev/null || true

  mkdir -p "${LOG_BASE}/${CONTAINER_PREFIX}_${id_padded}"
  chmod 777 "${LOG_BASE}/${CONTAINER_PREFIX}_${id_padded}"

  local container_id
  container_id=$(docker run -d \
    --name     "${container_name}" \
    --hostname "${HN_SER}-${id_padded}" \
    --network  none \
    "${DOCKER_IMAGE}")

  echo "${container_id}" > "${STATE_DIR}/${CID_PREFIX}_${id_padded}.cid"
  echo "[+] Container started (short ID: ${container_id:0:12})"

  local container_pid
  container_pid=$(docker inspect -f '{{.State.Pid}}' "${container_name}")

  if [ -z "${container_pid}" ] || [ "${container_pid}" -eq 0 ]; then
    echo "[!] Could not determine container PID for ${container_name}" >&2
    docker rm -f "${container_name}" 2>/dev/null || true
    return 1
  fi

  echo "${container_pid}" > "${STATE_DIR}/${CID_PREFIX}_${id_padded}.pid"
  echo "[+] Container PID: ${container_pid}"

  sudo ip link del "${veth_host}" 2>/dev/null || true
  sudo ip link del "${veth_tmp}"  2>/dev/null || true
  sudo ip link add name "${veth_host}" type veth peer name "${veth_tmp}"

  sudo ip link set "${veth_host}" netns honeynet

  sudo ip link set "${veth_tmp}" netns "${container_pid}"
  sudo nsenter -t "${container_pid}" -n -- ip link set "${veth_tmp}" name eth0

  sudo nsenter -t "${container_pid}" -n -- ip addr add "${container_ip}/29" dev eth0
  sudo nsenter -t "${container_pid}" -n -- ip link set eth0 up
  sudo nsenter -t "${container_pid}" -n -- ip link set lo up
  sudo nsenter -t "${container_pid}" -n -- ip route add default via "${host_ip}" 2>/dev/null || true

  local veth_ctr_mac
  veth_ctr_mac=$(sudo nsenter -t "${container_pid}" -n -- \
    ip link show eth0 | awk '/link\/ether/{print $2}')

  echo "[+] Container: eth0=${container_ip}/29  MAC=${veth_ctr_mac}  gw=${host_ip}"

  sudo ip netns exec honeynet ip addr add "${host_ip}/29" dev "${veth_host}" 2>/dev/null || true
  sudo ip netns exec honeynet ip link set "${veth_host}" up
  sudo ip netns exec honeynet ovs-vsctl --db="${OVS_DB_SOCK}" --may-exist add-port br0 "${veth_host}"

  echo "[+] Honeynet: ${veth_host}=${host_ip}/29 -> OVS br0"

  sudo nsenter -t "${container_pid}" -n -- sysctl -w net.ipv4.ip_forward=1 >/dev/null

  sudo nsenter -t "${container_pid}" -n -- \
    iptables -t nat -A POSTROUTING -o eth0 -s "${container_ip}" -j SNAT --to-source "${ca_ip}"

  sudo nsenter -t "${container_pid}" -n -- \
    iptables -t nat -A PREROUTING -i eth0 -p tcp -d "${ca_ip}" \
    -j DNAT --to-destination "${container_ip}:${CLONE_SVC_PORT}"

  echo "[+] NAT: SNAT ${container_ip}->${ca_ip}  DNAT ${ca_ip}->${container_ip}:${CLONE_SVC_PORT}"

  sudo ip route add "${ca_ip}/32" via "${container_ip}" 2>/dev/null || \
    echo "[*] Note: host route for ${ca_ip} not installed (likely already exists)"

  local t_guest_ready=-1
  local _ready=0
  local _deadline=$(( SECONDS + CLONE_READY_TIMEOUT ))

  # while (( SECONDS < _deadline )); do
  #   if sudo ip netns exec honeynet nc -z -w 1 "${container_ip}" "${CLONE_SVC_PORT}" 2>/dev/null; then
  #     t_guest_ready=$(( $(date +%s%3N) - t_start ))
  #     _ready=1
  #     echo "[+] Clone ${id_padded} ${HN_SER} ready on ${container_ip}:${CLONE_SVC_PORT} (${t_guest_ready} ms)"
  #     break
  #   fi
  #   sleep 0.5
  # done

    # Use nsenter to check the service from inside the container’s namespace.
  while (( SECONDS < _deadline )); do
    if sudo nsenter -t "${container_pid}" -n -- nc -z -w 1 127.0.0.1 "${CLONE_SVC_PORT}" 2>/dev/null; then
      t_guest_ready=$(( $(date +%s%3N) - t_start ))
      _ready=1
      echo "[+] Clone ${id_padded} ${HN_SER} ready on ${container_ip}:${CLONE_SVC_PORT} (${t_guest_ready} ms)"
      break
    fi
    sleep 0.5
  done

  if [ "${_ready}" -eq 0 ]; then
    echo "[!] Warning: clone ${id_padded} ${HN_SER} did not become reachable on ${container_ip}:${CLONE_SVC_PORT} within ${CLONE_READY_TIMEOUT}s" >&2
  fi

  echo "clone_id=${id_padded} netns=docker_${id_padded} host_veth=${veth_host} host_ip=${host_ip} ns_ip=${container_ip} tap_name=none guest_ip=${container_ip}/29 ca_ip=${ca_ip} subnet=${subnet} tap_ip=none ns_veth_mac=${veth_ctr_mac} t_clone_start_ms=${t_start} t_snapshot_load_ms=0 t_vm_resumed_ms=0 t_guest_ready_ms=${t_guest_ready}"
}

for i in $(seq 0 $((NUM_CLONES - 1))); do
  spawn_docker_clone $(( START_IDX + i ))
done

echo ""
echo "[+] Successfully spawned ${NUM_CLONES} Docker clone(s) (service=${HN_SER})."
