#!/usr/bin/env bash
# Offline unit tests for scripts/deploy-stack.sh (uses stubbed docker/uvx).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPLOY="$REPO_ROOT/scripts/deploy-stack.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ok() { PASS=$((PASS + 1)); printf 'PASS: %s\n' "$*"; }

# 1. Syntax check all scripts
bash -n "$REPO_ROOT/scripts/deploy-stack.sh"
bash -n "$REPO_ROOT/scripts/cleanup-configs.sh"
ok "bash -n passes on all base scripts"

# Create stub bin directory (fake docker + fake uvx for offline tests)
STUB_BIN="$TMP/bin"
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "$1" = "stack" ] && [ "$2" = "config" ]; then
  # Minimal deterministic YAML merge stub for unit testing without Docker daemon
  shift 2
  files=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --skip-interpolation) shift ;;
      -c) files+=("$2"); shift 2 ;;
      *) shift ;;
    esac
  done
  printf 'version: "3.13"\n'
  cat "${files[@]}"
  exit 0
fi
printf 'UNEXPECTED_DOCKER_CALL: %s\n' "$*" >&2
exit 99
EOF
cat > "$STUB_BIN/uvx" <<'EOF'
#!/usr/bin/env bash
printf 'UNEXPECTED_UVX_CALL: %s\n' "$*" >&2
exit 99
EOF
chmod +x "$STUB_BIN/docker" "$STUB_BIN/uvx"

# Build an isolated copy of base scripts + fixture stack
BASE_FIX="$TMP/base"
mkdir -p "$BASE_FIX/scripts" "$BASE_FIX/custom/demo/configs"
cp "$DEPLOY" "$BASE_FIX/scripts/deploy-stack.sh"
chmod +x "$BASE_FIX/scripts/deploy-stack.sh"

cat > "$BASE_FIX/.env" <<'EOF'
DEPLOY_SSH_HOST=base-ssh-host
PORTAINER_URL=https://portainer.example.test
PORTAINER_ACCESS_TOKEN=dummy-token
EOF

cat > "$BASE_FIX/custom/demo/deploy.conf" <<'EOF'
DEPLOY_DRIVER=portainer
DEPLOY_STACK=demo
EOF

cat > "$BASE_FIX/custom/demo/configs/app.yaml" <<'EOF'
hello: world
EOF

cat > "$BASE_FIX/custom/demo/configs.env" <<'EOF'
DEMO_CFG_NAME=demo_app-yaml:configs/app.yaml
UNUSED_CFG_NAME=demo_unused:configs/does-not-exist.yaml
EOF

cat > "$BASE_FIX/custom/demo/demo.yaml" <<'EOF'
services:
  app:
    image: alpine:3.20
    environment:
      REQUIRED_SECRET: ${REQUIRED_SECRET}
      OPT_VAR: ${OPT_VAR:-default}
      ESCAPED: $${NOT_A_VAR}
configs:
  app-cfg:
    name: ${DEMO_CFG_NAME:-demo_app-yaml}
    external: true
EOF

cat > "$BASE_FIX/custom/demo/demo.local.yaml" <<'EOF'
# LOCAL_OVERRIDE_MARKER
EOF

cat > "$BASE_FIX/custom/demo/.env" <<'EOF'
REQUIRED_SECRET='s3cr3t$with;special*chars'
EOF

# 2. Portainer driver requires --allow-remove-services
set +e
out="$(PATH="$STUB_BIN:$PATH" "$BASE_FIX/scripts/deploy-stack.sh" custom/demo --dry-run 2>&1)"
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "Expected portainer dry-run without --allow-remove-services to fail"
[[ "$out" == *"--allow-remove-services"* ]] || fail "Expected --allow-remove-services message, got: $out"
ok "portainer driver enforces --allow-remove-services gate"

