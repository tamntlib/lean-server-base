#!/usr/bin/env bash
# Generic Docker Swarm stack deployer supporting both SSH (docker stack deploy)
# and Portainer (uvx ptctools), with automatic <stack>.local.yaml merging and
# content-addressed Docker config hashing.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() {
  cat <<'EOF'
Usage:
  ./scripts/deploy-stack.sh <stack-dir> [stack-name] [options]

Arguments:
  <stack-dir>               Path to stack folder (e.g. traefik, vault, custom/LiteLLM-X-Server-Config)
  [stack-name]              Optional stack name (defaults to DEPLOY_STACK in deploy.conf or folder basename)

Options:
  --driver <ssh|portainer>  Override deploy driver (default from deploy.conf / .env)
  --host <ssh-alias>        SSH host alias for ssh driver (sets DOCKER_HOST=ssh://<alias>)
  --context <name>          Docker context name for ssh driver (alternative to --host)
  --local                   Target local Docker daemon (unix:///var/run/docker.sock) on the manager node
  --file <path>             Explicit base Compose YAML (default: <stack-dir>/<stack>.yaml)
  --env-file <path>         Additional .env file (highest file precedence)
  --no-local                Skip auto-merging <stack>.local.yaml and configs*.local.env
  --render [path]           Write merged 0600 YAML (default: <stack-dir>/build/<stack>.gen.yaml) and exit
  --dry-run                 Validate, hash configs, and print planned commands without mutating remote
  --allow-remove-services   Enable --prune on ssh driver; required acknowledgement on portainer driver
  --resolve-image <mode>    Passed to docker stack deploy: always|changed|never (default: always)
  -h, --help                Show this help

Precedence (lowest -> highest):
  <stack-dir>/deploy.conf -> lean-server-base/.env -> <stack-dir>/.env -> --env-file -> CLI flags
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 2
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

sha256_12() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print substr($1, 1, 12)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print substr($1, 1, 12)}'
  else
    die "Neither sha256sum nor shasum is installed"
  fi
}

declare -A ENV_MAP=()

