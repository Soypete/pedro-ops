# openwebui-db backups

Applied on pedro-ops 2026-12-28. Same setup as `pedro-db`
(`k8s/chatbot/pedro-db/`), which installed cert-manager and the barman-cloud
plugin.

- `postgres.yaml`: the `plugins:` block turns on continuous WAL archiving.
  Adding it restarted the primary in place (no switchover): about 4 minutes
  without a database.
- `20-objectstore.yaml`: bucket `openwebui-pg` in SeaweedFS, 30-day retention.
- `30-scheduled-backup.yaml`: full backup every day at 03:45 UTC.

## Credentials

SeaweedFS S3 requires sign-in. The `openwebui-db-backup` Secret in
`openwebui` holds the key of the S3 identity `openwebui-db`, which can only
read, write and list `openwebui-pg`. The key is stored in OpenBAO at
`foundry-core/seaweedfs-clients` (`openwebui_db_*`) and the identity lives in
the `seaweedfs/foundry-seaweedfs-s3` Secret, which Foundry keeps when it
reinstalls SeaweedFS.

SeaweedFS S3 reads its identities only at startup: after adding or changing
one, run `kubectl -n seaweedfs rollout restart deploy/seaweedfs-s3`.

## Restore test (2026-12-29)

The first backup (2026-12-28) was restored into a temporary cluster:

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: openwebui-db-restore-test, namespace: openwebui}
spec:
  instances: 1
  imageName: ghcr.io/cloudnative-pg/postgresql:16.4
  storage: {storageClass: longhorn, size: 2Gi}
  bootstrap:
    recovery: {source: origin}
  externalClusters:
  - name: origin
    plugin:
      name: barman-cloud.cloudnative-pg.io
      parameters: {barmanObjectName: openwebui-db-objectstore, serverName: openwebui-db}
```

Row counts in all 44 tables of the `openwebui` database matched the live
cluster, and pgvector worked. Do not add `plugins:` to a restore cluster, or it
would archive into the same bucket. Remove it with
`kubectl -n openwebui delete cluster openwebui-db-restore-test`.
