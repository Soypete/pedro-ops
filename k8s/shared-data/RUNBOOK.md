# RUNBOOK: move Pedro and Open WebUI to the shared Postgres and Redis

Plan P-0001. The owner runs this, or approves someone running it. Each step has a
check and an undo; do not go on until the check passes.

| Step | Interrupts | Can be done |
|---|---|---|
| 1. Secrets | nothing | any time |
| 2. Role and database | nothing | any time |
| 3. Rehearse the copy | nothing | any time |
| 4. Start the shared Redis | nothing | any time |
| 5. Switch Open WebUI's Redis | Open WebUI restarts, about 1-2 minutes | when nobody is using it |
| 6. Switch Pedro | Pedro is down until someone signs in to Twitch | off stream |
| 7. Retire `pedro-db` | | later, with its own approval |

Steps 5 and 6 do not depend on each other.

Run everything from the root of this repo, in one shell: later steps use variables
and functions from earlier ones.

```sh
export KUBECONFIG=~/.foundry/kubeconfig
OWUI_PRIMARY=$(kubectl -n openwebui get cluster openwebui-db -o jsonpath='{.status.currentPrimary}')
PEDRO_PRIMARY=$(kubectl -n chatbot get cluster pedro-db -o jsonpath='{.status.currentPrimary}')
echo "$OWUI_PRIMARY $PEDRO_PRIMARY"
```

Before starting, both clusters need a recent `completed` backup:

```sh
kubectl -n openwebui get backups.postgresql.cnpg.io
kubectl -n chatbot get backups.postgresql.cnpg.io
```

## 1. Create the Secrets

Add `DRY_RUN=1` in front to see what each command would create. Passwords are
generated and never printed.

```sh
./scripts/shared-data-add-app.sh --app pedro --namespace chatbot --postgres --redis
./scripts/shared-data-add-app.sh --app openwebui --namespace openwebui --redis
./scripts/shared-data-add-app.sh --app exporter --redis
```

**Check:** these list names and sizes, not values.

```sh
kubectl -n openwebui describe secret openwebui-db-pedro shared-redis-auth openwebui-shared-data
kubectl -n chatbot describe secret pedro-shared-data
```

`shared-redis-auth` must have the keys `exporter`, `openwebui` and `pedro`.

**Save them in OpenBAO.** Otherwise the cluster holds the only copy. With
`VAULT_ADDR` and `VAULT_TOKEN` set:

```sh
for s in openwebui-db-pedro shared-redis-auth; do
  kubectl -n openwebui get secret "$s" -o json \
    | jq '{data: (.data | map_values(@base64d))}' \
    | curl -fsS -o /dev/null -w "$s %{http_code}\n" -X POST --data-binary @- \
        -H "X-Vault-Token: $VAULT_TOKEN" "$VAULT_ADDR/v1/foundry-core/data/shared-data/$s"
done
```

**Undo:** delete the four Secrets. Nothing reads them yet.

## 2. Create the role and database

```sh
kubectl diff -f k8s/openwebui/postgres.yaml
```

The diff must only **add** `managed.roles`. **Stop if it removes `plugins:`**: that
would turn off Open WebUI's backups.

```sh
kubectl apply -f k8s/openwebui/postgres.yaml
kubectl -n openwebui get cluster openwebui-db -o jsonpath='{.status.managedRolesStatus}'; echo
# wait until byStatus.reconciled lists "pedro", then:
kubectl apply -f k8s/shared-data/10-databases.yaml
```

**Check:**

```sh
kubectl -n openwebui get database pedro -o jsonpath='{.status.applied} {.status.message}'; echo   # true
kubectl -n openwebui exec "$OWUI_PRIMARY" -c postgres -- psql -U postgres -d pedro -c '\dx vector' -c '\du pedro'
kubectl -n openwebui get cluster openwebui-db    # still healthy, 2 ready
```

**Undo:** first set `ensure: absent` on the `Database` and apply, which **drops the
database**. Then set `ensure: absent` on the role and apply. Only do this before
step 6.

## 3. Rehearse the copy

Pedro's tables are in pedro-db's **`postgres`** database. Its `pedro` database is
empty. The dump only reads, so Pedro can keep running.

