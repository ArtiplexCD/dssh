#!/usr/bin/env bash
set -euo pipefail

cleanup() {
	sudo ip netns del testns 2>/dev/null || true
	sudo ip link del veth-test 2>/dev/null || true
	sudo ip netns exec honeynet ip link del veth-br 2>/dev/null || true
	sudo ip link del veth-br 2>/dev/null || true
}

on_error() {
	echo "[!] Setup failed. Cleaning up test namespace resources..."
	cleanup
}

trap on_error ERR

if ! sudo ip netns list | awk '{print $1}' | grep -qx "honeynet"; then
	echo "[!] Namespace 'honeynet' does not exist. Aborting test setup."
	cleanup
	exit 1
fi

sudo ip netns add testns
sudo ip link add veth-test type veth peer name veth-br
sudo ip link set veth-br netns honeynet
sudo ip link set veth-test netns testns
sudo ip netns exec testns ip addr add 192.168.1.50/24 dev veth-test
sudo ip netns exec testns ip link set veth-test up
sudo ip netns exec testns ip link set lo up
sudo ip netns exec honeynet ovs-vsctl --db=unix:/var/run/openvswitch-hn/db.sock add-port br0 veth-br
sudo ip netns exec honeynet ip link set veth-br up

trap - ERR

echo "To ping the controller use: sudo ip netns exec testns ping -c 5 192.168.1.10"
echo "To test SSH connectivity to the controller use: sudo ip netns exec testns nc -zv 192.168.1.10 2222"