# Not applied yet

Backups for `pedro-db` (barman-cloud plugin, SeaweedFS object store, daily
scheduled backup). They need cert-manager, the plugin, the `pedro-db` bucket
and the `pedro-db-backup` Secret first; see RUNBOOK.md "Before you apply".
Enabling them also means adding the `plugins:` block back to `10-cluster.yaml`.
