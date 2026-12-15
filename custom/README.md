# Custom Application Stacks

Clone external application stack repositories here. Everything under `custom/*` (except this README) is ignored by `lean-server-base`'s `.gitignore`, keeping `git status` clean while letting you deploy every stack with one unified command.

## Example: LiteLLM X Server Config

```bash
cd custom
git clone https://github.com/tamntlib/LiteLLM-X-Server-Config.git
cd ..

# Configure secrets inside custom/LiteLLM-X-Server-Config/.env (chmod 600)
./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy-data --dry-run
./scripts/deploy-stack.sh custom/LiteLLM-X-Server-Config llmproxy --dry-run
```

## Contract for a Custom Stack Repo

A folder under `custom/<repo>/` works out of the box with `./scripts/deploy-stack.sh` when it provides:

- `<stack>.yaml` (and optional `<stack>-data.yaml`, etc.)
- Optional `<stack>.local.yaml` (gitignored per-host overrides; automatically merged by `deploy-stack.sh`)
- Optional `deploy.conf` (default `DEPLOY_DRIVER=ssh|portainer` and `DEPLOY_STACK=<default-name>`)
- Optional `configs.env` (content-addressed Docker config mapping: `ENV_VAR=base_name:relative/path`)
- `.env` (gitignored `0600`; inherits shared connection defaults from `lean-server-base/.env`)