load_kv_file() {
  local file="$1"
  local mode="${2:-}"
  [ -f "$file" ] || return 0
  if [ -L "$file" ]; then
    die "Refusing symlinked env/config file: $file"
  fi
  local line_no=0 raw line key val
  while IFS= read -r raw || [ -n "$raw" ]; do
    line_no=$((line_no + 1))
    raw="${raw%$'\r'}"
    line="${raw#"${raw%%[![:space:]]*}"}"
    [ -z "$line" ] && continue
    [[ "$line" == \#* ]] && continue
    if [[ "$line" == export\ * ]]; then
      line="${line#export }"
      line="${line#"${line%%[![:space:]]*}"}"
    fi
    if [[ "$line" != *=* ]]; then
      die "Invalid line $line_no in $file"
    fi
    key="${line%%=*}"
    val="${line#*=}"
    key="${key%"${key##*[![:space:]]}"}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ ! "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
      die "Invalid variable name '$key' on line $line_no in $file"
    fi
    if [ "${#val}" -ge 2 ] && [ "${val:0:1}" = "'" ] && [ "${val: -1}" = "'" ]; then
      val="${val:1:${#val}-2}"
    elif [ "${#val}" -ge 2 ] && [ "${val:0:1}" = '"' ] && [ "${val: -1}" = '"' ]; then
      val="${val:1:${#val}-2}"
    fi
    if [ "$mode" = "skip_blank_control" ] && [ -z "$val" ]; then
      case "$key" in
        DEPLOY_DRIVER|DEPLOY_DRIVER_*|DEPLOY_STACK|DEPLOY_SSH_HOST|DOCKER_CONTEXT|DOCKER_HOST)
          continue
          ;;
      esac
    fi
    ENV_MAP["$key"]="$val"
  done < "$file"
}

resolve_stack_dir() {
  local input="$1"
  if [ -d "$input" ]; then
    (cd "$input" && pwd)
  elif [ -d "$BASE_DIR/$input" ]; then
    (cd "$BASE_DIR/$input" && pwd)
  else
    die "Stack directory not found: $input"
  fi
}

extract_referenced_vars() {
  local file="$1"
  # Match ${VAR...} but ignore escaped $${VAR...}
  awk '
    {
      line = $0
      while (match(line, /\$\{[A-Za-z_][A-Za-z0-9_]*/)) {
        pos = RSTART
        len = RLENGTH
        if (pos > 1 && substr(line, pos - 1, 1) == "$") {
          line = substr(line, pos + len)
          continue
        }
        var = substr(line, pos + 2, len - 2)
        if (!(var in seen)) {
          seen[var] = 1
          print var
        }
        line = substr(line, pos + len)
      }
    }
  ' "$file" | sort
}

extract_required_vars() {
  local file="$1"
  # Require non-empty value for ${VAR}, ${VAR:?...}, and ${VAR?...}
  awk '
    {
      line = $0
      while (match(line, /\$\{[A-Za-z_][A-Za-z0-9_]*[^}]*\}/)) {
        pos = RSTART
        len = RLENGTH
        if (pos > 1 && substr(line, pos - 1, 1) == "$") {
          line = substr(line, pos + len)
          continue
        }
        expr = substr(line, pos + 2, len - 3)
        if (expr ~ /^[A-Za-z_][A-Za-z0-9_]*$/) {
          var = expr
          if (!(var in seen)) { seen[var] = 1; print var }
        } else if (expr ~ /^[A-Za-z_][A-Za-z0-9_]*(:)?\?/) {
          sub(/(:)?\?.*$/, "", expr)
          if (!(expr in seen)) { seen[expr] = 1; print expr }
        }
        line = substr(line, pos + len)
      }
    }
  ' "$file" | sort
}

extract_compose_services() {
  local file="$1"
  awk '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    /^[^[:space:]]/ { in_services = ($0 ~ /^services:[[:space:]]*$/); next }
    in_services && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ {
      name = $0
      sub(/^  /, "", name)
      sub(/:[[:space:]]*$/, "", name)
      print name
    }
  ' "$file" | sort
}

quote_cmd() {
  local out="" arg
  for arg in "$@"; do
    out+="$(printf '%q ' "$arg")"
  done
  printf '%s' "${out% }"
}

build_op_env_args() {
  local driver="$1"
  local -n _out_args="$2"
  _out_args=()
  local common_vars=(
    PATH HOME USER LOGNAME SHELL TMPDIR TEMP TMP LANG LANGUAGE LC_ALL
    XDG_RUNTIME_DIR XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME XDG_STATE_HOME
    SSH_AUTH_SOCK SSL_CERT_FILE SSL_CERT_DIR REQUESTS_CA_BUNDLE CURL_CA_BUNDLE
    HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy
  )
  local var val
  for var in "${common_vars[@]}"; do
    if [ -n "${!var+x}" ]; then
      _out_args+=("${var}=${!var}")
    fi
  done
  if [ "$driver" = "ssh" ]; then
    local docker_vars=(
      DOCKER_CONFIG DOCKER_CERT_PATH DOCKER_TLS_VERIFY
      DOCKER_API_VERSION DOCKER_AUTH_CONFIG DOCKER_DEFAULT_PLATFORM
    )
    for var in "${docker_vars[@]}"; do
      if [ -n "${ENV_MAP[$var]+x}" ] && [ -n "${ENV_MAP[$var]}" ]; then
        _out_args+=("${var}=${ENV_MAP[$var]}")
      elif [ -n "${!var+x}" ]; then
        _out_args+=("${var}=${!var}")
      fi
    done
    if [ "$CLI_LOCAL" -eq 1 ]; then
      _out_args+=("DOCKER_HOST=unix:///var/run/docker.sock")
    elif [ -n "$SSH_HOST" ]; then
      _out_args+=("DOCKER_HOST=ssh://${SSH_HOST}")
    elif [ -n "$DOCKER_CTX" ]; then
      _out_args+=("DOCKER_CONTEXT=${DOCKER_CTX}")
    elif [ -n "${ENV_MAP[DOCKER_HOST]+x}" ] && [ -n "${ENV_MAP[DOCKER_HOST]}" ]; then
      _out_args+=("DOCKER_HOST=${ENV_MAP[DOCKER_HOST]}")
    elif [ -n "${DOCKER_HOST:-}" ]; then
      _out_args+=("DOCKER_HOST=${DOCKER_HOST}")
    fi
  elif [ "$driver" = "portainer" ]; then
    local ptc_vars=(
      UV_CACHE_DIR UV_TOOL_DIR UV_TOOL_BIN_DIR UV_PYTHON_INSTALL_DIR UV_PYTHON
      UV_PYTHON_PREFERENCE UV_DEFAULT_INDEX UV_INDEX_URL UV_EXTRA_INDEX_URL
      UV_INDEX UV_FIND_LINKS UV_NO_INDEX UV_NATIVE_TLS UV_INSECURE_HOST
      UV_KEYRING_PROVIDER UV_HTTP_TIMEOUT UV_HTTP_RETRIES UV_CONCURRENT_DOWNLOADS
      UV_NO_CACHE UV_NO_PROGRESS UV_OFFLINE
    )
    for var in "${ptc_vars[@]}"; do
      if [ -n "${!var+x}" ]; then
        _out_args+=("${var}=${!var}")
      fi
    done
    local p_url="${ENV_MAP[PORTAINER_URL]:-${PORTAINER_URL:-}}"
    local p_tok="${ENV_MAP[PORTAINER_ACCESS_TOKEN]:-${PORTAINER_ACCESS_TOKEN:-}}"
    [ -n "$p_url" ] && _out_args+=("PORTAINER_URL=${p_url}")
    [ -n "$p_tok" ] && _out_args+=("PORTAINER_ACCESS_TOKEN=${p_tok}")
  fi
}

# --- Parse arguments ---
POSITIONAL=()
CLI_DRIVER=""
CLI_HOST=""
CLI_CONTEXT=""
CLI_LOCAL=0
CLI_FILE=""
CLI_ENV_FILE=""
INCLUDE_LOCAL=1
DO_RENDER=0
RENDER_OUT=""
DRY_RUN=0
ALLOW_REMOVE=0
RESOLVE_IMAGE="always"

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --driver)
      [ $# -ge 2 ] || die "--driver requires a value (ssh|portainer)"
      CLI_DRIVER="$2"; shift 2
      ;;
    --host)
      [ $# -ge 2 ] || die "--host requires an SSH host alias"
      CLI_HOST="$2"; shift 2
      ;;
    --context)
      [ $# -ge 2 ] || die "--context requires a Docker context name"
      CLI_CONTEXT="$2"; shift 2
      ;;
    --local)
      CLI_LOCAL=1; shift
      ;;
    --file)
      [ $# -ge 2 ] || die "--file requires a Compose file path"
      CLI_FILE="$2"; shift 2
      ;;
    --env-file)
      [ $# -ge 2 ] || die "--env-file requires a path"
      CLI_ENV_FILE="$2"; shift 2
      ;;
    --no-local)
      INCLUDE_LOCAL=0; shift
      ;;
    --render)
      DO_RENDER=1
      if [ $# -ge 2 ] && [[ "$2" != -* ]]; then
        RENDER_OUT="$2"; shift 2
      else
        shift
      fi
      ;;
    --dry-run)
      DRY_RUN=1; shift
      ;;
    --allow-remove-services)
      ALLOW_REMOVE=1; shift
      ;;
    --resolve-image)
      [ $# -ge 2 ] || die "--resolve-image requires always|changed|never"
      RESOLVE_IMAGE="$2"; shift 2
      ;;
    --)
      shift
      while [ $# -gt 0 ]; do POSITIONAL+=("$1"); shift; done
      ;;
    -*)
      die "Unknown option: $1"
      ;;
    *)
      POSITIONAL+=("$1"); shift
      ;;
  esac
