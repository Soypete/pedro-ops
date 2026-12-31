# Shared data services

One Postgres and one Redis for the apps on this cluster. New apps get a database
and a Redis user here, not an instance of their own.

| | Postgres | Redis |
|---|---|---|
| What | CNPG cluster `openwebui-db` (2 instances) | Deployment `shared-redis`, Redis 8.8.0 |
| Address | `openwebui-db-rw.openwebui.svc.cluster.local:5432` | `shared-redis.openwebui.svc.cluster.local:6379` |
| Manifest | `k8s/openwebui/postgres.yaml` | `20-` to `23-redis-*.yaml` here |
| Backups | barman-cloud, daily, to SeaweedFS | none: apps can rebuild what they keep here |

**Status:** nothing here is applied yet. [RUNBOOK.md](RUNBOOK.md) has the steps.

## Who uses what

This table is the list of record. Update it in the same PR that adds an app.

| App | Namespace | Database | Postgres role | Redis user | Redis keys | Secret the app reads |
|---|---|---|---|---|---|---|
| Open WebUI | `openwebui` | `openwebui` | `postgres` (as before) | `openwebui` | all (uses `open-webui:*`) | `openwebui-secrets` (`DATABASE_URL`), `openwebui-shared-data` (`REDIS_URL`) |
| Pedro | `chatbot` | `pedro` | `pedro` | `pedro` | `pedro:*` | `pedro-shared-data` (`POSTGRES_URL`, `REDIS_URL`) |
| redis_exporter | `openwebui` | none | none | `exporter` | none, statistics only | `shared-redis-auth` |

`kei-db` is separate on purpose and is not part of this.

## Rules for apps

- **Prefix every Redis key** with the app's name, and **set a TTL** on it. When
  Redis reaches 512mb it evicts only keys that have a TTL. If none do, every
  app's writes fail.
- An app can read and write only its own keys. `SCAN` still returns the *names*
  of other apps' keys, so do not put anything private in a key name.
- `connectionLimit` in `postgres.yaml` caps each role. The cluster allows 100
  connections in total.

## Add an app

1. In git:
   - a role under `spec.managed.roles` in `k8s/openwebui/postgres.yaml`
   - a `Database` in `10-databases.yaml`
   - a `user` line in `users.acl.tmpl` in `20-redis-config.yaml`, with only the
     commands the app needs
   - a row in the table above
2. Create its Secrets. The script lists anything still missing from step 1:

   ```sh
   ./scripts/shared-data-add-app.sh --app myapp --namespace myapp --postgres --redis
   ```

3. Apply. **The Secret must exist before Redis restarts**: Redis refuses to start
   if a user in the ACL has no password. The restart drops every app's Redis
   connection for a few seconds.

   ```sh
   kubectl apply -f k8s/openwebui/postgres.yaml
   kubectl apply -f k8s/shared-data/
   kubectl -n openwebui rollout restart deploy/shared-redis
   ```

## Change a password

The script never replaces a password. Delete the old one, then run it again:

- **Redis:** remove key `<app>` from `openwebui/shared-redis-auth`, run the
  script, restart `shared-redis`, restart the app.
- **Postgres:** delete `openwebui/openwebui-db-<app>`, run the script, restart the
  app. CNPG applies the new password by itself.
