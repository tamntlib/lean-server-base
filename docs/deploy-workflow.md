# Deployment Workflow

All base stacks (`traefik`, `portainer`, `vault`, `monitoring`, `backup`) and external stack repos cloned under `custom/` are deployed through one script: `scripts/deploy-stack.sh`.

Portainer is optional. You can run either the **SSH-only workflow (without Portainer)** or the **Portainer + SSH hybrid workflow**.

## Command Shape

```bash
./scripts/deploy-stack.sh <stack-dir> [stack-name] [options]
```

## Configuration Precedence

Settings are loaded in order from lowest to highest priority:

1. `<stack-dir>/deploy.conf` — tracked non-secret defaults (`DEPLOY_DRIVER`, `DEPLOY_STACK`).
2. `lean-server-base/.env` — gitignored (`0600`) server-wide defaults (`DEPLOY_DRIVER`, `DEPLOY_SSH_HOST`, `DOCKER_HOST`, `PORTAINER_URL`, `PORTAINER_ACCESS_TOKEN`, `TRAEFIK_ROUTER_*`, `LETSENCRYPT_RESOLVER`). Blank control values (such as an empty `DEPLOY_DRIVER=`) are ignored so copying `.env.example` does not erase `deploy.conf`.
3. `<stack-dir>/.env` — gitignored (`0600`) per-stack secrets and per-stack overrides (including `DEPLOY_DRIVER`).
4. `--env-file <path>` — explicit override file.
5. CLI flags (`--driver`, `--host`, `--context`, `--local`, `--allow-remove-services`, `--no-local`, `--resolve-image`).

Only `${VAR}` variables actually referenced by the merged Compose YAML are passed to `docker stack deploy` (SSH) or written to the temporary `0600` env file for `ptctools` (Portainer).

---

## Workflow A: Without Portainer (SSH-Only)

Use this workflow when you want the lightest possible Swarm setup without deploying `portainer/` or installing `uv` / `ptctools`.

### 1. One-time base configuration

In `lean-server-base/.env` (`chmod 600 .env`), set `DEPLOY_DRIVER=ssh` once so **every** base and `custom/` stack overrides `deploy.conf` and deploys over SSH automatically:

```ini
# Remote deploys from your workstation over SSH (requires docker CLI locally)
DEPLOY_DRIVER=ssh
DEPLOY_SSH_HOST=my-server
```

If you clone and run `lean-server-base` **directly on the Swarm manager server** (no workstation SSH hop), omit `DEPLOY_SSH_HOST` and either set `DOCKER_HOST=unix:///var/run/docker.sock` in `lean-server-base/.env` or pass `--local` on each command.

### 2. Fresh Traefik bootstrap (without Portainer's historical volume)

On the Swarm manager node, create the independent `public` network and a dedicated ACME volume:

```bash
docker network create --driver overlay --attachable public
docker volume create traefik-letsencrypt-data
docker info --format '{{.Swarm.NodeID}}'
```

In `traefik/.env` (`chmod 600 traefik/.env`), set `TRAEFIK_ACME_VOLUME=traefik-letsencrypt-data` alongside `CF_DNS_API_TOKEN`, `LETSENCRYPT_EMAIL`, and `TRAEFIK_NODE_ID`, then deploy:

```bash
./scripts/deploy-stack.sh traefik --dry-run
./scripts/deploy-stack.sh traefik
```

### 3. Deploy optional base stacks and custom apps

Skip `portainer/` completely. Because `DEPLOY_DRIVER=ssh` is active in `lean-server-base/.env`, `deploy-stack.sh` runs automatic remote service-removal preflight checks—so routine deploys do **not** require `--allow-remove-services` (pass `--allow-remove-services` only when intentionally removing a service from a stack):

```bash
# Optional base stacks (configure each stack's .env first)
./scripts/deploy-stack.sh monitoring --dry-run
./scripts/deploy-stack.sh monitoring

./scripts/deploy-stack.sh vault vault-data --dry-run
./scripts/deploy-stack.sh vault vault-data
./scripts/deploy-stack.sh vault vault --dry-run
./scripts/deploy-stack.sh vault vault

./scripts/deploy-stack.sh backup --dry-run
./scripts/deploy-stack.sh backup

# External app repo cloned into custom/
./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy-data --dry-run
./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy-data

./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy --dry-run
./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy
```

### 4. Day-2 operations without Portainer UI

Set `export DOCKER_HOST=ssh://<your-ssh-alias>` (or run directly on the Swarm manager without `DOCKER_HOST`):

| Task (Portainer UI equivalent) | SSH / Swarm CLI command |
|---|---|
| List all stacks | `docker stack ls` |
| Check services & replica counts | `docker stack services llmproxy` |
| Inspect task health & failure errors | `docker stack ps --no-trunc llmproxy` |
| Follow service logs | `docker service logs -f --tail 100 llmproxy_litellm` |
| Pull & rolling-update a floating-tag stack (only restarts services whose upstream digest changed) | `./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy` |
| Pull & update a single service immediately (e.g. `cli-proxy-api`) | `docker service update --image eceasy/cli-proxy-api llmproxy_cli-proxy-api` |
| Force-restart a service without changing config | `docker service update --force llmproxy_litellm` |
| Roll back the last service update | `docker service rollback llmproxy_litellm` |
| Remove a stack (preserves named volumes) | `docker stack rm <stack>` |
| Prune unused hashed Docker configs | `./scripts/cleanup-configs.sh --prefix llmproxy_ --apply` |