# 3. Portainer dry-run auto-merges local override, hashes ONLY referenced configs, prints exact commands
expected_hash="$(sha256sum "$BASE_FIX/custom/demo/configs/app.yaml" | awk '{print substr($1,1,12)}')"
out="$(PATH="$STUB_BIN:$PATH" "$BASE_FIX/scripts/deploy-stack.sh" custom/demo --dry-run --allow-remove-services)"
[[ "$out" == *"Local:   $BASE_FIX/custom/demo/demo.local.yaml (auto-merged)"* ]] || fail "Expected auto-merged local override, got: $out"
[[ "$out" == *"demo_app-yaml-${expected_hash}"* ]] || fail "Expected hashed config demo_app-yaml-${expected_hash}, got: $out"
[[ "$out" != *"UNUSED_CFG_NAME"* ]] || fail "Unreferenced config should be skipped"
[[ "$out" == *"uvx ptctools docker stack deploy -n demo"* ]] || fail "Expected ptctools deploy command, got: $out"
[[ "$out" != *"--ownership"* ]] || fail "Must not pass --ownership to ptctools"
ok "portainer dry-run auto-merges local override and computes exact content hash"

# 4. CLI --driver ssh overrides deploy.conf and inherits DEPLOY_SSH_HOST from base/.env
out="$(PATH="$STUB_BIN:$PATH" "$BASE_FIX/scripts/deploy-stack.sh" custom/demo --driver ssh --dry-run)"
[[ "$out" == *"Driver:  ssh (target=base-ssh-host)"* ]] || fail "Expected base/.env DEPLOY_SSH_HOST, got: $out"
[[ "$out" == *"docker config create demo_app-yaml-${expected_hash}"* ]] || fail "Expected docker config create, got: $out"
[[ "$out" == *"docker stack deploy --resolve-image always -c"* ]] || fail "Expected docker stack deploy, got: $out"
[[ "$out" != *"--prune"* ]] || fail "SSH dry-run without --allow-remove-services must not include --prune"
ok "CLI --driver ssh overrides deploy.conf, inherits base/.env, omits --prune by default"

# 5. --render writes 0600 file containing local override marker
render_path="$TMP/demo.gen.yaml"
PATH="$STUB_BIN:$PATH" "$BASE_FIX/scripts/deploy-stack.sh" custom/demo --render "$render_path" >/dev/null
mode="$(stat -c '%a' "$render_path")"
[ "$mode" = "600" ] || fail "Expected rendered file mode 600, got $mode"
grep -q "LOCAL_OVERRIDE_MARKER" "$render_path" || fail "Expected local override marker in rendered file"
ok "--render writes mode 0600 merged YAML including .local.yaml"

# 6. --no-local omits .local.yaml
render_pub="$TMP/demo.pub.yaml"
PATH="$STUB_BIN:$PATH" "$BASE_FIX/scripts/deploy-stack.sh" custom/demo --no-local --render "$render_pub" >/dev/null
! grep -q "LOCAL_OVERRIDE_MARKER" "$render_pub" || fail "--no-local should omit .local.yaml"
ok "--no-local omits .local.yaml"

# 7. Missing required var fails closed
rm "$BASE_FIX/custom/demo/.env"
set +e
out="$(PATH="$STUB_BIN:$PATH" "$BASE_FIX/scripts/deploy-stack.sh" custom/demo --driver ssh --dry-run 2>&1)"
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "Expected missing REQUIRED_SECRET to fail"
[[ "$out" == *"REQUIRED_SECRET"* ]] || fail "Expected REQUIRED_SECRET in error, got: $out"
[[ "$out" != *"NOT_A_VAR"* ]] || fail "Escaped $${NOT_A_VAR} must not be treated as required var"
ok "missing required env var fails closed and ignores escaped \$\$ vars"

# 8. Blank DEPLOY_DRIVER= in base/.env does NOT override stack/deploy.conf
cat > "$BASE_FIX/custom/demo/.env" <<'EOF'
REQUIRED_SECRET=ok
EOF
printf 'DEPLOY_DRIVER=\n' >> "$BASE_FIX/.env"
out="$(PATH="$STUB_BIN:$PATH" "$BASE_FIX/scripts/deploy-stack.sh" custom/demo --dry-run --allow-remove-services)"
[[ "$out" == *"Driver:  portainer (uvx ptctools)"* ]] || fail "Blank DEPLOY_DRIVER= in base/.env should preserve deploy.conf, got: $out"
ok "blank DEPLOY_DRIVER= in base/.env preserves stack deploy.conf"

