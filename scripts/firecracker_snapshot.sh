#!/bin/bash
# Captures a snapshot of the running parent microVM instance.
# Stores the memory image and device state into the ../snapshots directory.
# For this script to work you must have already started the parent and waited
# until the honeypot is fully initialised.

set -euo pipefail

if [ $# -ne 1 ]; then
    echo "Usage: $0 <service_id>" >&2
    exit 1
fi

RAW_ID="$1"
ROOT_DIR="$(dirname "$(dirname "$0")")"
STATE_DIR="${ROOT_DIR}/tmp"
SNAP_DIR="${ROOT_DIR}/snapshots"
mkdir -p "${SNAP_DIR}"

# shellcheck source=scripts/service_map.sh
source "${ROOT_DIR}/scripts/service_map.sh"

if ! resolve_service "$RAW_ID"; then
  echo "[!] Unknown service ID: $RAW_ID" >&2
  exit 1
fi

echo "[+] Resolved '$RAW_ID' -> service '$SERVICE_NAME' (parent_id='${PARENT_ID}')"
echo "[+] Waiting for ${SERVICE_NAME} service on port ${CLONE_SVC_PORT} in honeynet namespace..."
until sudo ip netns exec honeynet nc -z 192.168.241.2 "${CLONE_SVC_PORT}" 2>/dev/null; do
    echo "    waiting..."
    sleep 1
done
echo "[+] Service ready on port ${CLONE_SVC_PORT}"

API_SOCKET="${STATE_DIR}/${PARENT_ID}.socket"

SNAP_NAME="${PARENT_ID}"
SNAP_PATH="${SNAP_DIR}/${SNAP_NAME}.snap"
MEM_PATH="${SNAP_DIR}/${SNAP_NAME}.mem"

if [ ! -S "${API_SOCKET}" ]; then
    echo "[!] Parent API socket not found at ${API_SOCKET}. Have you run make firecracker_parent $RAW_ID?"
    exit 1
fi

echo "[+] Taking snapshot of parent microVM for service '$SERVICE_NAME'..."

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

if [ -e "${SNAP_PATH}" ] || [ -e "${MEM_PATH}" ]; then
    echo "[!] Snapshot artifacts already exist ( ${SNAP_PATH} / ${MEM_PATH} ). Remove or rename before retrying." >&2
    exit 1
fi

echo "[+] Determining pause mechanism..."

PAUSED=false

if fc_api "PATCH" "{\"state\":\"Paused\"}" "/vm" 2>/dev/null; then
    echo "[+] Paused via /vm state API."; PAUSED=true
else
    echo "[!] /vm state API not available or pause failed; trying /actions variants..."
    if fc_api "PUT" "{\"action_type\":\"InstancePause\"}" "/actions" 2>/dev/null; then
        echo "[+] Paused via InstancePause action."; PAUSED=true
    elif fc_api "PUT" "{\"action_type\":\"Pause\"}" "/actions" 2>/dev/null; then
        echo "[+] Paused via legacy Pause action."; PAUSED=true
    else
        echo "[!] No supported pause mechanism. This Firecracker build exposes only: FlushMetrics, InstanceStart, SendCtrlAltDel."
        echo "[!] Snapshot requires a paused VM (per swagger). Aborting."
        exit 1
    fi
fi

echo "[+] Creating full snapshot (VM paused=${PAUSED})..."
if ! fc_api "PUT" "{\"snapshot_type\":\"Full\",\"snapshot_path\":\"${SNAP_PATH}\",\"mem_file_path\":\"${MEM_PATH}\"}" "/snapshot/create"; then
    echo "[!] Snapshot creation failed." >&2
    exit 1
fi

echo "[+] Attempting to resume microVM..."
if fc_api "PATCH" "{\"state\":\"Resumed\"}" "/vm" 2>/dev/null; then
    echo "[+] Resumed via /vm state API."
else
    echo "[!] Resume not supported; VM may remain in paused state."
fi

echo "[+] Snapshot created at ${SNAP_PATH} and ${MEM_PATH}"

cat <<EOF_NOTE

The snapshot captures the entire VM state, including memory and CPU
registers. 'make firecracker_clone N=1' can now be used to restore clones from
this snapshot. Ensure that the parent VM is idle during the
snapshot creation to avoid inconsistent state.

EOF_NOTE