> **Why `./scripts/deploy-stack.sh` only restarts changed services:** `deploy-stack.sh` passes `--resolve-image always` (Docker Swarm's default). Swarm checks the registry digest for each image, leaves services with matching digests untouched, and rolling-updates only services with a new digest or changed config/env.

### 5. Moving an existing Portainer-managed server to SSH-only

Swarm stacks deployed by Portainer are ordinary Docker Swarm stacks—migrating to SSH-only causes **zero downtime** and preserves all volumes, networks, and secrets:

1. Keep `TRAEFIK_ACME_VOLUME` unset in `traefik/.env` so Traefik continues mounting the existing `portainer_traefik-letsencrypt-data` volume.
2. Add `DEPLOY_DRIVER=ssh` to `lean-server-base/.env` (and confirm `DEPLOY_SSH_HOST` works).
3. Verify each stack with `--dry-run`, then deploy over SSH as normal.
4. Do not click "Update the stack" in Portainer's Stack Editor afterward; once satisfied, you can remove Portainer itself with `DOCKER_HOST=ssh://<host> docker stack rm portainer`.

---

## Workflow B: With Portainer (Hybrid Default)

Leave `DEPLOY_DRIVER` commented out in `lean-server-base/.env` and set both `DEPLOY_SSH_HOST` and `PORTAINER_URL` + `PORTAINER_ACCESS_TOKEN`. Each stack then uses its tracked `deploy.conf` default:

```bash
# Infrastructure stacks (deploy.conf -> ssh)
./scripts/deploy-stack.sh traefik --dry-run
./scripts/deploy-stack.sh traefik
./scripts/deploy-stack.sh portainer --dry-run
./scripts/deploy-stack.sh portainer

# Portainer-managed stacks (deploy.conf -> portainer)
./scripts/deploy-stack.sh monitoring --dry-run --allow-remove-services
./scripts/deploy-stack.sh backup --dry-run --allow-remove-services
./scripts/deploy-stack.sh vault vault-data --dry-run --allow-remove-services
./scripts/deploy-stack.sh vault vault --dry-run --allow-remove-services
./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy-data --dry-run --allow-remove-services
./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy --dry-run --allow-remove-services

# One-off SSH override on any stack
./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy --driver ssh --dry-run
```

> **Avoid mixing editors:** If you deploy a Portainer-managed stack via `--driver ssh`, Swarm updates cleanly, but Portainer's stored Stack Editor YAML becomes stale—do not later click "Update the stack" inside Portainer's Stack Editor for that stack.

---

## Automatic `<stack>.local.yaml` Merging

If `<stack-dir>/<stack>.local.yaml` exists, `deploy-stack.sh` **always merges it automatically** via `docker stack config --skip-interpolation` into a mode-`0600` file before deploying with **either** `--driver ssh` or `--driver portainer`. Pass `--no-local` only when explicitly rendering or testing public definitions.

To inspect the merged output offline without touching any remote server:

```bash
./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy --render
```

## Content-Addressed Docker Configs (`configs.env`)

Stacks with immutable Docker Swarm configs declare them in `<stack-dir>/configs.env` (or `configs.<stack>.env`). Machine-local private config mappings can be declared in gitignored (`0600`) `configs.local.env` (or `configs.<stack>.local.env`), which are loaded automatically alongside `<stack>.local.yaml` and skipped when `--no-local` is passed:

```ini
ENV_VAR=base_config_name:relative/path/to/file
```

For every entry whose `${ENV_VAR}` is referenced by the stack YAML, `deploy-stack.sh`:

1. Computes `<base_config_name>-<first-12-sha256>`.
2. Checks remote existence (`docker config ls` on `ssh`, `uvx ptctools docker config get` on `portainer`).
3. Reuses the existing config if present, or creates it if missing (failing closed on auth/network errors).

To list or remove unused old configs after an observation window:

```bash
./scripts/cleanup-configs.sh --prefix llmproxy_        # dry-run
./scripts/cleanup-configs.sh --prefix llmproxy_ --apply
```

## SSH vs. Portainer Drivers Summary

| Driver | Default Stacks (`deploy.conf`) | Transport | Notes |
|---|---|---|---|
| `ssh` | `traefik`, `portainer` (or **all stacks** when `DEPLOY_DRIVER=ssh` in `lean-server-base/.env`) | `DOCKER_HOST=ssh://<DEPLOY_SSH_HOST>` (or `--local` on manager) | Runs pre-deploy service-removal diff automatically; `--allow-remove-services` adds `--prune`. |
| `portainer` | `monitoring`, `backup`, `vault`, `vault-data`, `llmproxy`, `llmproxy-data` | `uvx ptctools` | Omits `--ownership` to preserve existing `AdministratorsOnly` / team settings; requires `--allow-remove-services` acknowledgement because `ptctools` cannot diff remote service inventory. |
