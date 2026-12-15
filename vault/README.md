# Vault (Infisical) Stacks

Self-hosted Infisical secret manager split into two Swarm stacks so application upgrades never restart PostgreSQL or Redis:

- `vault-data.yaml` → stack `vault-data` (PostgreSQL 16 with `bakabel.type: postgres` + Redis 7 AOF)
- `vault.yaml` → stack `vault` (Infisical v0.167.26 behind Traefik)

## Deploy

```bash
cp vault/.env.example vault/.env && chmod 600 vault/.env

./scripts/deploy-stack.sh vault vault-data --dry-run
./scripts/deploy-stack.sh vault vault-data --allow-remove-services

./scripts/deploy-stack.sh vault vault --dry-run
./scripts/deploy-stack.sh vault vault --allow-remove-services
```