done

[ "${#POSITIONAL[@]}" -ge 1 ] || { usage >&2; exit 2; }
[ "${#POSITIONAL[@]}" -le 2 ] || die "Too many positional arguments: ${POSITIONAL[*]}"

STACK_DIR="$(resolve_stack_dir "${POSITIONAL[0]}")"

# --- Load configuration layers: stack/deploy.conf -> base/.env -> stack/.env -> --env-file ---
load_kv_file "$STACK_DIR/deploy.conf"
load_kv_file "$BASE_DIR/.env" "skip_blank_control"
load_kv_file "$STACK_DIR/.env" "skip_blank_control"
if [ -n "$CLI_ENV_FILE" ]; then
  [ -f "$CLI_ENV_FILE" ] || die "Env file not found: $CLI_ENV_FILE"
  load_kv_file "$CLI_ENV_FILE" "skip_blank_control"
fi

# Resolve stack name
if [ "${#POSITIONAL[@]}" -eq 2 ]; then
  STACK="${POSITIONAL[1]}"
elif [ -n "${ENV_MAP[DEPLOY_STACK]:-}" ]; then
  STACK="${ENV_MAP[DEPLOY_STACK]}"
else
  STACK="$(basename "$STACK_DIR")"
fi

if [[ ! "$STACK" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]]; then
  die "Invalid stack name: $STACK"