```sh
DUMPS=~/.foundry/backups/shared-data        # chat history: keep it out of the repo
COUNTS=k8s/shared-data/table-counts.sql
mkdir -p "$DUMPS" && chmod 700 "$DUMPS"

copy_pedro() {
  kubectl -n chatbot exec "$PEDRO_PRIMARY" -c postgres -- \
    pg_dump -U postgres -Fc postgres > "$DUMPS/pedro.dump" || return 1
  # Leave out the vector extension: step 2 created it, and pedro may not drop it.
  local toc
  toc=$(kubectl -n openwebui exec -i "$OWUI_PRIMARY" -c postgres -- pg_restore -l < "$DUMPS/pedro.dump" \
    | grep -v ' EXTENSION ') || return 1
  kubectl -n openwebui exec -i "$OWUI_PRIMARY" -c postgres -- bash -c '
    pg_restore -U postgres -d pedro -L <(printf "%s\n" "$1") --role=pedro \
      --no-owner --no-privileges --no-comments \
      --clean --if-exists --single-transaction --exit-on-error' _ "$toc" < "$DUMPS/pedro.dump"
}
compare_pedro() {
  kubectl -n chatbot exec -i "$PEDRO_PRIMARY" -c postgres -- psql -U postgres -d postgres -At < "$COUNTS" > "$DUMPS/old.txt" || return 1
  kubectl -n openwebui exec -i "$OWUI_PRIMARY" -c postgres -- psql -U postgres -d pedro -At < "$COUNTS" > "$DUMPS/new.txt" || return 1
  [ -s "$DUMPS/old.txt" ] && diff "$DUMPS/old.txt" "$DUMPS/new.txt" && echo "MATCH: $(wc -l < "$DUMPS/old.txt") lines"
}

copy_pedro && compare_pedro; cat "$DUMPS/new.txt"
```

**Check:** `MATCH`, and the list includes `twitch_chat`, `bot_response`,
`rw_classifications` and `goose_db_version`. If Pedro is running it can write
between the dump and the count, so a small difference in `twitch_chat` is fine
here, but not in step 6.

**Undo:** nothing to undo. `copy_pedro` replaces the tables each time.
**Never run it after step 6**: it would overwrite Pedro's new data with old data.

## 4. Start the shared Redis

It runs beside Open WebUI's current Redis; nothing uses it yet.

```sh
kubectl apply -f k8s/shared-data/20-redis-config.yaml -f k8s/shared-data/21-redis-pvc.yaml \
  -f k8s/shared-data/22-redis-deployment.yaml -f k8s/shared-data/23-redis-service.yaml
kubectl -n openwebui rollout status deploy/shared-redis
```

If the pod stays in `Init`, `kubectl -n openwebui logs deploy/shared-redis -c render-acl`
names the missing password.

**Check** each user. The passwords stay inside the pod's shell:

```sh
REDIS_URL_OF() { kubectl -n "$1" get secret "$2" -o jsonpath='{.data.REDIS_URL}' | base64 -d; }
try() { kubectl -n openwebui exec -i deploy/shared-redis -c redis -- sh -c 'read -r u; redis-cli --no-auth-warning -u "$u" "$@"' sh "$@"; }

REDIS_URL_OF openwebui openwebui-shared-data | { cat; echo; } | try ping                        # PONG
REDIS_URL_OF chatbot pedro-shared-data | { cat; echo; } | try vadd pedro:check VALUES 2 1 0 a   # 1
REDIS_URL_OF chatbot pedro-shared-data | { cat; echo; } | try del pedro:check                   # 1
REDIS_URL_OF chatbot pedro-shared-data | { cat; echo; } | try hgetall open-webui:models         # NOPERM
kubectl -n openwebui exec deploy/shared-redis -c redis -- redis-cli ping                        # NOAUTH
```

**Undo:** delete the Deployment, Service, ConfigMap and PVC named `shared-redis*`.

## 5. Switch Open WebUI's Redis

Open WebUI restarts once. Users reload the page; chats and settings are in
Postgres and are not affected. Its Redis starts empty, as it does whenever the
current one restarts. One effect: a login token that was signed out but has not
expired is accepted again until it expires.

See what will change. Expect Redis changes only:

```sh
helm -n openwebui get manifest openwebui > /tmp/owui-now.yaml
helm template openwebui open-webui/open-webui --version 16.0.0 -n openwebui \
  -f helm/openwebui/values.yaml > /tmp/owui-next.yaml
diff /tmp/owui-now.yaml /tmp/owui-next.yaml
helm -n openwebui history openwebui | tail -1     # note the revision, for the undo
```

Move monitoring first, or `RedisExporterDown` fires when the old Redis goes away.
Apply only the two templates that changed. **Do not `helm upgrade` this chart as it
is today**: the repo still has pedrogpt's old address (live uses 100.68.82.47), and
the chart needs a `pedro-discord` namespace that no longer exists.

