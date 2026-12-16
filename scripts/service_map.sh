#!/bin/bash
# scripts/service_map.sh
#
# Maps shorthand letter IDs to service names.
# This is the single source of truth for service naming.
# Add new services here — no other script changes required.
#
#   Letter  -> Service name  -> Rootfs image
#   a       -> cowrie        -> images/cowrie.ext4
#   b       -> sshesame      -> images/sshesame.ext4
#   c       -> nginx         -> images/nginx.ext4

declare -A SERVICE_MAP=(
  [a]="cowrie"
  [b]="sshesame"
  [c]="nginx"
)

declare -A SERVICE_PORT_MAP=(
  [cowrie]="2222"
  [sshesame]="2222"
  [nginx]="8080"
)

# resolve_service <raw_id>
#
# Accepts:
#   - bare letter (a, b, c)
#   - parent_<letter> (parent_a, parent_b, parent_c)
#   - full service name (cowrie, sshesame, nginx)
#   - parent_<service> (parent_cowrie, parent_sshesame, parent_nginx)
#
# Sets globals after successful resolution:
#   - SERVICE_NAME   = resolved service name (e.g. "cowrie")
#   - PARENT_ID      = parent identifier (e.g. "parent_cowrie")
#   - BASE_ID        = alias for SERVICE_NAME (for backward compat)
#   - CLONE_SVC_PORT = TCP port the service listens on
#
# Returns 0 for any non-empty input (unknown IDs are treated as literal
# service names), and 1 only when input is empty.

resolve_service() {
  local raw="$1"
  local base

  if [ -z "$raw" ]; then
    echo "[!] resolve_service: empty input" >&2
    return 1
  fi

  if [[ "$raw" == parent_* ]]; then
    base="${raw#parent_}"
  else
    base="$raw"
  fi

  if [[ -n "${SERVICE_MAP[$base]+_}" ]]; then
    SERVICE_NAME="${SERVICE_MAP[$base]}"
  else
    SERVICE_NAME="$base"
  fi

  BASE_ID="$SERVICE_NAME"
  PARENT_ID="parent_${SERVICE_NAME}"
  CLONE_SVC_PORT="${SERVICE_PORT_MAP[$SERVICE_NAME]:-2222}"

  return 0
}
