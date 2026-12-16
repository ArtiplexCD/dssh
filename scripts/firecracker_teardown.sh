#!/bin/bash
# Teardown parent/clone Firecracker resources.

set -euo pipefail

if [ $# -ne 1 ]; then
    echo "Usage: firecracker_teardown.sh <service_id|clone_id|all>" >&2
    exit 1
fi

RAW_ID="$1"

ROOT_DIR="$(dirname "$(dirname "$0")")"
STATE_DIR="${ROOT_DIR}/tmp"

source "${ROOT_DIR}/scripts/service_map.sh"

if [ "$RAW_ID" = "all" ]; then
    ID="all"
elif [[ "$RAW_ID" =~ ^[0-9]{3}$ ]]; then
    ID="$RAW_ID"
else
    if ! resolve_service "$RAW_ID"; then
      echo "[!] Unknown service ID: $RAW_ID" >&2
      exit 1
    fi
    ID="$PARENT_ID"
fi

if [[ "$ID" != "all" && ! "$ID" =~ ^parent_[A-Za-z0-9_-]+$ && ! "$ID" =~ ^[0-9]{3}$ ]]; then
    echo "[!] Invalid ID format: '$RAW_ID'. Use service_id (or letter), 'parent_<service>', or a 3-digit clone ID (e.g., 001)." >&2
    exit 1
fi

VETH_NET_CLASS="${VETH_NET_CLASS:-10}"
CA_NET_CLASS="${CA_NET_CLASS:-192.168}"
GUEST_IP="${GUEST_IP:-192.168.241.2/29}"
OVS_DB_SOCK="${OVS_DB_SOCK:-unix:/var/run/openvswitch-hn/db.sock}"

if [[ -n "${SERVICE_NAME:-}" ]]; then
  CLONE_SVC_PORT="${CLONE_SVC_PORT:-${SERVICE_PORT_MAP[$SERVICE_NAME]:-2222}}"
else
  CLONE_SVC_PORT="${CLONE_SVC_PORT:-2222}"
fi
export CLONE_SVC_PORT

if [[ "$ID" == parent_* ]]; then
  TAP_NAME_ORIG="tap_${SERVICE_NAME}"
elif [[ "$ID" =~ ^[0-9]{3}$ ]]; then
  TAP_NAME_ORIG="tap_parent_a"
else
  TAP_NAME_ORIG="tap_${ID}"
fi

calc_clone_address() {
  local idx="$1"
  local octet2=$(( idx / 30 ))
  local octet3=$(( (idx % 30) * 8 ))
  local ca_ip="${CA_NET_CLASS}.${octet2}.$((octet3 + 3))"
  echo "${ca_ip}"
}

calc_veth_ips() {
  local idx="$1"
  local a=$(( idx / 30 ))
  local b=$(( (idx % 30) * 8 ))
  local host_ip="${VETH_NET_CLASS}.${a}.${b}.1"
  local ns_ip="${VETH_NET_CLASS}.${a}.${b}.2"
  local subnet="${VETH_NET_CLASS}.${a}.${b}.0/29"
  echo "${host_ip} ${ns_ip} ${subnet}"
}

fc_api() {
    local method="$1"
    local payload="$2"
    local path="$3"
    curl --silent --show-error --fail \
         --unix-socket "${API_SOCKET}" \
         -X "$method" -H "Content-Type: application/json" \
         -d "$payload" \
         "http://localhost${path}"
}

if [ "$ID" = "all" ]; then
    echo "[+] Tearing down all parent and clone VMs..."
    
    for pid_file in ${STATE_DIR}/clone_*.pid; do
        [ -e "$pid_file" ] || continue
        clone_id=$(basename "$pid_file" .pid | sed 's/^clone_//')
        idx=$((10#$clone_id - 1))
        ns="fc${idx}"
        veth_host="veth$((idx + 1))"
        
        ca_ip=$(calc_clone_address "${idx}")
        read -r host_ip ns_ip subnet <<<"$(calc_veth_ips "${idx}")"
        guest_ip_bare="${GUEST_IP%%/*}"
        
        if [ -f "$pid_file" ]; then
            FC_PID=$(<"$pid_file")
            if kill -0 "$FC_PID" 2>/dev/null; then
                kill "$FC_PID" 2>/dev/null || true
                sleep 0.2
                kill -9 "$FC_PID" 2>/dev/null || true
            fi
        fi
        
        sudo ip netns exec "${ns}" iptables -t nat -D POSTROUTING -o veth0 \
             -s "${guest_ip_bare}" -j SNAT --to-source "${ca_ip}" 2>/dev/null || true
        sudo ip netns exec "${ns}" iptables -t nat -D PREROUTING -i veth0 \
               -p tcp -d "${ca_ip}" -j DNAT --to-destination "${guest_ip_bare}:2222" 2>/dev/null || true
        
        guest_subnet="${guest_ip_bare%.*}.0/29"
        sudo ip netns exec "${ns}" ip route del "${guest_subnet}" dev "${TAP_NAME_ORIG}" 2>/dev/null || true
        
        sudo ip route del "${ca_ip}/32" via "${ns_ip%%/*}" 2>/dev/null || true
        
        veth_host="veth$((idx + 1))"
        if sudo ip netns exec honeynet ip link show "${veth_host}" &>/dev/null; then
            echo "[+] Removing OVS port ${veth_host} from br0"
            sudo ip netns exec honeynet ovs-vsctl --db="${OVS_DB_SOCK}" --if-exists del-port br0 "${veth_host}" 2>/dev/null || true
            echo "[+] Deleting clone veth ${veth_host}"
            sudo ip netns exec honeynet ip link delete "${veth_host}" 2>/dev/null || true
        fi

        sudo ip netns del "${ns}" 2>/dev/null || true
        
        sudo iptables -t nat -D POSTROUTING -s "${subnet}" -j MASQUERADE 2>/dev/null || true
    done
    
    for pid_file in ${STATE_DIR}/parent_*.pid; do
        [ -e "$pid_file" ] || continue
        parent_id=$(basename "$pid_file" .pid | sed 's/^parent_//')
        tap_dev="tap_parent_${parent_id}"
        
        if [ -f "$pid_file" ]; then
            FC_PID=$(<"$pid_file")
            if kill -0 "$FC_PID" 2>/dev/null; then
                kill "$FC_PID" 2>/dev/null || true
                sleep 0.2
                kill -9 "$FC_PID" 2>/dev/null || true
            fi
        fi

        if sudo ip netns exec honeynet ip link show "${tap_dev}" &>/dev/null; then
            echo "[+] Deleting parent tap ${tap_dev}"
            sudo ip netns exec honeynet ovs-vsctl --db="${OVS_DB_SOCK}" --if-exists del-port br0 "${tap_dev}" 2>/dev/null || true
            sudo ip netns exec honeynet ip link delete "${tap_dev}" || true
        fi
    done
    
    sudo pkill -x firecracker || true
    
    rm -f ${STATE_DIR}/parent_*.socket ${STATE_DIR}/parent_*.log ${STATE_DIR}/parent_*.pid 2>/dev/null || true
    rm -f ${STATE_DIR}/clone_*.socket ${STATE_DIR}/clone_*.log ${STATE_DIR}/clone_*.pid ${STATE_DIR}/clone_*.data.img 2>/dev/null || true
    
    for statefile in "${STATE_DIR}"/clone_index_*; do
        [ -e "$statefile" ] || continue
        echo 0 > "$statefile"
    done
    echo "[+] all torn down."
    exit 0
fi

if [[ "$ID" == parent_* ]]; then
    API_SOCKET="${STATE_DIR}/${ID}.socket"
    TAP_DEV="tap_${ID}"
    LOG_FILE="${STATE_DIR}/${ID}.log"
    FC_PID_FILE="${STATE_DIR}/${ID}.pid"
    if [ -f "${FC_PID_FILE}" ]; then
        FC_PID=$(<"${FC_PID_FILE}")
        if kill -0 "$FC_PID" 2>/dev/null; then
            echo "[+] Killing Firecracker (PID $FC_PID)"
            kill "$FC_PID" 2>/dev/null || true
            sleep 0.5
            kill -9 "$FC_PID" 2>/dev/null || true
        fi
        rm -f "${FC_PID_FILE}"
    fi
else
    API_SOCKET="${STATE_DIR}/clone_${ID}.socket"
    TAP_DEV="tap_${ID}"
    LOG_FILE="${STATE_DIR}/clone_${ID}.log"
    FC_PID_FILE="${STATE_DIR}/clone_${ID}.pid"
    DATA_IMG="${STATE_DIR}/clone_${ID}.data.img"
    
    if [ -f "${FC_PID_FILE}" ]; then
        FC_PID=$(<"${FC_PID_FILE}")
        if kill -0 "$FC_PID" 2>/dev/null; then
            echo "[+] Killing Firecracker (PID $FC_PID)"
            kill "$FC_PID" 2>/dev/null || true
            sleep 0.5
            kill -9 "$FC_PID" 2>/dev/null || true
        fi
        rm -f "${FC_PID_FILE}"
    else
        if [ -S "${API_SOCKET}" ]; then
            echo "[+] Found API socket but no PID file; attempting clean shutdown..."
            fc_api "PUT" '{"action_type":"SendCtrlAltDel"}' "/actions" 2>/dev/null || true
            sleep 0.5
        fi
    fi

fi


target_exists=0
if [ -S "${API_SOCKET}" ]; then
    target_exists=1
elif [ -f "${FC_PID_FILE}" ]; then
    target_exists=1
fi

if [ "$target_exists" = 1 ]; then
    echo "[+] Tearing down $ID..."
    
    if [[ "$ID" != parent_* ]]; then
        if [ -S "${API_SOCKET}" ]; then
            echo "[+] Sending shutdown signal via API..."
            fc_api "PUT" '{"action_type":"SendCtrlAltDel"}' "/actions" 2>/dev/null || true
            sleep 0.5
        fi
    fi
    
    rm -f "${API_SOCKET}" || true
    rm -f "${LOG_FILE}" || true
    rm -f "${FC_PID_FILE}" || true
    if [[ "$ID" == parent_* ]]; then
        sudo ip netns exec honeynet ovs-vsctl --db="${OVS_DB_SOCK}" --if-exists del-port br0 "${TAP_DEV}" 2>/dev/null || true
        sudo ip netns exec honeynet ip link delete "${TAP_DEV}" 2>/dev/null || true
    fi
    
    if [[ "$ID" != parent_* ]] && [ -f "${DATA_IMG}" ]; then
        echo "[+] Removing data disk ${DATA_IMG}"
        rm -f "${DATA_IMG}"
    fi

    if [[ "$ID" != parent_* ]]; then
        idx=$((10#$ID - 1))
        ns="fc${idx}"
        veth_host="veth$((idx + 1))"
        
        ca_ip=$(calc_clone_address "${idx}")
        read -r host_ip ns_ip subnet <<<"$(calc_veth_ips "${idx}")"
        guest_ip_bare="${GUEST_IP%%/*}"

        echo "[+] Removing per-clone NAT rules for clone ${ID}"
        sudo ip netns exec "${ns}" iptables -t nat -D POSTROUTING -o veth0 \
             -s "${guest_ip_bare}" -j SNAT --to-source "${ca_ip}" 2>/dev/null || true
        sudo ip netns exec "${ns}" iptables -t nat -D PREROUTING -i veth0 \
             -p tcp -d "${ca_ip}" -j DNAT --to-destination "${guest_ip_bare}:${CLONE_SVC_PORT}" 2>/dev/null || true
        
        echo "[+] Removing guest subnet route for clone ${ID}"
        guest_subnet="${guest_ip_bare%.*}.0/29"
        sudo ip netns exec "${ns}" ip route del "${guest_subnet}" dev "${TAP_NAME_ORIG:-tap_parent_a}" 2>/dev/null || true
        
        echo "[+] Removing host route for ${ca_ip}"
        sudo ip route del "${ca_ip}/32" via "${ns_ip%%/*}" 2>/dev/null || true

        echo "[+] Removing OVS port ${veth_host} from br0"
        sudo ip netns exec honeynet ovs-vsctl \
          --db="${OVS_DB_SOCK}" --if-exists del-port br0 "${veth_host}" \
          2>/dev/null || true

        echo "[+] Removing network namespace ${ns} (if present)"
        sudo ip netns del "${ns}" 2>/dev/null || true

        echo "[+] Deleting host veth ${veth_host}"
        sudo ip netns exec honeynet ip link delete "${veth_host}" 2>/dev/null || true

        echo "[+] Removing NAT rule for ${subnet}"
        sudo iptables -t nat -D POSTROUTING -s "${subnet}" -j MASQUERADE 2>/dev/null || true
    fi
    echo "[+] $ID torn down."
else
    echo "[!] $ID does not exist or is already removed."
    exit 0
fi