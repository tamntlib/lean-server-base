# Lean Server Base

Minimal, production-ready Docker Swarm foundation for a single server (or small Swarm cluster) with essential infrastructure stacks, Ubuntu 24.04 CIS hardening, and a unified SSH / Portainer deployment helper.

Portainer is **optional**: you can run either **SSH-only (without Portainer)** or **Portainer + SSH hybrid**.

## Repository Layout

```text
lean-server-base/
├── docs/
│   ├── server-setup.md          # Ubuntu 24.04 CIS hardening + Docker Swarm bootstrap
│   └── deploy-workflow.md       # Unified deploy-stack.sh reference (with & without Portainer)
├── scripts/
│   ├── deploy-stack.sh          # Dual-driver (ssh | portainer) deployer with .local.yaml merge & config hashing
│   └── cleanup-configs.sh       # Safe unused Docker config pruner
├── traefik/                     # Shared Traefik v3 HTTPS ingress (Cloudflare DNS-01)
├── portainer/                   # Optional Portainer CE + Agent (UI & multi-user stack isolation)
├── vault/                       # Optional Infisical secret manager (vault-data + vault)
├── monitoring/                  # Optional Netdata host/container monitoring
├── backup/                      # Optional Bakabel v0.3.2 automated Restic backups
└── custom/                      # Gitignored slot for cloning external app stack repos
```

## Quick Start

1. **Harden & bootstrap the server:** follow [docs/server-setup.md](docs/server-setup.md) (SSH/UFW/PAM/journald CIS baseline, Docker Engine, `docker swarm init`, attachable `public` overlay network).
2. **Configure shared connection defaults (once):**
   ```bash
   cp .env.example .env
   chmod 600 .env
   ```
   - **Without Portainer (SSH-only):** set `DEPLOY_DRIVER=ssh` and `DEPLOY_SSH_HOST=<ssh-alias>` (or `DOCKER_HOST=unix:///var/run/docker.sock` if running directly on the manager node). No `uv`/`ptctools` or `portainer/` stack required.
   - **With Portainer (hybrid):** leave `DEPLOY_DRIVER` commented out and set `DEPLOY_SSH_HOST=<ssh-alias>`, `PORTAINER_URL`, and `PORTAINER_ACCESS_TOKEN`.
3. **Deploy the base stacks you need:**
   - **Without Portainer (SSH-only):**
     ```bash
     # On a fresh server, create the ACME volume once and set TRAEFIK_ACME_VOLUME=traefik-letsencrypt-data in traefik/.env
     cp traefik/.env.example traefik/.env && chmod 600 traefik/.env
     ./scripts/deploy-stack.sh traefik --dry-run
     ./scripts/deploy-stack.sh traefik

     # Optional base stacks (all automatically use ssh via base/.env DEPLOY_DRIVER=ssh)
     ./scripts/deploy-stack.sh monitoring --dry-run
     ./scripts/deploy-stack.sh vault vault-data --dry-run
     ./scripts/deploy-stack.sh vault vault --dry-run
     ./scripts/deploy-stack.sh backup --dry-run
     ```
   - **With Portainer:** deploy `traefik` and `portainer` first, then optional stacks (`monitoring`, `vault`, `backup`) via Portainer:
     ```bash
     cp traefik/.env.example traefik/.env && chmod 600 traefik/.env
     ./scripts/deploy-stack.sh traefik

     cp portainer/.env.example portainer/.env && chmod 600 portainer/.env
     ./scripts/deploy-stack.sh portainer
     ```
4. **Add custom application stack repositories under `custom/`:**
   ```bash
   cd custom
   git clone https://github.com/tamntlib/LiteLLM-X-Server-Config.git
   cd ..

   # Configure custom/LiteLLM-X-Server-Config/.env, then deploy:
   # Without Portainer (DEPLOY_DRIVER=ssh in lean-server-base/.env):
   ./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy-data --dry-run
   ./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy --dry-run

   # With Portainer (default deploy.conf):
   ./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy-data --dry-run --allow-remove-services
   ./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy --dry-run --allow-remove-services
   ```

See [docs/deploy-workflow.md](docs/deploy-workflow.md) for the full SSH-only (no-Portainer) day-2 runbook, configuration precedence, automatic `<stack>.local.yaml` merging, content-addressed `configs.env`, and render/dry-run verification.
