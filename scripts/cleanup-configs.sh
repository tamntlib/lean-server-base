#!/usr/bin/env bash
# List or prune unreferenced Docker Swarm configs (dry-run by default).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() {
  cat <<'EOF'
Usage:
  ./scripts/cleanup-configs.sh [--host <ssh-alias> | --local] [--prefix <name-prefix>] [--apply]

Lists Docker Swarm configs not referenced by any running/defined service.
Dry-run by default; pass --apply to remove unreferenced configs.
EOF
}

SSH_HOST=""
USE_LOCAL=0
PREFIX=""
APPLY=0

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --host) SSH_HOST="${2:?--host requires a value}"; shift 2 ;;
    --local) USE_LOCAL=1; shift ;;
    --prefix) PREFIX="${2:?--prefix requires a value}"; shift 2 ;;
    --apply) APPLY=1; shift ;;
    *) printf 'error: unknown option: %s\n' "$1" >&2; exit 2 ;;
  esac
done

DOCKER_ENV=()
if [ "$USE_LOCAL" -eq 1 ]; then
  DOCKER_ENV+=("DOCKER_HOST=unix:///var/run/docker.sock")
else
  if [ -z "$SSH_HOST" ] && [ -f "$BASE_DIR/.env" ]; then
    SSH_HOST="$(awk -F= '/^[[:space:]]*DEPLOY_SSH_HOST=/{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); gsub(/^["'\'']|["'\'']$/, "", $2); print $2; exit}' "$BASE_DIR/.env")"
  fi
  if [ -n "$SSH_HOST" ]; then
    DOCKER_ENV+=("DOCKER_HOST=ssh://${SSH_HOST}")
  elif [ -f "$BASE_DIR/.env" ]; then
    CFG_DOCKER_HOST="$(awk -F= '/^[[:space:]]*DOCKER_HOST=/{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); gsub(/^["'\'']|["'\'']$/, "", $2); print $2; exit}' "$BASE_DIR/.env")"
    [ -n "$CFG_DOCKER_HOST" ] && DOCKER_ENV+=("DOCKER_HOST=${CFG_DOCKER_HOST}")
  fi
fi

mapfile -t ALL_CONFIGS < <(env "${DOCKER_ENV[@]}" docker config ls --format '{{.Name}}' | sort)
if [ "${#ALL_CONFIGS[@]}" -eq 0 ]; then
  printf 'No Docker configs found.\n'
  exit 0
fi

mapfile -t SERVICE_IDS < <(env "${DOCKER_ENV[@]}" docker service ls -q)
declare -A IN_USE=()
if [ "${#SERVICE_IDS[@]}" -gt 0 ]; then
  while IFS= read -r cfg; do
    [ -n "$cfg" ] && IN_USE["$cfg"]=1
  done < <(env "${DOCKER_ENV[@]}" docker service inspect "${SERVICE_IDS[@]}" --format '{{range .Spec.TaskTemplate.ContainerSpec.Configs}}{{println .ConfigName}}{{end}}')
fi

UNUSED=()
for cfg in "${ALL_CONFIGS[@]}"; do
  [ -n "$PREFIX" ] && [[ "$cfg" != "${PREFIX}"* ]] && continue
  if [ -z "${IN_USE[$cfg]:-}" ]; then
    UNUSED+=("$cfg")
  fi
done

if [ "${#UNUSED[@]}" -eq 0 ]; then
  printf 'No unreferenced Docker configs found.\n'
  exit 0
fi

printf 'Unreferenced Docker configs (%d):\n' "${#UNUSED[@]}"
for cfg in "${UNUSED[@]}"; do
  printf '  - %s\n' "$cfg"
done

if [ "$APPLY" -eq 0 ]; then
  printf 'Dry-run only. Re-run with --apply to remove these configs.\n'
  exit 0
fi

for cfg in "${UNUSED[@]}"; do
  env "${DOCKER_ENV[@]}" docker config rm "$cfg" >/dev/null
  printf 'Removed: %s\n' "$cfg"
done
