# RUNBOOK: move Pedro, redditwatch and Open WebUI to the shared Postgres and Redis

Plan P-0001. The owner runs this, or approves someone running it. Each step has a
check and an undo; do not go on until the check passes.

| Step | Interrupts | Can be done |
|---|---|---|
| 1. Secrets | nothing | any time |
| 2. Roles and databases | nothing | any time |
| 3. Rehearse the copy | nothing | any time |
| 4. Start the shared Redis | nothing | any time |
| 5. Switch Open WebUI's Redis | Open WebUI restarts, about 1-2 minutes | when nobody is using it |
| 6. Switch Pedro | Pedro is down until someone signs in to Twitch | off stream |
| 7. Switch redditwatch | its scheduled jobs pause for a few minutes | between jobs |
| 8. Retire `pedro-db` | | later, with its own approval |

Steps 5, 6 and 7 do not depend on each other.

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
./scripts/shared-data-add-app.sh --app redditwatch --namespace redditwatch --postgres
./scripts/shared-data-add-app.sh --app openwebui --namespace openwebui --redis
./scripts/shared-data-add-app.sh --app exporter --redis
```

**Check:** these list names and sizes, not values.

```sh
kubectl -n openwebui describe secret openwebui-db-pedro openwebui-db-redditwatch shared-redis-auth openwebui-shared-data
kubectl -n chatbot describe secret pedro-shared-data
kubectl -n redditwatch describe secret redditwatch-shared-data
```

`shared-redis-auth` must have the keys `exporter`, `openwebui` and `pedro`.

**Save them in OpenBAO.** Otherwise the cluster holds the only copy. With
`VAULT_ADDR` and `VAULT_TOKEN` set:

```sh
for s in openwebui-db-pedro openwebui-db-redditwatch shared-redis-auth; do
  kubectl -n openwebui get secret "$s" -o json \
    | jq '{data: (.data | map_values(@base64d))}' \
    | curl -fsS -o /dev/null -w "$s %{http_code}\n" -X POST --data-binary @- \
        -H "X-Vault-Token: $VAULT_TOKEN" "$VAULT_ADDR/v1/foundry-core/data/shared-data/$s"
done
```

**Undo:** delete the six Secrets. Nothing reads them yet.

## 2. Create the roles and databases

```sh
kubectl diff -f k8s/openwebui/postgres.yaml
```

The diff must only **add** `managed.roles`. **Stop if it removes `plugins:`**: that
would turn off Open WebUI's backups.

```sh
kubectl apply -f k8s/openwebui/postgres.yaml
kubectl -n openwebui get cluster openwebui-db -o jsonpath='{.status.managedRolesStatus}'; echo
# wait until byStatus.reconciled lists "pedro" and "redditwatch", then:
kubectl apply -f k8s/shared-data/10-databases.yaml
```

**Check:**

```sh
kubectl -n openwebui get databases.postgresql.cnpg.io     # pedro and redditwatch: APPLIED true
kubectl -n openwebui exec "$OWUI_PRIMARY" -c postgres -- psql -U postgres -d pedro -c '\dx vector' -c '\du'
kubectl -n openwebui get cluster openwebui-db    # still healthy, 2 ready
```

In the role list, `pedro` and `redditwatch` must not be Superuser.

**Undo:** first set `ensure: absent` on the `Database` and apply, which **drops the
database**. Then set `ensure: absent` on its role and apply. Only do this before
the app has switched (step 6 or 7).

## 3. Rehearse the copy

The source database names differ from the new ones:

| App | In `pedro-db` | On `openwebui-db` |
|---|---|---|
| Pedro | **`postgres`** (the one named `pedro` is empty) | `pedro` |
| redditwatch | `pedro_agentware`, schemas `public` and `redditwatch` | `redditwatch` |

Both have tables called `rw_classifications` and `rw_topics`, so they must stay in
separate databases. The dump only reads; the apps can keep running.

> **On hold: get the owner's yes before running `copy_db`.** It uses `pg_dump`, and
> the owner said on 2026-12-31 not to take any dump or backup for now. Steps 6 and
> 7 need it too.

```sh
DUMPS=~/.foundry/backups/shared-data        # holds chat history: keep it out of the repo
COUNTS=k8s/shared-data/table-counts.sql
mkdir -p "$DUMPS" && chmod 700 "$DUMPS"

