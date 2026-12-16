#!/usr/bin/env bash
# Pulls dtagdevsec/cowrie and starts a single instance.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "${ROOT_DIR}/tmp"

TPOT_IMAGE="${TPOT_IMAGE:-dtagdevsec/cowrie:latest}"
TPOT_PORT="${TPOT_PORT:-2222}"

echo "[tpot] Pulling ${TPOT_IMAGE}..."
docker pull "${TPOT_IMAGE}"

CID=$(docker run -d \
  --name tpot_cowrie_bench \
  -p "${TPOT_PORT}:2222" \
  "${TPOT_IMAGE}")

echo "${CID}" > "${ROOT_DIR}/tmp/tpot_cowrie.cid"

# Get init PID (the shim process docker tracks)
PID=$(docker inspect --format '{{.State.Pid}}' "${CID}")
echo "${PID}" > "${ROOT_DIR}/tmp/tpot_cowrie.pid"

echo "[tpot] Container ${CID:0:12} started, PID=${PID}"