fi

# Resolve Compose base file and optional local override
COMPOSE_FILE="${CLI_FILE:-$STACK_DIR/${STACK}.yaml}"
if [ -L "$COMPOSE_FILE" ] || [ ! -f "$COMPOSE_FILE" ]; then
  available="$(find "$STACK_DIR" -maxdepth 1 -type f -name '*.yaml' ! -name '*.local*' -printf '%f\n' | sort | paste -sd ', ' -)"
  die "Compose file not found: $COMPOSE_FILE (available in $STACK_DIR: ${available:-none})"
fi

LOCAL_FILE=""
if [ "$INCLUDE_LOCAL" -eq 1 ]; then
  candidate_local="$STACK_DIR/${STACK}.local.yaml"
  if [ -L "$candidate_local" ]; then
    die "Refusing symlinked local override: $candidate_local"
  fi
  if [ -f "$candidate_local" ]; then
    LOCAL_FILE="$candidate_local"
  fi
fi

# Resolve driver (stack-specific key -> DEPLOY_DRIVER -> CLI)
stack_key_upper="$(printf '%s' "$STACK" | tr '[:lower:]-' '[:upper:]_')"
stack_driver_var="DEPLOY_DRIVER_${stack_key_upper}"
DRIVER="${CLI_DRIVER:-${ENV_MAP[$stack_driver_var]:-${ENV_MAP[DEPLOY_DRIVER]:-ssh}}}"
case "$DRIVER" in
  ssh|portainer) ;;
  *) die "Unknown deploy driver '$DRIVER' (expected: ssh or portainer)" ;;
esac

if [ "$ALLOW_REMOVE" -eq 0 ] && [ "${ENV_MAP[ALLOW_REMOVE_SERVICES]:-false}" = "true" ]; then
  ALLOW_REMOVE=1
fi

case "$RESOLVE_IMAGE" in
  always|changed|never) ;;
  *) die "Invalid --resolve-image '$RESOLVE_IMAGE' (expected: always, changed, or never)" ;;
esac

SSH_HOST="${CLI_HOST:-${ENV_MAP[DEPLOY_SSH_HOST]:-}}"
DOCKER_CTX="${CLI_CONTEXT:-${ENV_MAP[DOCKER_CONTEXT]:-}}"

require_cmd docker

# --- Merge base + optional .local.yaml cleanly into a 0600 temp file ---
TMP_DIR="$(mktemp -d -t lean-server-deploy.XXXXXX)"
chmod 700 "$TMP_DIR"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

MERGED_FILE="$TMP_DIR/${STACK}.merged.yaml"
COMPOSE_ARGS=(-c "$COMPOSE_FILE")
if [ -n "$LOCAL_FILE" ]; then
  COMPOSE_ARGS+=(-c "$LOCAL_FILE")
fi

# Validate and merge locally (strip remote DOCKER_HOST during local syntax merge)
(
  umask 077
  env -u DOCKER_HOST -u DOCKER_CONTEXT docker stack config --skip-interpolation "${COMPOSE_ARGS[@]}" > "$MERGED_FILE"
)

if [ "$DO_RENDER" -eq 1 ]; then
  target_out="${RENDER_OUT:-$STACK_DIR/build/${STACK}.gen.yaml}"
  mkdir -p "$(dirname "$target_out")"
  (
    umask 077
    tmp_render="$(mktemp "$(dirname "$target_out")/.render.XXXXXX")"
    cp "$MERGED_FILE" "$tmp_render"
    chmod 600 "$tmp_render"
    mv "$tmp_render" "$target_out"
  )
  local_flag="no"
  [ -n "$LOCAL_FILE" ] && local_flag="yes"
  printf 'Rendered %s (local_override=%s) -> %s\n' \
    "$STACK" "$local_flag" "$target_out"
  exit 0
fi

# --- Discover referenced env vars in merged YAML ---
mapfile -t REFERENCED_VARS < <(extract_referenced_vars "$MERGED_FILE")
declare -A REFERENCED_SET=()
for v in "${REFERENCED_VARS[@]}"; do
  REFERENCED_SET["$v"]=1
done