# copy_db <database in pedro-db> <database and role on openwebui-db>
copy_db() {
  local dump="$DUMPS/$2.dump" toc
  kubectl -n chatbot exec "$PEDRO_PRIMARY" -c postgres -- \
    pg_dump -U postgres -Fc "$1" > "$dump" || return 1
  # Leave out extensions: step 2 created them, and the app role may not drop them.
  toc=$(kubectl -n openwebui exec -i "$OWUI_PRIMARY" -c postgres -- pg_restore -l < "$dump" \
    | grep -v ' EXTENSION ') || return 1
  kubectl -n openwebui exec -i "$OWUI_PRIMARY" -c postgres -- bash -c '
    pg_restore -U postgres -d "$2" -L <(printf "%s\n" "$1") --role="$2" \
      --no-owner --no-privileges --no-comments \
      --clean --if-exists --single-transaction --exit-on-error' _ "$toc" "$2" < "$dump"
}
# compare_db <same arguments>: rows per table, sequence positions, functions
compare_db() {
  kubectl -n chatbot exec -i "$PEDRO_PRIMARY" -c postgres -- \
    psql -U postgres -d "$1" -At < "$COUNTS" > "$DUMPS/$2.old.txt" || return 1
  kubectl -n openwebui exec -i "$OWUI_PRIMARY" -c postgres -- \
    psql -U postgres -d "$2" -At < "$COUNTS" > "$DUMPS/$2.new.txt" || return 1
  [ -s "$DUMPS/$2.old.txt" ] && diff "$DUMPS/$2.old.txt" "$DUMPS/$2.new.txt" \
    && echo "MATCH: $(wc -l < "$DUMPS/$2.old.txt") lines"
}

copy_db postgres pedro && compare_db postgres pedro; cat "$DUMPS/pedro.new.txt"
copy_db pedro_agentware redditwatch && compare_db pedro_agentware redditwatch; cat "$DUMPS/redditwatch.new.txt"
```

**Check:** `MATCH` twice.
- Pedro's list includes `twitch_chat`, `bot_response`, `rw_classifications` and
  `goose_db_version`.
- redditwatch's has `rw_cfps`, `rw_classifications`, `rw_topics`,
  `schema_migrations`, `redditwatch.tw_classifications`, `redditwatch.tw_topics`
  and the function `upsert_cfp`. On 2026-12-31 it held 968 classifications, 5
  topics and 2 CFPs.

An app that is running can write between the dump and the count, so a small
difference is fine here, but not in steps 6 and 7.

**Undo:** nothing to undo. `copy_db` replaces the tables each time. **Never run it
for an app that has already switched**: it would overwrite new data with old.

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
REDIS_URL_OF openwebui openwebui-shared-data | { cat; echo; } | try hgetall pedro:check         # NOPERM
REDIS_URL_OF openwebui openwebui-shared-data | { cat; echo; } | try flushdb                     # NOPERM
kubectl -n openwebui exec deploy/shared-redis -c redis -- redis-cli ping                        # NOAUTH
```

**Undo:** delete the Deployment, Service, ConfigMap and PVC named `shared-redis*`.

## 5. Switch Open WebUI's Redis

Open WebUI restarts once. Users reload the page; chats and settings are in
Postgres and are not affected. Its Redis starts empty, as it does whenever the
current one restarts. One effect: a login token that was signed out but has not
expired is accepted again until it expires.

Open WebUI's Redis user may use only `open-webui:*` keys, its two pub/sub channels
and ordinary data commands. This was tested with v0.11.0; test again before moving
to another version.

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
kubectl -n openwebui logs deploy/openwebui-open-webui --since=10m \
  | grep -iE 'no permissions|NoPermissionError|ACL failure|(receive from|publish to) redis|invalid username'
