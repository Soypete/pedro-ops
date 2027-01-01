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
| Open WebUI | `openwebui` | `openwebui` | `postgres` (as before) | `openwebui` | `open-webui:*` | `openwebui-secrets` (`DATABASE_URL`), `openwebui-shared-data` (`REDIS_URL`) |
| Pedro | `chatbot` | `pedro` | `pedro` | `pedro` | `pedro:*` | `pedro-shared-data` (`POSTGRES_URL`, `REDIS_URL`) |
| redditwatch | `redditwatch` | `redditwatch` | `redditwatch` | none | none | `redditwatch-secrets` (`POSTGRES_URL`, copied from `redditwatch-shared-data`) |
| redis_exporter | `openwebui` | none | none | `exporter` | none, statistics only | `shared-redis-auth` |

`kei-db` is separate on purpose and is not part of this.

## Rules for apps

- **Prefix every Redis key** with the app's name, and **set a TTL** on it. When
  Redis reaches 512mb it evicts only keys that have a TTL. If none do, every
  app's writes fail.
- An app can read and write only its own keys. `SCAN` still returns the *names*
  of other apps' keys, so do not put anything private in a key name.
- An app gets only the commands it needs. Nobody has `FLUSHALL`, `FLUSHDB`,
  `KEYS`, `CONFIG SET` or `DEBUG`. To clear an app's keys, delete them one by one.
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
   connection for a few seconds. Restart Open WebUI after it: the app reconnects,
   but one of its background cleanup tasks does not start again by itself.

   ```sh
   kubectl apply -f k8s/openwebui/postgres.yaml
   kubectl apply -f k8s/shared-data/
   kubectl -n openwebui rollout restart deploy/shared-redis
   kubectl -n openwebui rollout status deploy/shared-redis
   kubectl -n openwebui rollout restart deploy/openwebui-open-webui
   ```

## When Redis refuses a command

Each app's allowed keys, channels and commands are its `user` line in
`users.acl.tmpl` in `20-redis-config.yaml`. A new app version can need more.

**Spot it.** In Prometheus, any increase here means an app was refused:

```
increase(redis_acl_access_denied_cmd_total[15m])       # a command
increase(redis_acl_access_denied_key_total[15m])       # a key outside its prefix
increase(redis_acl_access_denied_channel_total[15m])   # a pub/sub channel
```

Then find it in the app's log. Redis answers `NOPERM`, but **Open WebUI's log does
not contain that word**:

```sh
kubectl -n openwebui logs deploy/openwebui-open-webui --since=1h \
  | grep -iE 'no permissions|NoPermissionError|ACL failure|(receive from|publish to) redis'
```

| Log says | Add to the user's line |
|---|---|
| `has no permissions to run the 'xyz' command` | `+xyz`, **after** `-@admin -@dangerous`, which would otherwise remove it |
| `No permissions to access a key` | `~prefix:*`; find the prefix in the app's source |
| `No permissions to access a channel` | `&channel` |
| `Cannot receive from redis` or `Cannot publish to redis`, while the channel counter rises | `&channel`; the app hides the real reason |

**Widen it.** Add only what was refused, never another app's prefix. Apply, then
restart Redis and Open WebUI:

```sh
kubectl apply -f k8s/shared-data/20-redis-config.yaml
kubectl -n openwebui rollout restart deploy/shared-redis
kubectl -n openwebui rollout status deploy/shared-redis
kubectl -n openwebui rollout restart deploy/openwebui-open-webui
```

If Redis does not start, the line has a mistake; its log names it
(`Aborting Redis startup because of ACL errors`). Revert the file and repeat.

## Change a password

The script never replaces a password. Delete the old one, then run it again:

- **Redis:** remove key `<app>` from `openwebui/shared-redis-auth`, run the
  script, restart `shared-redis`, restart the app and Open WebUI.
- **Postgres:** delete `openwebui/openwebui-db-<app>`, run the script, restart the
  app. CNPG applies the new password by itself. For redditwatch, also repeat the
  Secret copy in RUNBOOK.md step 7.