# --- Resolve content-addressed Docker configs (configs.env & optional local layers) ---
CONFIG_VARS=()
CONFIG_NAMES=()
CONFIG_SOURCES=()
declare -A CONFIG_INDEX=()

process_configs_file() {
  local cfg_file="$1"
  [ -f "$cfg_file" ] || return 0
  if [ -L "$cfg_file" ]; then
    die "Refusing symlinked configs file: $cfg_file"
  fi
  local line_no=0 raw line var rest base_name rel_path src_path hash12 full_name idx
  while IFS= read -r raw || [ -n "$raw" ]; do
    line_no=$((line_no + 1))
    raw="${raw%$'\r'}"
    line="${raw#"${raw%%[![:space:]]*}"}"
    [ -z "$line" ] && continue
    [[ "$line" == \#* ]] && continue
    if [[ "$line" != *=*:* ]]; then
      die "Invalid configs.env entry on line $line_no in $cfg_file (expected VAR=base_name:relative/path)"
    fi
    var="${line%%=*}"
    rest="${line#*=}"
    base_name="${rest%%:*}"
    rel_path="${rest#*:}"
    # Only include configs referenced by this stack's merged YAML
    [ -n "${REFERENCED_SET[$var]:-}" ] || continue
    src_path="$STACK_DIR/$rel_path"
    if [ -L "$src_path" ] || [ ! -f "$src_path" ]; then
      die "Missing or symlinked Docker config source for $var: $src_path"
    fi
    hash12="$(sha256_12 "$src_path")"
    full_name="${base_name}-${hash12}"
    ENV_MAP["$var"]="$full_name"
    if [ -n "${CONFIG_INDEX[$var]+x}" ]; then
      idx="${CONFIG_INDEX[$var]}"
      CONFIG_NAMES[$idx]="$full_name"
      CONFIG_SOURCES[$idx]="$src_path"
    else
      idx="${#CONFIG_VARS[@]}"
      CONFIG_INDEX["$var"]="$idx"
      CONFIG_VARS+=("$var")
      CONFIG_NAMES+=("$full_name")
      CONFIG_SOURCES+=("$src_path")
    fi
  done < "$cfg_file"
}

process_configs_file "$STACK_DIR/configs.env"
process_configs_file "$STACK_DIR/configs.${STACK}.env"
if [ "$INCLUDE_LOCAL" -eq 1 ]; then
  process_configs_file "$STACK_DIR/configs.local.env"
  process_configs_file "$STACK_DIR/configs.${STACK}.local.env"
fi

# --- Preflight required variables ---
mapfile -t REQUIRED_VARS < <(extract_required_vars "$MERGED_FILE")
MISSING_VARS=()
for v in "${REQUIRED_VARS[@]}"; do
  if [ -z "${ENV_MAP[$v]:-}" ]; then
    MISSING_VARS+=("$v")
  fi
done
if [ "${#MISSING_VARS[@]}" -gt 0 ]; then
  die "Missing required environment variable(s) for stack '$STACK': ${MISSING_VARS[*]}"
fi

# --- Driver-specific preflight ---
if [ "$DRIVER" = "portainer" ]; then
  if [ "$ALLOW_REMOVE" -ne 1 ]; then
    die "portainer driver (ptctools) cannot diff remote service inventory; use --driver ssh or pass --allow-remove-services"
  fi
  require_cmd uvx
  p_url="${ENV_MAP[PORTAINER_URL]:-${PORTAINER_URL:-}}"
  p_tok="${ENV_MAP[PORTAINER_ACCESS_TOKEN]:-${PORTAINER_ACCESS_TOKEN:-}}"
  if [ "$DRY_RUN" -eq 0 ] && { [ -z "$p_url" ] || [ -z "$p_tok" ]; }; then
    die "PORTAINER_URL and PORTAINER_ACCESS_TOKEN must be set for --driver portainer"
  fi
elif [ "$DRIVER" = "ssh" ]; then
  if [ "$DRY_RUN" -eq 0 ] && [ "$CLI_LOCAL" -eq 0 ] && [ -z "$SSH_HOST" ] && [ -z "$DOCKER_CTX" ] && [ -z "${ENV_MAP[DOCKER_HOST]:-}" ] && [ -z "${DOCKER_HOST:-}" ]; then
    die "Set DEPLOY_SSH_HOST in .env, pass --host <ssh-alias> / --context <name>, or pass --local on the Swarm manager node"
  fi
fi

# --- Print plan / dry-run ---
printf 'Stack:   %s (%s)\n' "$STACK" "$COMPOSE_FILE"
if [ -n "$LOCAL_FILE" ]; then
  printf 'Local:   %s (auto-merged)\n' "$LOCAL_FILE"
else
  printf 'Local:   none\n'
fi
if [ "$DRIVER" = "ssh" ]; then
  if [ "$CLI_LOCAL" -eq 1 ]; then
    ssh_target="unix:///var/run/docker.sock"
  else
    ssh_target="${SSH_HOST:-${DOCKER_CTX:-${ENV_MAP[DOCKER_HOST]:-${DOCKER_HOST:-unset}}}}"
  fi
  printf 'Driver:  ssh (target=%s)\n' "$ssh_target"
else
  printf 'Driver:  portainer (uvx ptctools)\n'
fi

if [ "$DRY_RUN" -eq 1 ]; then
  printf 'Planned commands (dry-run; no remote changes):\n'
  for i in "${!CONFIG_NAMES[@]}"; do
    if [ "$DRIVER" = "ssh" ]; then
      printf '  %s\n' "$(quote_cmd docker config create "${CONFIG_NAMES[$i]}" "${CONFIG_SOURCES[$i]}")"
    else
      printf '  %s\n' "$(quote_cmd uvx ptctools docker config set -n "${CONFIG_NAMES[$i]}" -f "${CONFIG_SOURCES[$i]}")"
    fi
  done
  if [ "$DRIVER" = "ssh" ]; then
    deploy_cmd=(docker stack deploy --resolve-image "$RESOLVE_IMAGE")
    [ "$ALLOW_REMOVE" -eq 1 ] && deploy_cmd+=(--prune)
    deploy_cmd+=(-c "<merged:${STACK}.yaml>" "$STACK")
    printf '  %s\n' "$(quote_cmd "${deploy_cmd[@]}")"
  else
    printf '  %s\n' "$(quote_cmd uvx ptctools docker stack deploy -n "$STACK" -f "<merged:${STACK}.yaml>" --env-file "<generated-env:${STACK}>")"
  fi
  exit 0
fi

# --- Build scoped operational environment ---
OP_ENV=()
build_op_env_args "$DRIVER" OP_ENV

mapfile -t EXPECTED_SERVICES < <(extract_compose_services "$MERGED_FILE")

if [ "$DRIVER" = "ssh" ]; then
  # Verify Swarm manager
  swarm_ctl="$(env -i "${OP_ENV[@]}" docker info --format '{{.Swarm.ControlAvailable}}' 2>&1)" \
    || die "Cannot reach Docker target: $swarm_ctl"
  [ "${swarm_ctl,,}" = "true" ] || die "Docker target is not a Swarm manager (ControlAvailable=$swarm_ctl)"

  # Removal preflight when --allow-remove-services is not set
  if [ "$ALLOW_REMOVE" -ne 1 ]; then
    set +e
    inv_out="$(env -i "${OP_ENV[@]}" docker stack services "$STACK" --format '{{.Name}}' 2>&1)"
    inv_rc=$?
    set -e
    if [ "$inv_rc" -ne 0 ]; then
      if [[ ! "$inv_out" =~ ^[Nn]othing\ found\ in\ stack:[[:space:]]*${STACK}$ ]] && \
         [[ ! "$inv_out" =~ ^[Nn]o\ such\ stack:[[:space:]]*${STACK}$ ]]; then
        die "Cannot inspect remote services for stack '$STACK': $inv_out"
      fi
    else
      declare -A EXP_SET=()
      for s in "${EXPECTED_SERVICES[@]}"; do EXP_SET["${STACK}_${s}"]=1; done
      WOULD_REMOVE=()
      while IFS= read -r cur_svc; do
        [ -z "$cur_svc" ] && continue
        if [ -z "${EXP_SET[$cur_svc]:-}" ]; then
          WOULD_REMOVE+=("$cur_svc")
        fi
      done <<< "$inv_out"
      if [ "${#WOULD_REMOVE[@]}" -gt 0 ]; then
        die "Deployment would remove services: ${WOULD_REMOVE[*]}. Re-run with --allow-remove-services after review."
      fi
    fi
  fi

  # Create missing content-addressed Docker configs
  for i in "${!CONFIG_NAMES[@]}"; do
    cfg_name="${CONFIG_NAMES[$i]}"
    cfg_src="${CONFIG_SOURCES[$i]}"
    existing="$(env -i "${OP_ENV[@]}" docker config ls --filter "name=${cfg_name}" --format '{{.Name}}' 2>&1)" \
      || die "Cannot inspect Docker config '$cfg_name': $existing"
    if ! printf '%s\n' "$existing" | grep -Fxq "$cfg_name"; then
      env -i "${OP_ENV[@]}" docker config create "$cfg_name" "$cfg_src" >/dev/null
      printf 'Created Docker config: %s\n' "$cfg_name"
    else
      printf 'Reusing Docker config: %s\n' "$cfg_name"
    fi
  done

  # Deploy stack with ONLY referenced stack env vars
  STACK_ENV=("${OP_ENV[@]}")
  for v in "${REFERENCED_VARS[@]}"; do
    if [ -n "${ENV_MAP[$v]+x}" ]; then
      STACK_ENV+=("${v}=${ENV_MAP[$v]}")
    fi
  done

  deploy_cmd=(docker stack deploy --resolve-image "$RESOLVE_IMAGE")
  [ "$ALLOW_REMOVE" -eq 1 ] && deploy_cmd+=(--prune)
  deploy_cmd+=(-c "$MERGED_FILE" "$STACK")
  env -i "${STACK_ENV[@]}" "${deploy_cmd[@]}"

  # Readback verification
  actual_svcs="$(env -i "${OP_ENV[@]}" docker stack services "$STACK" --format '{{.Name}}')"
  MISSING_SVCS=()
  for s in "${EXPECTED_SERVICES[@]}"; do
    if ! printf '%s\n' "$actual_svcs" | grep -Fxq "${STACK}_${s}"; then
      MISSING_SVCS+=("${STACK}_${s}")
    fi
  done
  if [ "${#MISSING_SVCS[@]}" -gt 0 ]; then
    die "Post-deploy verification failed; missing services: ${MISSING_SVCS[*]}"
  fi
  printf '\nLive stack status:\n'
  env -i "${OP_ENV[@]}" docker stack services "$STACK"
else
  # Portainer driver (uvx ptctools)
  for i in "${!CONFIG_NAMES[@]}"; do
    cfg_name="${CONFIG_NAMES[$i]}"
    cfg_src="${CONFIG_SOURCES[$i]}"
    set +e
    get_out="$(env -i "${OP_ENV[@]}" uvx ptctools docker config get -n "$cfg_name" 2>&1)"
    get_rc=$?
    set -e
    if [ "$get_rc" -eq 0 ]; then
      printf 'Reusing Portainer config: %s\n' "$cfg_name"
    elif [[ "$get_out" =~ [Cc]onfig[[:space:]]\'${cfg_name}\'[[:space:]]not[[:space:]]found ]]; then
      env -i "${OP_ENV[@]}" uvx ptctools docker config set -n "$cfg_name" -f "$cfg_src"
      printf 'Created Portainer config: %s\n' "$cfg_name"
    else
      die "Cannot inspect Portainer config '$cfg_name': $get_out"
    fi
  done

  # Write strictly scoped 0600 env file for ptctools
  PTC_ENV_FILE="$TMP_DIR/${STACK}.env"
  (
    umask 077
    : > "$PTC_ENV_FILE"
    for v in "${REFERENCED_VARS[@]}"; do
      if [ -n "${ENV_MAP[$v]+x}" ]; then
        val="${ENV_MAP[$v]}"
        if [[ "$val" == *$'\n'* ]] || [[ "$val" == *$'\r'* ]]; then
          die "Environment variable '$v' contains a newline and cannot be sent to ptctools"
        fi
        printf '%s=%s\n' "$v" "$val" >> "$PTC_ENV_FILE"
      fi
    done
    chmod 600 "$PTC_ENV_FILE"
  )

  # Omit --ownership to preserve existing AdministratorsOnly / team ResourceControl
  env -i "${OP_ENV[@]}" uvx ptctools docker stack deploy \
    -n "$STACK" \
    -f "$MERGED_FILE" \
    --env-file "$PTC_ENV_FILE"

  printf '\nSubmitted stack "%s" via Portainer. Verify remote task health separately (e.g. DOCKER_HOST=ssh://<host> docker stack ps %s).\n' \
    "$STACK" "$STACK"
fi
