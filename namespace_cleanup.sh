#!/bin/bash

set -euo pipefail

NAMESPACE="honeynet"
TEST_NAMESPACE="testns"
VETH_HOST="honeynet-host"
OVS_DIR_RUN="/var/run/openvswitch-hn"
OVS_DIR_ETC="/etc/openvswitch-hn"
OVS_DB_SOCK="${OVS_DB_SOCK:-unix:/var/run/openvswitch-hn/db.sock}"
CA_NET_CLASS="${CA_NET_CLASS:-192.168}"

cleanup_nat_rules() {
    local ns="${1:-}"
    local prefix=()
    if [ -n "${ns}" ]; then
        prefix=(ip netns exec "${ns}")
    fi
    if ! command -v iptables >/dev/null 2>&1; then
        return
    fi
    
    local rules
    rules=$(sudo "${prefix[@]}" iptables -t nat -S 2>/dev/null | \
        grep -E 'POSTROUTING .* -j MASQUERADE' | \
        grep -E ' -s (10\.|192\.168\.241\.)' || true)
    while read -r rule; do
        [ -z "${rule}" ] && continue
        sudo "${prefix[@]}" iptables -t nat ${rule/-A/-D} 2>/dev/null || true
    done <<< "${rules}"
    
    rules=$(sudo "${prefix[@]}" iptables -t nat -S 2>/dev/null | \
        grep -E 'POSTROUTING .* -j SNAT' | \
        grep -E ' -s 192\.168\.241\.' || true)
    while read -r rule; do
        [ -z "${rule}" ] && continue
        sudo "${prefix[@]}" iptables -t nat ${rule/-A/-D} 2>/dev/null || true
    done <<< "${rules}"
    
    rules=$(sudo "${prefix[@]}" iptables -t nat -S 2>/dev/null | \
        grep -E 'PREROUTING .* -j DNAT' | \
        grep -E ' -d '"${CA_NET_CLASS}"'\.' || true)
    while read -r rule; do
        [ -z "${rule}" ] && continue
        sudo "${prefix[@]}" iptables -t nat ${rule/-A/-D} 2>/dev/null || true
    done <<< "${rules}"
}

cleanup_ca_routes() {
    if ! command -v ip >/dev/null 2>&1; then
        return
    fi
    local routes
    routes=$(ip route show 2>/dev/null | \
        grep -E "^${CA_NET_CLASS}\.[0-9]+\.[0-9]+ via" || true)
    while read -r route; do
        [ -z "${route}" ] && continue
        local ca_ip
        ca_ip=$(echo "${route}" | awk '{print $1}')
        sudo ip route del "${ca_ip}" 2>/dev/null || true
    done <<< "${routes}"
}

stop_pid() {
    local pidfile="$1"
    if [ -f "${pidfile}" ]; then
        local pid
        pid=$(cat "${pidfile}")
        if kill -0 "${pid}" 2>/dev/null; then
            sudo kill "${pid}" 2>/dev/null || true
            sleep 0.2
            sudo kill -9 "${pid}" 2>/dev/null || true
        fi
        rm -f "${pidfile}" || true
    fi
}

if ip netns list | grep -qw "${NAMESPACE}"; then
    sudo ip netns exec "${NAMESPACE}" ovs-vsctl --db="${OVS_DB_SOCK}" --if-exists del-br br0 2>/dev/null || true
fi

stop_pid "${OVS_DIR_RUN}/ovs-vswitchd.pid"
stop_pid "${OVS_DIR_RUN}/ovsdb-server.pid"

cleanup_nat_rules
cleanup_ca_routes
if ip netns list | grep -qw "${NAMESPACE}"; then
    cleanup_nat_rules "${NAMESPACE}"
fi

if ip link show "${VETH_HOST}" >/dev/null 2>&1; then
    sudo ip link delete "${VETH_HOST}" 2>/dev/null || true
fi

if ip netns exec "${NAMESPACE}" ip link show "${VETH_HOST}" >/dev/null 2>&1; then
    sudo ip netns exec "${NAMESPACE}" ip link delete "${VETH_HOST}" 2>/dev/null || true
fi

echo "[+] Cleaning up clone namespaces..."
for ns in $(ip netns list 2>/dev/null | grep -E '^fc[0-9]+' | awk '{print $1}'); do
    echo "    Removing namespace: $ns"
    n="${ns#fc}"
    veth="veth$((n + 1))"
    sudo ip netns exec honeynet ovs-vsctl --db="${OVS_DB_SOCK}" --if-exists del-port br0 "$veth" 2>/dev/null || true
    sudo ip netns exec honeynet ip link delete "$veth" 2>/dev/null || true
    sudo ip netns delete "$ns" 2>/dev/null || true
done

sudo ip netns del "${NAMESPACE}" 2>/dev/null || true
sudo ip netns del "${TEST_NAMESPACE}" 2>/dev/null || true

sudo rm -rf "${OVS_DIR_RUN}" "${OVS_DIR_ETC}"

echo "[+] Honeynet namespace cleaned up."

echo "[+] Cleaning up veth devices..."
for veth in $(ip link show 2>/dev/null | grep -oE 'veth[0-9]+:' | tr -d ':'); do
    if ip link show "$veth" >/dev/null 2>&1; then
        echo "    Removing veth device: $veth"
        sudo ip link delete "$veth" 2>/dev/null || true
    fi
done

echo "[+] Clone namespace and veth cleanup complete."