```sh
render_monitoring() {
  helm template pedro-observability helm/observability -n monitoring \
    --set externalTargets.llama=100.68.82.47:8000 \
    -s templates/exporters.yaml -s templates/blackbox.yaml
}
render_monitoring | kubectl diff -f -     # expect only Redis changes
render_monitoring | kubectl apply -f -
```

If #34 has merged, the diff also shows its corrected probes. That is fine.

Then Open WebUI. This also deletes the old Redis:

```sh
helm upgrade openwebui open-webui/open-webui --version 16.0.0 -n openwebui \
  -f helm/openwebui/values.yaml --wait --timeout 10m
```

Do not use `scripts/deploy-openwebui.sh` for this: it also rewrites the database
password, and the stored ones disagree.

**Check:**

```sh
kubectl -n openwebui get deploy                  # no openwebui-open-webui-redis
kubectl -n openwebui logs deploy/openwebui-open-webui --since=5m | grep -iE 'redis|NOAUTH|NOPERM|WRONGPASS'
```

The log search should find no errors. Open https://ai.tail6fbc5.ts.net, send a
message, and see the reply stream in. In Prometheus, `redis_up` is 1.

**Undo:** `helm -n openwebui rollback openwebui <revision>` brings back the old
Redis. For monitoring, check out the commit before this change and run
`render_monitoring | kubectl apply -f -` again.

## 6. Switch Pedro

Before starting:
- **Off stream, with someone ready to sign in to Twitch.** The bot keeps its token
  in memory, so each restart posts a sign-in link to Discord.
- **The image is still on blue1.** Zot may not have it:
  `kubectl get node blue1 -o json | jq -r '.status.images[].names[]' | grep pedro-twitch`.
  That list can be incomplete; if the image is not there, check on the node.

```sh
kubectl -n chatbot scale deploy/pedro-twitch --replicas=0
kubectl -n chatbot wait --for=delete pod -l app.kubernetes.io/component=twitch --timeout=120s
copy_pedro && compare_pedro
```

**Go on only if it prints `MATCH`.** Otherwise scale back to 1; nothing has changed.

```sh
kubectl -n chatbot patch deploy/pedro-twitch --type=strategic -p '
spec:
  template:
    spec:
      containers:
        - name: twitch-bot
          env:
            - name: POSTGRES_URL
              value: null
              valueFrom: {secretKeyRef: {name: pedro-shared-data, key: POSTGRES_URL}}
            - name: REDIS_URL
              valueFrom: {secretKeyRef: {name: pedro-shared-data, key: REDIS_URL}}
'
kubectl -n chatbot scale deploy/pedro-twitch --replicas=1
```

Sign in with the link from Discord.

**The `pedro` Helm release does not know about this patch.** Its chart accepts only
plain values, so the next `helm upgrade pedro` would point Pedro back at the old
database. Before any upgrade, teach the chart in `iam_pedro` to read these from
the Secret, and remove `POSTGRES_URL` from the private values file.

**Check:**

```sh
kubectl -n chatbot logs deploy/pedro-twitch | grep -iE 'postgres|database|goose'
# "database connection established successfully"
kubectl -n openwebui exec "$OWUI_PRIMARY" -c postgres -- psql -U postgres -d pedro -Atc \
  "select count(*) from pg_stat_activity where usename = 'pedro'" -c 'select max(created_at) from twitch_chat'
```

Say something in chat; `max(created_at)` moves. Pedro does not read `REDIS_URL`
until the release that wires in `internal/history`, so Redis stays unused by
Pedro until then.

**Undo:** `kubectl -n chatbot rollout undo deploy/pedro-twitch`, then sign in again.
Chat stored since the switch stays in the new database and is missing from the old
one.

## 7. Later: retire pedro-db

Needs its own owner approval. Keep `pedro-db` running until all of these are true:

- [ ] Pedro has run on `openwebui-db` for a while, and a daily `openwebui-db`
      backup has completed since step 6.
- [ ] **redditwatch has moved.** Its database, `pedro_agentware`, is also in
      `pedro-db`, reached through the `postgres.chatbot.svc` Service. It cannot be
      merged into `pedro`: both have `rw_classifications` and `rw_topics`.
- [ ] `postgres-exporter-chatbot` and the `postgres.chatbot.svc` probe in
      `helm/observability` are removed. CNPG reports its own metrics.
- [ ] A final dump of both databases is stored off the cluster.