# 9. Non-empty DEPLOY_DRIVER=ssh in base/.env switches ALL stacks to SSH-only (no-Portainer workflow)
cat > "$BASE_FIX/.env" <<'EOF'
DEPLOY_DRIVER=ssh
DEPLOY_SSH_HOST=ssh-only-host
EOF
out="$(PATH="$STUB_BIN:$PATH" "$BASE_FIX/scripts/deploy-stack.sh" custom/demo --dry-run)"
[[ "$out" == *"Driver:  ssh (target=ssh-only-host)"* ]] || fail "Expected base/.env DEPLOY_DRIVER=ssh to override deploy.conf, got: $out"
[[ "$out" == *"docker stack deploy --resolve-image always -c"* ]] || fail "Expected ssh docker stack deploy, got: $out"
ok "base/.env DEPLOY_DRIVER=ssh overrides deploy.conf for Portainer-less SSH-only workflow"

# 10. Per-stack .env overrides base/.env DEPLOY_DRIVER=ssh
cat > "$BASE_FIX/custom/demo/.env" <<'EOF'
REQUIRED_SECRET=ok
DEPLOY_DRIVER=portainer
EOF
out="$(PATH="$STUB_BIN:$PATH" "$BASE_FIX/scripts/deploy-stack.sh" custom/demo --dry-run --allow-remove-services)"
[[ "$out" == *"Driver:  portainer (uvx ptctools)"* ]] || fail "Expected stack/.env DEPLOY_DRIVER=portainer to override base/.env, got: $out"
ok "stack/.env DEPLOY_DRIVER overrides base/.env"

# 11. --local targets unix:///var/run/docker.sock for direct on-server SSH-less deploys
out="$(PATH="$STUB_BIN:$PATH" "$BASE_FIX/scripts/deploy-stack.sh" custom/demo --driver ssh --local --dry-run)"
[[ "$out" == *"Driver:  ssh (target=unix:///var/run/docker.sock)"* ]] || fail "Expected --local socket target, got: $out"
ok "--local targets local Docker socket for direct manager-node deploys"

# 12. configs.local.env adds/overrides hashed configs when local is enabled and is skipped on --no-local
cat > "$BASE_FIX/custom/demo/configs/extra.local.txt" <<'EOF'
local-config-data
EOF
cat > "$BASE_FIX/custom/demo/demo.local.yaml" <<'EOF'
# LOCAL_OVERRIDE_MARKER
# ${EXTRA_LOCAL_CFG_NAME:-demo_extra}
EOF
cat > "$BASE_FIX/custom/demo/configs.local.env" <<'EOF'
EXTRA_LOCAL_CFG_NAME=demo_extra:configs/extra.local.txt
EOF
extra_hash="$(sha256sum "$BASE_FIX/custom/demo/configs/extra.local.txt" | awk '{print substr($1,1,12)}')"
out="$(PATH="$STUB_BIN:$PATH" "$BASE_FIX/scripts/deploy-stack.sh" custom/demo --driver ssh --dry-run)"
[[ "$out" == *"docker config create demo_extra-${extra_hash}"* ]] || fail "Expected configs.local.env entry in dry-run, got: $out"
out_nolocal="$(PATH="$STUB_BIN:$PATH" "$BASE_FIX/scripts/deploy-stack.sh" custom/demo --driver ssh --no-local --dry-run)"
[[ "$out_nolocal" != *"demo_extra-${extra_hash}"* ]] || fail "--no-local must skip configs.local.env, got: $out_nolocal"
ok "configs.local.env auto-hashes local configs and is skipped with --no-local"

# 13. Duplicate ENV_VAR in configs.local.env replaces (not duplicates) configs.env entry
cat > "$BASE_FIX/custom/demo/configs/app.local.yaml" <<'EOF'
hello: local-override
EOF
cat > "$BASE_FIX/custom/demo/configs.local.env" <<'EOF'
DEMO_CFG_NAME=demo_app-yaml:configs/app.local.yaml
EOF
local_app_hash="$(sha256sum "$BASE_FIX/custom/demo/configs/app.local.yaml" | awk '{print substr($1,1,12)}')"
out_override="$(PATH="$STUB_BIN:$PATH" "$BASE_FIX/scripts/deploy-stack.sh" custom/demo --driver ssh --dry-run)"
[[ "$out_override" == *"demo_app-yaml-${local_app_hash}"* ]] || fail "Expected overridden local hash, got: $out_override"
[[ "$out_override" != *"demo_app-yaml-${expected_hash}"* ]] || fail "Base hash must be replaced, not duplicated, got: $out_override"
ok "configs.local.env replaces duplicate ENV_VAR from configs.env cleanly"

printf '\nAll %d tests passed.\n' "$PASS"
