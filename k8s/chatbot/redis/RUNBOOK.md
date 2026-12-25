# RUNBOOK: Redis 8 for Pedro's live chat memory

Pedro's chat memory is split (plan P-0001): **live** state lives here in Redis
8, and **durable** history is compacted into `pedro-db` (Postgres) at stream
end. This store is ephemeral by design -- it is safe to lose, and it is sized
and evicted so it can never grow unbounded.

Redis 8 (GA) ships the query engine -- vector sets and `FT.*` search -- in the
plain OSS image, so the stock `redis` image is all that is needed (no Redis
Stack build). OpenWebUI runs its own Redis 7.4 in the `openwebui` namespace;
that is a different application's store and is deliberately not shared or
touched.

## Files

| File | What it is |
|------|------------|
| `10-pvc.yaml` | 2Gi Longhorn PVC for RDB snapshots (`redis-data`) |
| `20-deployment.yaml` | Redis 8.8.0, 512mb maxmemory, allkeys-lru, RDB-only |
| `30-service.yaml` | ClusterIP `redis.chatbot.svc:6379` |

Image is pinned by digest: `redis:8.8.0` amd64
(`sha256:5d2c689b4b55fc3fab4b0cc8aaa950f85b508c76c1e0f35a90d8f411d55a8b2b`,
checked 2026-12-25).

## Before you apply

Create the password Secret out-of-band. The manifest references it by name
only and never holds the value:

```sh
kubectl -n chatbot create secret generic redis-auth \
  --from-literal=password="$(openssl rand -base64 36)"
```

Keep the generated password: it becomes the password half of Pedro's
`REDIS_URL` in the follow-up `iam_pedro` change.

## Apply

```sh
kubectl apply -f k8s/chatbot/redis/
kubectl -n chatbot rollout status deploy/redis
```

## Verify

```sh
# Pod is ready (the readiness probe already proved an authenticated PING works).
kubectl -n chatbot get pod -l app.kubernetes.io/name=redis

# Authenticated PING from inside the cluster.
PW=$(kubectl -n chatbot get secret redis-auth -o jsonpath='{.data.password}' | base64 -d)
kubectl -n chatbot run redis-tmp --rm -i --restart=Never \
  --image=docker.io/library/redis:8.8.0@sha256:5d2c689b4b55fc3fab4b0cc8aaa950f85b508c76c1e0f35a90d8f411d55a8b2b \
  --command -- redis-cli -h redis.chatbot.svc -a "$PW" ping
# expect: PONG

# Confirm the query engine (vector search) is present in this build.
kubectl -n chatbot run redis-tmp --rm -i --restart=Never \
  --image=docker.io/library/redis:8.8.0@sha256:5d2c689b4b55fc3fab4b0cc8aaa950f85b508c76c1e0f35a90d8f411d55a8b2b \
  --command -- redis-cli -h redis.chatbot.svc -a "$PW" FT._VERSION
```

## How the app uses this (the contract)

- **The app sets a TTL on every key it writes.** This is the primary expiry
  mechanism and it lives in the `iam_pedro` code, not here. If a key is
  written without a TTL it is a bug in the app.
- **`maxmemory 512mb` + `maxmemory-policy allkeys-lru` is the safety net.** If
  a TTL is missed or a chat spikes, Redis evicts the least-recently-used key
  instead of growing past the limit and OOMing the pod. `allkeys-lru` (not
  `volatile-lru`) is deliberate: it evicts even a key that forgot its TTL.
- **`appendonly no` (RDB snapshots only).** The data is short-lived and
  regenerable (compacted into `pedro-db` at stream end), so AOF's per-write
  cost is not justified. The RDB on the PVC survives a pod restart; it is not
  a backup.

## Operations

- **Raise the memory cap:** edit `--maxmemory` in `20-deployment.yaml` and the
  container `memory` limit (keep the limit above maxmemory for fragmentation
  headroom), then `kubectl apply -f k8s/chatbot/redis/`.
- **Grow the volume:** raise `storage` in `10-pvc.yaml`; Longhorn expands in
  place. (Only needed if the RDB grows, which it should not.)
- **Rotate the password:** create a new value, update the Secret
  (`kubectl -n chatbot create secret generic redis-auth --from-literal=password=... --dry-run=client -o yaml | kubectl apply -f -`),
  then roll the pod (`kubectl -n chatbot rollout restart deploy/redis`) and
  update Pedro's `REDIS_URL`.
- **Drain / inspect:** `kubectl -n chatbot exec deploy/redis -- redis-cli -a "$PW" INFO memory`.

## Gotchas worth remembering

- **`readOnlyRootFilesystem` is on.** Redis writes its RDB to `/data` (the
  PVC) and scratch to `/tmp` (an emptyDir), both writable. If a future image
  change makes the pod crash with a read-only-filesystem error, remove the
  `readOnlyRootFilesystem` line in `20-deployment.yaml` as the first thing to
  try.
- **The password is in the process argv** (via `--requirepass`), so it is
  visible to `kubectl exec ... ps`. It is never in the pod spec or in git.
  This is acceptable for an in-cluster, non-exposed service; if that ever
  matters, move to a `redis.conf` mounted from the Secret.
- **This is not a backup.** Losing the PVC loses at most live session state;
  durable history is in `pedro-db`. Do not point Velero or barman at it.
- **Do not share this instance with OpenWebUI.** Its Redis 7.4 stays in the
  `openwebui` namespace.
