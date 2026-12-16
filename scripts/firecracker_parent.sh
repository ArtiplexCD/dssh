#!/bin/bash
# Start a parent microVM for snapshotting.

set -euo pipefail

if [ $# -ne 1 ]; then
    echo "Usage: $0 <service_id>" >&2
    exit 1
fi

RAW_ID="$1"
ROOT_DIR="$(cd "$(dirname "$(dirname "$0")")" && pwd)"
STATE_DIR="${ROOT_DIR}/tmp"
mkdir -p "${STATE_DIR}"

source "${ROOT_DIR}/scripts/service_map.sh"

if ! resolve_service "$RAW_ID"; then
  echo "[!] Unknown service ID: $RAW_ID" >&2
  exit 1
fi

echo "[+] Resolved '$RAW_ID' -> service '$SERVICE_NAME' (parent_id='${PARENT_ID}')"

FC_PID_FILE="${STATE_DIR}/${PARENT_ID}.pid"

cleanup() {
    local exit_code=$?

    if [ $exit_code -ne 0 ]; then
        echo "[!] Script exiting with error code $exit_code. Cleaning up..."

        local fc_pid
        fc_pid=$(cat "${FC_PID_FILE}" 2>/dev/null || true)
        if [ -n "${fc_pid}" ]; then
            echo "[+] Killing Firecracker (PID $fc_pid)..."
            kill "$fc_pid" 2>/dev/null || true
            sleep 0.5
            kill -9 "$fc_pid" 2>/dev/null || true
        fi

        if ip netns exec honeynet ip link show "${TAP_DEV}" &>/dev/null; then
            echo "[+] Removing TAP device ${TAP_DEV} from honeynet..."
            sudo ip netns exec honeynet ip link delete "${TAP_DEV}" 2>/dev/null || true
        elif ip link show "${TAP_DEV}" &>/dev/null; then
            echo "[+] Removing TAP device ${TAP_DEV}..."
            sudo ip link delete "${TAP_DEV}" 2>/dev/null || true
        fi

        if [ -S "${API_SOCKET}" ]; then
            echo "[+] Removing API socket ${API_SOCKET}..."
            rm -f "${API_SOCKET}"
        fi

    fi
}

trap cleanup EXIT

FIRECRACKER_BIN="../firecracker/build/cargo_target/x86_64-unknown-linux-musl/debug/firecracker"
KERNEL_IMAGE="${ROOT_DIR}/images/vmlinux-6.1.155"
ROOTFS_IMAGE="${ROOT_DIR}/images/${SERVICE_NAME}.ext4"

if [ ! -x "${FIRECRACKER_BIN}" ]; then
    echo "[!] Firecracker binary not found or not executable: ${FIRECRACKER_BIN}" >&2
    exit 1
fi
if [ ! -f "${KERNEL_IMAGE}" ]; then
    echo "[!] Kernel image not found: ${KERNEL_IMAGE}" >&2
    exit 1
fi
if [ ! -f "${ROOTFS_IMAGE}" ]; then
    echo "[!] Root filesystem image not found: ${ROOTFS_IMAGE}" >&2
    exit 1
fi

API_SOCKET="${STATE_DIR}/${PARENT_ID}.socket"
TAP_DEV="tap_${SERVICE_NAME}"
LOG_FILE="${STATE_DIR}/${PARENT_ID}.log"
OVS_DB_SOCK="${OVS_DB_SOCK:-unix:/var/run/openvswitch-hn/db.sock}"

if ! ip netns list | grep -qw honeynet; then
    echo "[!] Namespace 'honeynet' not found. Run namespace_setup.sh first." >&2
    exit 1
fi

if [ -S "${API_SOCKET}" ]; then
    echo "[+] Removing existing API socket ${API_SOCKET}"
    rm -f "${API_SOCKET}"
fi
if ip link show "${TAP_DEV}" &>/dev/null; then
    echo "[+] Deleting existing tap interface ${TAP_DEV}"
    sudo ip link delete "${TAP_DEV}"
fi

echo "[+] Creating tap device ${TAP_DEV}"
sudo ip tuntap add dev "${TAP_DEV}" mode tap
sudo ip link set "${TAP_DEV}" netns honeynet
sudo ip netns exec honeynet ip link set "${TAP_DEV}" up
sudo ip netns exec honeynet ip addr add 192.168.241.1/29 dev "${TAP_DEV}"

echo "[+] Launching Firecracker parent VM for service '$SERVICE_NAME' in honeynet..."
sudo ip netns exec honeynet nohup "${FIRECRACKER_BIN}" --api-sock "${API_SOCKET}" >"${LOG_FILE}" 2>&1 &
FC_PID=$!
echo "$FC_PID" > "${FC_PID_FILE}"
echo "[+] Firecracker started with PID $FC_PID"

for i in {1..50}; do
    if [ -S "${API_SOCKET}" ]; then
        break
    fi
    sleep 0.1
done
if [ ! -S "${API_SOCKET}" ]; then
    echo "[!] API socket ${API_SOCKET} not available after wait; check ${LOG_FILE}"
    exit 1
fi

sudo chown "$(id -u):$(id -g)" "${API_SOCKET}" 2>/dev/null || true
sudo chmod 660 "${API_SOCKET}" 2>/dev/null || true

fc_api() {
    local method="$1"
    local payload="$2"
    local path="$3"
    if ! curl --silent --show-error --fail \
         --unix-socket "${API_SOCKET}" \
         -X "$method" \
         -H "Content-Type: application/json" \
         -d "$payload" \
         "http://localhost${path}"; then
        echo "[!] API call failed: $method $path"
        echo "[!] Check ${LOG_FILE} for details"
        return 1
    fi
}

MEM_SIZE_MIB=${MEM_SIZE_MIB:-512}
VCPU_COUNT=${VCPU_COUNT:-1}
HT_ENABLED=${HT_ENABLED:-false}
echo "[+] Applying machine configuration: vcpu_count=${VCPU_COUNT}, mem_size_mib=${MEM_SIZE_MIB}, smt=${HT_ENABLED}"
fc_api "PUT" "{\"vcpu_count\":${VCPU_COUNT},
    \"mem_size_mib\":${MEM_SIZE_MIB},
    \"smt\":${HT_ENABLED}}" "/machine-config"

echo "[+] Configuring boot source..."
fc_api "PUT" "{\"kernel_image_path\":\"${KERNEL_IMAGE}\",
    \"boot_args\":\"console=ttyS0 reboot=k panic=1 pci=off ip=192.168.241.2::192.168.241.1:255.255.255.248::eth0:off\"}" "/boot-source"

echo "[+] Attaching root filesystem..."
ROOTFS_READ_ONLY=${ROOTFS_READ_ONLY:-false}
fc_api "PUT" "{\"drive_id\":\"rootfs\",
    \"path_on_host\":\"${ROOTFS_IMAGE}\",
    \"is_root_device\":true,
    \"is_read_only\":${ROOTFS_READ_ONLY}}" "/drives/rootfs"

echo "[+] Configuring network interface..."
fc_api "PUT" "{\"iface_id\":\"ens32\",
    \"host_dev_name\":\"${TAP_DEV}\",
    \"guest_mac\":\"02:FC:00:00:00:01\"}" "/network-interfaces/ens32"

echo "[+] Starting microVM..."
fc_api "PUT" "{\"action_type\":\"InstanceStart\"}" "/actions"

echo ""
echo "[+] Parent microVM for service '$SERVICE_NAME' started successfully."
echo "[+] Firecracker is running in the background (PID: $(cat "$FC_PID_FILE"))."
echo ""
echo "[+] To snapshot this parent, run:"
echo "[+]   make firecracker_snapshot $RAW_ID"
echo "[+]   (which snapshots to: ${PARENT_ID}.snap / .mem)"
echo ""
echo "[+] To stop this VM later, run:"
echo "[+]   make firecracker_teardown ${PARENT_ID}"
echo "[+]   or: make firecracker_teardown all"
echo ""
