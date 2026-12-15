# Bakabel: Optional Automated Backups

Independent Docker Swarm backup stack powered by Bakabel v0.3.2 (100% env-var configured, pinned image digest).

- **Safe auto-init:** initializes an empty repository once and pins `repository_id` in `bakabel-state`; refuses to re-initialize if storage changes or disappears.
- **Schedule:** daily at `02:00 Asia/Ho_Chi_Minh` (`BAKABEL_SCHEDULE` / `BAKABEL_TZ`).
- **Retention:** disabled by default (`BAKABEL_RETENTION=` empty). Enable only after verifying a restore (for example `7d,4w,6m`).

## 1. Configure `backup/.env`

```bash
cp backup/.env.example backup/.env
chmod 600 backup/.env
```

Set `BAKABEL_RESTIC_PASSWORD` (keep an independent off-host copy). For off-host disaster recovery, set `BAKABEL_REPOSITORY=s3:https://...` and the `BAKABEL_AWS_*` variables.

> On a multi-manager Swarm, pin Bakabel to the data manager node in `backup/backup.local.yaml` (`node.id == <manager-node-id>`).

## 2. Label Services to Back Up

Bakabel discovers opted-in services via Swarm `deploy.labels` on the same manager node:

- **PostgreSQL:** `bakabel.type: postgres`
- **SQLite (online WAL-safe `.backup` + `PRAGMA integrity_check`):** `bakabel.type: sqlite` + `bakabel.paths: /data/app.db`
- **Named Docker volume (non-DB files only):** `bakabel.type: volume` + `bakabel.paths: /data`

## 3. Deploy & Operate

```bash
./scripts/deploy-stack.sh backup --dry-run
./scripts/deploy-stack.sh backup --allow-remove-services
```

Common operations inside the running `backup_bakabel` container:

```bash
docker exec <container> bakabel plan
docker exec <container> bakabel run
docker exec <container> bakabel health
docker exec <container> bakabel snapshots
docker exec <container> bakabel restore <snapshot-id> --container <empty-pg-container>
```

> Mounting `/var/run/docker.sock` grants root-equivalent Docker Engine authority even when mounted `:ro`. Protect `.env`, `bakabel-state`, and the repository.
