#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

CID_FILE="${ROOT_DIR}/tmp/tpot_cowrie.cid"
[[ -f "${CID_FILE}" ]] || { echo "[tpot] No cid file — nothing to stop"; exit 0; }

CID=$(cat "${CID_FILE}")
docker stop "${CID}"  2>/dev/null || true
docker rm   "${CID}"  2>/dev/null || true
rm -f "${CID_FILE}" "${ROOT_DIR}/tmp/tpot_cowrie.pid"
echo "[tpot] Container stopped and removed"