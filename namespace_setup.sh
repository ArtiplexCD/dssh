#!/bin/bash

# Create the honeynet namespace with an isolated OVS instance.
set -euo pipefail

NAMESPACE="honeynet"
VETH_HOST="honeynet-host"
VETH_PEER="honeynet-peer"
HOST_IP="172.16.0.1/30"
PEER_IP="172.16.0.2/30"
BRIDGE_IP="192.168.1.1/24"
OVS_DIR_RUN="/var/run/openvswitch-hn"
OVS_DIR_ETC="/etc/openvswitch-hn"
OVS_DB="${OVS_DIR_ETC}/conf.db"
OVS_DB_SOCK="${OVS_DB_SOCK:-unix:/var/run/openvswitch-hn/db.sock}"
OVS_SCHEMA="/usr/share/openvswitch/vswitch.ovsschema"

if ! ip netns list | grep -qw "${NAMESPACE}"; then
    sudo ip netns add "${NAMESPACE}"
fi

if ! ip link show "${VETH_HOST}" &>/dev/null; then
    sudo ip link add "${VETH_HOST}" type veth peer name "${VETH_PEER}"
    sudo ip link set "${VETH_PEER}" netns "${NAMESPACE}"
fi

if ip link show "${VETH_PEER}" &>/dev/null; then
    sudo ip link set "${VETH_PEER}" netns "${NAMESPACE}" 2>/dev/null || true
fi

sudo ip addr add "${HOST_IP}" dev "${VETH_HOST}" 2>/dev/null || true
sudo ip link set "${VETH_HOST}" up

sudo ip netns exec "${NAMESPACE}" ip addr add "${PEER_IP}" dev "${VETH_PEER}" 2>/dev/null || true
sudo ip netns exec "${NAMESPACE}" ip link set "${VETH_PEER}" up
sudo ip netns exec "${NAMESPACE}" ip link set lo up
sudo ip netns exec "${NAMESPACE}" ip route add default via "${HOST_IP%/*}" 2>/dev/null || true

sudo ip netns exec "${NAMESPACE}" mkdir -p "${OVS_DIR_RUN}" "${OVS_DIR_ETC}"

if ! sudo ip netns exec "${NAMESPACE}" test -f "${OVS_DB}"; then
    sudo ip netns exec "${NAMESPACE}" ovsdb-tool create "${OVS_DB}" "${OVS_SCHEMA}"
fi

OVSDB_PID_FILE="${OVS_DIR_RUN}/ovsdb-server.pid"
if sudo ip netns exec "${NAMESPACE}" test -f "${OVSDB_PID_FILE}"; then
    OVSDB_PID=$(sudo ip netns exec "${NAMESPACE}" cat "${OVSDB_PID_FILE}")
    if ! kill -0 "${OVSDB_PID}" 2>/dev/null; then
        sudo ip netns exec "${NAMESPACE}" rm -f "${OVSDB_PID_FILE}"
    fi
fi
if ! sudo ip netns exec "${NAMESPACE}" test -f "${OVSDB_PID_FILE}"; then
    sudo ip netns exec "${NAMESPACE}" ovsdb-server "${OVS_DB}" \
        --remote=punix:/var/run/openvswitch-hn/db.sock \
        --remote=db:Open_vSwitch,Open_vSwitch,manager_options \
        --pidfile="${OVSDB_PID_FILE}" \
        --unixctl=/var/run/openvswitch-hn/ovsdb-server.ctl \
        --detach
fi

if ! sudo ip netns exec "${NAMESPACE}" ovs-vsctl --no-wait --db="${OVS_DB_SOCK}" init; then
    echo "[!] ovs-vsctl init timed out or failed."
    echo "[*] Try running the script again without running namespace_cleanup first."
    exit 1
fi

OVS_VSWITCHD_PID_FILE="${OVS_DIR_RUN}/ovs-vswitchd.pid"
if sudo ip netns exec "${NAMESPACE}" test -f "${OVS_VSWITCHD_PID_FILE}"; then
    OVS_VSWITCHD_PID=$(sudo ip netns exec "${NAMESPACE}" cat "${OVS_VSWITCHD_PID_FILE}")
    if ! kill -0 "${OVS_VSWITCHD_PID}" 2>/dev/null; then
        sudo ip netns exec "${NAMESPACE}" rm -f "${OVS_VSWITCHD_PID_FILE}"
    fi
fi
if ! sudo ip netns exec "${NAMESPACE}" test -f "${OVS_VSWITCHD_PID_FILE}"; then
    sudo ip netns exec "${NAMESPACE}" ovs-vswitchd \
        --pidfile="${OVS_VSWITCHD_PID_FILE}" \
        --detach \
        --unixctl=/var/run/openvswitch-hn/ovs-vswitchd.ctl \
        unix:/var/run/openvswitch-hn/db.sock
fi

sudo ip netns exec "${NAMESPACE}" ovs-vsctl --db="${OVS_DB_SOCK}" --may-exist add-br br0
sudo ip netns exec "${NAMESPACE}" ip addr add "${BRIDGE_IP}" dev br0 2>/dev/null || true
sudo ip netns exec "${NAMESPACE}" ip link set br0 up
sudo ip netns exec "${NAMESPACE}" ovs-vsctl --db="${OVS_DB_SOCK}" set Bridge br0 other-config:miss-send-len=65535
sudo ip netns exec "${NAMESPACE}" ovs-vsctl --db="${OVS_DB_SOCK}" set-controller br0 tcp:127.0.0.1:6633

echo ""
echo "[+] Honeynet namespace is ready."
echo "    Namespace: ${NAMESPACE}"
echo "    Host veth: ${VETH_HOST} (${HOST_IP})"
echo "    Peer veth: ${VETH_PEER} (${PEER_IP})"
echo "    Bridge: br0 (${BRIDGE_IP})"
echo "    OVS DB socket: ${OVS_DB_SOCK}"
echo "    Example: sudo ip netns exec ${NAMESPACE} ovs-vsctl --db=\"${OVS_DB_SOCK}\" show"
