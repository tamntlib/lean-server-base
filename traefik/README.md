# Traefik Ingress Stack

Shared Traefik v3 Swarm ingress listening on host ports `80/tcp` and `443/tcp` (preserving Cloudflare client IPs via `mode: host`) with Let's Encrypt Cloudflare DNS-01 TLS.

## Prerequisites

1. Create the independent attachable `public` overlay network once on the Swarm manager:
   ```bash
   docker network create --driver overlay --attachable public
   ```
2. Provision or verify the external ACME certificate volume on the node identified by `TRAEFIK_NODE_ID`:
   - **Fresh server without Portainer:** create `docker volume create traefik-letsencrypt-data` on the manager node and set `TRAEFIK_ACME_VOLUME=traefik-letsencrypt-data` in `traefik/.env`.
   - **Existing server with historical Portainer ACME volume:** leave `TRAEFIK_ACME_VOLUME` unset (defaults to `portainer_traefik-letsencrypt-data`) and confirm `TRAEFIK_NODE_ID` points to the node holding that volume.
   > Swarm can silently create an empty local volume if `TRAEFIK_NODE_ID` points to a node that does not hold your existing certificate store.
3. Configure `traefik/.env` (`chmod 600 traefik/.env`) from `traefik/.env.example`.

## Deploy

Default driver is `ssh` (configured in `deploy.conf`):

```bash
./scripts/deploy-stack.sh traefik --dry-run
./scripts/deploy-stack.sh traefik
```
