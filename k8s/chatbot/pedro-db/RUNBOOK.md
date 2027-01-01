# RUNBOOK: move Pedro's Postgres to CloudNativePG with tested backups

> **Next (owner decision 2026-12-31):** Pedro and redditwatch move from this cluster
> to their own databases on `openwebui-db`. See [k8s/shared-data/](../../shared-data/README.md).
> `pedro-db` keeps running until that is done and its retirement is approved.

Plan P-0001, Phase 2a. This runbook is for the **owner** (or run under the
owner's go-ahead, off stream). It moves the bare `chatbot/postgres` pod
(`pgvector/pgvector:pg16`, PostgreSQL 16.14, **no volume**) onto a CloudNativePG
cluster (`pedro-db`) with barman-cloud backups to SeaweedFS.

The old pod is **never** deleted, restarted, drained or edited by this runbook.
It keeps running as the rollback target until a separate, later task removes it.

---

## Status (2026-12-24)

The move is done; the sections below are the original plan, kept for the
backups and for any future rebuild.

**Done on pedro-ops (2026-12-22 and 2026-12-24):**
- `pedro-db` runs with **1 instance**, image `ghcr.io/cloudnative-pg/postgresql:16.4`
  (the one openwebui-db uses), on a 5Gi Longhorn volume, with pgvector.
- The superuser secret uses the password the clients already had. CNPG did not
  apply it at bootstrap, so it was set once with `ALTER ROLE`.
- Data came from the old pod's last good data, recovered after the 2026-12-21
  blue1 reboot wiped it (the pod had no volume):
  - `postgres` (Pedro): row counts match the old database.
  - `pedro_agentware` (redditwatch): missed in the first restore, created and
    restored on 2026-12-24; 968 `rw_classifications`, 10 migrations.
- Cutover without a write-freeze or Pedro restart: the existing `postgres`
  Service now selects the CNPG primary (`15-postgres-service.yaml`), and the
  old pod's client connections were ended so clients reconnect through it.
- The old `chatbot/postgres` pod is still running with a stale copy. Rollback:
  point the Service selector back at `run: postgres`. Remove the pod once the
  new database has run well for a while.

**Backups (2026-12-24):**
- cert-manager v1.21.4, installed with `foundry component install cert-manager
  --version v1.21.4` (needed a Foundry fix: the command did not pass cert-manager
  its Helm/Kubernetes clients).
- barman-cloud plugin v0.16.0 (`00-barman-cloud-plugin.yaml`, identical to the
  upstream release manifest apart from comments).
- Bucket `pedro-db` in SeaweedFS. Since 2026-12-26 SeaweedFS S3 requires
  sign-in; `pedro-db-backup` holds the key of the `pedro-db` identity, limited
  to its bucket (key in OpenBAO, `foundry-core/seaweedfs-clients`).
- `20-objectstore.yaml`, the `plugins:` block in `10-cluster.yaml` (WAL
  archiving), and `30-scheduled-backup.yaml` (daily 03:30 UTC) are applied.
  Adding the plugin restarted the single instance: about 3 minutes without a
  database.
- First backup `pedro-db-first-20261224` completed in 8 seconds.
- Restore test: `pedro-db-restore-test` restored from the bucket; row counts
  for every table in `postgres` and `pedro_agentware` match the live cluster,
  and pgvector works. Remove it with
  `kubectl -n chatbot delete cluster pedro-db-restore-test`.

**Not done yet:**
- Backups live in SeaweedFS on refurb, inside the cluster. Copy them off the
  cluster for protection against losing refurb.
- A second instance and a newer 16.x image.
- Rotating the database password, which is a weak default. Pedro's
  `POSTGRES_URL` and redditwatch's secret both change, and Pedro restarts.
- openwebui-db backups: done 2026-12-28, see `k8s/openwebui/BACKUPS.md`.

## Versions used (checked against upstream docs, 2026-12-21)

| Component | Version | Why |
|-----------|---------|-----|
| CloudNativePG operator | **1.30.0** (already installed, `cnpg-system`) | The barman-cloud plugin requires CNPG **>= 1.30**; we are exactly on it. |
| barman-cloud plugin | **v0.16.0** | Latest release; its docs state "the version must be 1.30 or newer". Issue #13 referenced v0.14.0 (requires >= 1.26); v0.16.0 is the current matching release. **This is a deliberate deviation from #13 — noted in the PR.** |
| cert-manager | **v1.21.4** (recommended pin) | Latest patch in the established v1.21 line. v1.22.0 is the newest stable (released 2026-12-17) but is 4 days old; v1.21.4 is the conservative choice. The plugin only requires "cert-manager" with no minimum version. |
| PostgreSQL image | `ghcr.io/cloudnative-pg/postgresql:16.15-standard-trixie@sha256:8b193abf…` | CNPG **standard** image, pinned by digest. Verified via its SBOM to ship `postgresql-16` 16.15 and `postgresql-16-pgvector` **0.8.7**. 16.15 >= the 16.14 currently running, so the copy is a same-major-version `pg_dump`/`pg_restore`. pgvector 0.8.7 >= the 0.8.6 on the old pod. |

---

## Before you apply (prerequisites, in order)

Do these **before** applying any manifest in this directory. Each step is
verified before moving on.

### 1. Install cert-manager

The barman-cloud plugin needs cert-manager for its TLS certificates. `foundry`
should own it: it is already declared in `foundry/stack.yaml`
(`components.cert-manager.enabled: true`) and foundry has install/upgrade
commands for it. It is currently **not** installed (no namespace, no CRDs).

```sh
# Install using foundry's own pinned version:
foundry component install cert-manager

# OR pin explicitly to the recommended version:
foundry component upgrade cert-manager --version v1.21.4
```

Verify:

```sh
kubectl -n cert-manager get pods          # all Running/Ready
kubectl get crd certificates.cert-manager.io   # exists
```

### 2. Install the barman-cloud plugin (v0.16.0)

```sh
kubectl apply --dry-run=server -f k8s/chatbot/pedro-db/00-barman-cloud-plugin.yaml
kubectl apply -f k8s/chatbot/pedro-db/00-barman-cloud-plugin.yaml
```

Verify:

```sh
kubectl get crd objectstores.barmancloud.cnpg.io      # exists
kubectl -n cnpg-system get deploy barman-cloud        # 1/1 Ready
kubectl -n cnpg-system get certificate                # barman-cloud-client, barman-cloud-server = Ready
```

### 3. Create the `pedro-db` bucket

`pedro-db` is now in `DEFAULT_BUCKETS` in `scripts/setup-seaweedfs-buckets.sh`.

```sh
./scripts/setup-seaweedfs-buckets.sh          # creates pedro-db + the rest (idempotent)
# or just this one:
./scripts/setup-seaweedfs-buckets.sh pedro-db
```

### 4. Create the `pedro-db-backup` Secret (placeholders only)

The ObjectStore references this Secret by name; **no values go in git**. The
values are the SeaweedFS S3 access key / secret key. Note: the current
SeaweedFS S3 endpoint runs **without enforced auth** (Velero's BSL has no
credential), so if no dedicated S3 keys are configured, use the SeaweedFS
default/placeholder keys — but keep the Secret so a real key can be dropped in
later without a manifest change.

```sh
kubectl -n chatbot create secret generic pedro-db-backup \
  --from-literal=AWS_ACCESS_KEY_ID='<seaweedfs-s3-access-key>' \
  --from-literal=AWS_SECRET_ACCESS_KEY='<seaweedfs-s3-secret-key>'
```

### 5. Verify a PUT and a GET against the bucket both work

Use a throwaway client pod (remove it afterwards). This proves the S3 path
end-to-end before any backup depends on it.

```sh
kubectl -n chatbot run s3-check --rm -it --restart=Never \
  --image=minio/mc:RELEASE.2024-06-07T02-52-10Z -- sh -c '
    mc alias set seaweed http://seaweedfs-s3.seaweedfs.svc.cluster.local:8333 \
        "<seaweedfs-s3-access-key>" "<seaweedfs-s3-secret-key>" &&
    echo "pedro-db-put-get-$(date +%s)" > /tmp/probe.txt &&
    mc cp /tmp/probe.txt seaweed/pedro-db/probe.txt &&
    mc cat seaweed/pedro-db/probe.txt &&
    mc rm seaweed/pedro-db/probe.txt &&
    echo "PUT+GET OK"
  '
```

Expect `PUT+GET OK`. If the S3 reads are broken (issue #13 noted this happened
before), check `kubectl -n seaweedfs logs deploy/seaweedfs-s3 --tail=50` for
`volume N not found for fileId` and follow the note at the bottom of
`scripts/setup-seaweedfs-buckets.sh`.

### 6. Create the `pedro-db-superuser` Secret (placeholders only)

The Cluster references this for the `postgres` superuser. **No values in git.**

```sh
kubectl -n chatbot create secret generic pedro-db-superuser \
  --type=kubernetes.io/basic-auth \
  --from-literal=username=postgres \
  --from-literal=password="$(openssl rand -base64 36)"
```

Record the generated password somewhere safe (1Password / OpenBao) — it becomes
the new `POSTGRES_URL` password at cutover.

---

## Apply the cluster

```sh
kubectl apply --dry-run=server -f k8s/chatbot/pedro-db/10-cluster.yaml
kubectl apply --dry-run=server -f k8s/chatbot/pedro-db/20-objectstore.yaml
kubectl apply --dry-run=server -f k8s/chatbot/pedro-db/30-scheduled-backup.yaml
kubectl apply -f k8s/chatbot/pedro-db/10-cluster.yaml
kubectl apply -f k8s/chatbot/pedro-db/20-objectstore.yaml
kubectl apply -f k8s/chatbot/pedro-db/30-scheduled-backup.yaml
```

> `--dry-run=server` fails for the `ObjectStore` kind until the plugin CRD from
> step 2 is installed; after step 2 it should pass. If a kind still fails
> server-side dry-run, use `--dry-run=client` for that file.

Verify the cluster is healthy and `vector` is available:

```sh
kubectl -n chatbot get postgresql pedro-db          # status: ClusterInUse / ready
kubectl -n chatbot get pods -l cnpg.io/cluster=pedro-db   # 2/2 Ready
kubectl -n chatbot exec -i pedro-db-1 -- psql -U postgres -d postgres -c "SELECT extversion FROM pg_extension WHERE extname='vector';"
# expect: 0.8.7
```

---

## Migration (the copy)

All of this is **read-only against the old pod** — it connects over the network
and never execs into, edits, or restarts `chatbot/postgres`.

### 1. Write-freeze

Writes made between the dump and the cutover are lost unless the bot is stopped
first. Scale `pedro-twitch` to 0 for the copy. **It needs a Twitch sign-in on
restart** unless the OAuth token is kept — do this off stream.

```sh
kubectl -n chatbot scale deploy pedro-twitch --replicas=0
kubectl -n chatbot get pods -l app.kubernetes.io/name=pedro-twitch   # wait for it to drain
```

### 2. Dump both databases from the old pod

Use a throwaway client pod (the CNPG image has `pg_dump`). `PGPASSWORD` is the
**old** pod's postgres password (a placeholder here).

```sh
kubectl -n chatbot run pg-migrate --rm -it --restart=Never \
  --image=ghcr.io/cloudnative-pg/postgresql:16.15-standard-trixie -- sh -c '
    export PGPASSWORD="<old-postgres-password>"
    pg_dump -Fc -h postgres.chatbot.svc.cluster.local -U postgres -d postgres        > /tmp/postgres.dump
    pg_dump -Fc -h postgres.chatbot.svc.cluster.local -U postgres -d pedro_agentware > /tmp/pedro_agentware.dump
    ls -l /tmp/*.dump
  '
```

(If you prefer to keep the dumps on a node rather than a `--rm` pod, run the
same `pg_dump` commands from any host that can reach `postgres.chatbot.svc`.)

### 3. Record the "before" row counts (old pod)

Run against the **old** pod and save the output:

```sh
kubectl -n chatbot run pg-count --rm -it --restart=Never \
  --image=ghcr.io/cloudnative-pg/postgresql:16.15-standard-trixie -- sh -c '
    export PGPASSWORD="<old-postgres-password>"
    for db in postgres pedro_agentware; do
      echo "=== $db (OLD) ==="
      psql -h postgres.chatbot.svc.cluster.local -U postgres -d "$db" -Atc \
        "SELECT schemaname||"."||relname||" = "||n_live_tup FROM pg_stat_user_tables ORDER BY 1;"
    done
    echo "=== goose_db_version max (OLD) ==="
    psql -h postgres.chatbot.svc.cluster.local -U postgres -d postgres -Atc "SELECT max(version) FROM goose_db_version;"
  '
```

### 4. Restore into `pedro-db`

`PGPASSWORD` is the **new** `pedro-db-superuser` password from step 6.

```sh
kubectl -n chatbot run pg-restore --rm -it --restart=Never \
  --image=ghcr.io/cloudnative-pg/postgresql:16.15-standard-trixie -- sh -c '
    export PGPASSWORD="<new-pedro-db-password>"
    # (load /tmp/*.dump from step 2 into this pod first, e.g. kubectl cp)
    pg_restore -h pedro-db.chatbot.svc.cluster.local -U postgres -d postgres        /tmp/postgres.dump
    pg_restore -h pedro-db.chatbot.svc.cluster.local -U postgres -d pedro_agentware /tmp/pedro_agentware.dump
  '
```

A benign `ERROR: extension "vector" already exists` is expected and non-fatal
(the bootstrap already created it; `pg_restore` continues past it). If any other
error appears, stop and investigate before cutover.

### 5. Record the "after" row counts (new cluster) and compare

Run the same query as step 3 against `pedro-db.chatbot.svc.cluster.local`, then
diff the two outputs. **Every table count must match, and `goose_db_version`
max must be 10** (the current migration version). Record both outputs in the
PR / wiki handoff.

---

## Cutover

Only after the row counts match. Two things point at the database:

1. **`pedro-twitch`** — `POSTGRES_URL` is set in the private Helm values file
   `~/.foundry/pedro-bots-private-values.yaml`, under `twitchBot.env[]` (the
   entry `name: POSTGRES_URL`).
2. **`postgres-exporter-chatbot`** — reads `DATA_SOURCE_NAME` from the
   `pedro-secrets` Secret, key `postgresUrl` (chart: `helm/observability`).

Change both to the new URL. The new URL is
`postgres://postgres:<new-pedro-db-password>@pedro-db.chatbot.svc.cluster.local:5432/postgres`
(**variable names only — do not write the real password into git, the PR, chat
or the wiki**).

```sh
# 1. Edit the private values file: set the POSTGRES_URL value under twitchBot.env
#    to the new pedro-db URL. (No value shown here on purpose.)

# 2. Upgrade the `pedro` release (off stream):
helm upgrade pedro <pedro-bots-chart> -n chatbot \
  -f ~/.foundry/pedro-bots-private-values.yaml

# 3. Update the exporter's connection (new URL, no value shown):
kubectl -n chatbot create secret generic pedro-secrets \
  --from-literal=postgresUrl="postgres://postgres:<new-pedro-db-password>@pedro-db.chatbot.svc.cluster.local:5432/postgres" \
  --from-literal=DISCORD_CLIENT_ID="$(kubectl -n chatbot get secret pedro-secrets -o jsonpath="{.data.DISCORD_CLIENT_ID}" | base64 -d)" \
  --from-literal=DISCORD_SECRET="$(kubectl -n chatbot get secret pedro-secrets -o jsonpath="{.data.DISCORD_SECRET}" | base64 -d)" \
  --from-literal=twitchId="$(kubectl -n chatbot get secret pedro-secrets -o jsonpath="{.data.twitchId}" | base64 -d)" \
  --from-literal=twitchSecret="$(kubectl -n chatbot get secret pedro-secrets -o jsonpath="{.data.twitchSecret}" | base64 -d)" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n chatbot rollout restart deploy postgres-exporter-chatbot
```

> Simpler for step 3: `kubectl -n chatbot get secret pedro-secrets -o yaml`,
> change only the `postgresUrl` line, and `kubectl apply` it back.

### Bring the bot back

```sh
kubectl -n chatbot scale deploy pedro-twitch --replicas=1
# Complete the Twitch sign-in if the OAuth token was not kept.
kubectl -n chatbot logs deploy/pedro-twitch --tail=50   # confirm it connects to pedro-db
```

Confirm `postgres-exporter-chatbot` is scraping (no `connect` errors in its logs).

---

## Prove the backups restore (Phase 2 verification)

After the cluster is live and the copy is verified:

1. **On-demand backup:**
   ```sh
   kubectl -n chatbot create backup pedro-db-verify --cluster-name=pedro-db \
     # or, with the kubectl-cnpg plugin:
   kubectl cnpg backup -n chatbot pedro-db --method=plugin \
     --plugin-name=barman-cloud.cloudnative-pg.io
   kubectl -n chatbot get backup            # wait for Completed
   ```
2. **Restore into a temporary cluster** `pedro-db-restore-test` (a second CNPG
   Cluster in `chatbot`, same image, `bootstrap.recovery.source: pedro-db-verify`
   or the latest backup). Do **not** reuse the `pedro-db` name.
3. **Compare row counts** on `pedro-db-restore-test` against `pedro-db` (same
   query as migration step 5) and **confirm `vector` loads**
   (`SELECT extversion FROM pg_extension WHERE extname='vector';`).
4. **Record the result** in the PR / wiki handoff.

> Removing `pedro-db-restore-test` needs the owner's go-ahead — agents do not
> run `kubectl delete`. Note this in the handoff.

---

## Kill test (owner go-ahead)

Delete **one** `pedro-db` instance pod and confirm the data survives (the other
instance promotes; the PVCs are untouched). **Never** do this on the old
`postgres` pod.

```sh
kubectl -n chatbot delete pod <one-pedro-db-instance-pod>
kubectl -n chatbot get pods -w -l cnpg.io/cluster=pedro-db   # watch it recover to 2/2
```

---

## Rollback

The old pod has kept running the whole time. To roll back, point both consumers
back at the old service and re-upgrade:

1. Set `POSTGRES_URL` (in `~/.foundry/pedro-bots-private-values.yaml`) back to
   `postgres://postgres:<old-password>@postgres.chatbot.svc.cluster.local:5432/postgres`.
2. `helm upgrade pedro <pedro-bots-chart> -n chatbot -f ~/.foundry/pedro-bots-private-values.yaml`
3. Set `pedro-secrets` key `postgresUrl` back to the old URL; restart the exporter.
4. `kubectl -n chatbot scale deploy pedro-twitch --replicas=1` (Twitch sign-in if needed).

The new `pedro-db` cluster can be left running (it is not the rollback target;
the old pod is). Removing `pedro-db` is a separate, later decision.

---

## Open questions / caveats (also in the PR)

- **Backup target is in-cluster.** SeaweedFS runs entirely on node `refurb`,
  the same failure domain as the cluster. An off-cluster target (another
  machine, a cloud bucket) is a later planning question for the owner.
- **Instances: 2** per the owner's answer. Change `spec.instances` to `1` in
  `10-cluster.yaml` if Longhorn space on a second node is a concern.
- **Plugin version deviation:** v0.16.0 (not #13's v0.14.0) — both are
  compatible with CNPG 1.30; v0.16.0 is the current release.