```

The log search should print nothing. Then, at https://ai.tail6fbc5.ts.net:

1. Send a message and see the reply stream in.
2. Start a long reply and stop it.
3. Open a note in two tabs; an edit in one shows in the other.
4. Sign out and back in.

In Prometheus, `redis_up` is 1, and these stay at 0:
`redis_acl_access_denied_cmd_total`, `redis_acl_access_denied_key_total`,
`redis_acl_access_denied_channel_total`.

**If something was refused:** Open WebUI's log says "no permissions", not `NOPERM`,
and for pub/sub only "Cannot receive from redis".
[README.md](README.md#when-redis-refuses-a-command) shows how to find the cause and
widen the ACL. If chat is broken and the cause is not clear, use the undo below.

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
copy_db postgres pedro && compare_db postgres pedro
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

## 7. Switch redditwatch

Its four CronJobs read `POSTGRES_URL` from the Secret `redditwatch-secrets`. Pick a
time with no job due soon; they start at 14:00, 15:00 (Monday), 16:00 (Tuesday),
19:00 and 00:00 UTC.

```sh
rw_suspend() { for j in monitor suggest social cfp; do
  kubectl -n redditwatch patch cronjob "pedro-agents-$j" -p "{\"spec\":{\"suspend\":$1}}"; done; }

rw_suspend true
kubectl -n redditwatch get pods --field-selector=status.phase=Running    # wait until there are none
copy_db pedro_agentware redditwatch && compare_db pedro_agentware redditwatch
```

**Go on only if it prints `MATCH`.** Otherwise run `rw_suspend false`; nothing has
changed.

Keep the old URL in a Secret for the undo, then copy the new one in. No value is
printed:

```sh
kubectl -n redditwatch get secret redditwatch-secrets -o json \
  | jq '{apiVersion, kind, type, data: {POSTGRES_URL: .data.POSTGRES_URL},
         metadata: {name: "redditwatch-postgres-before", namespace: "redditwatch"}}' \
  | kubectl create -f -
set_rw_url() {   # set_rw_url <Secret to copy POSTGRES_URL from>
  kubectl -n redditwatch get secret "$1" -o json | jq '{data: {POSTGRES_URL: .data.POSTGRES_URL}}' \
    | kubectl -n redditwatch patch secret redditwatch-secrets --type=merge --patch-file=/dev/stdin
}
set_rw_url redditwatch-shared-data
```

**Check** with one real run. It posts its digest to Discord as usual:

```sh
kubectl -n redditwatch create job switch-check --from=cronjob/pedro-agents-monitor
kubectl -n redditwatch logs -f job/switch-check      # "Loaded 5 topics, 968 seen post IDs" (or more)
kubectl -n openwebui exec "$OWUI_PRIMARY" -c postgres -- psql -U postgres -d redditwatch -Atc \
  'select count(*), max(classified_at) from rw_classifications'
rw_suspend false
```

`pedro-agents-social` and `pedro-agents-suggest` were already failing before this
move, so their failures do not mean the switch went wrong.

Update the database address in `docs/pedro-agents-deployment.md`.

**Undo:** `set_rw_url redditwatch-postgres-before`. Rows added since the switch stay
in the new database and are missing from the old one.

## 8. Later: retire pedro-db

Needs its own owner approval. Keep `pedro-db` running until all of these are true:

- [ ] Pedro and redditwatch have run on `openwebui-db` for a while, and a daily
      `openwebui-db` backup has completed since steps 6 and 7.
- [ ] Nothing connects to `pedro-db` except monitoring:
      `select datname, client_addr from pg_stat_activity where client_addr is not null`.
- [ ] `postgres-exporter-chatbot` and the `postgres.chatbot.svc` probe in
      `helm/observability` are removed. CNPG reports its own metrics.
- [ ] The owner has decided whether to keep a last copy of `pedro-db`.
- [ ] The Secret `redditwatch-postgres-before` is deleted.
