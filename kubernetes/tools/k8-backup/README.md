# K8-backup

Export every resource in a Kubernetes cluster (all namespaces + cluster-scoped objects) to YAML, so you can re-create the cluster later.

- `scripts/backup.sh`: dumps the cluster to `./output/backup-<timestamp>/`
- `scripts/clean.sh`: makes a copy of a backup with cluster-specific fields stripped, ready to apply to a new cluster
- [RESTORE.md](./RESTORE.md): step-by-step guide to restoring onto a new cluster

> **This backs up configuration, not data.** Anything stored in PersistentVolumes (databases, uploads, etc.) is NOT included. Back that up separately (e.g. `pg_dump`, or [Velero](https://velero.io) for volume snapshots).

> **The output contains your Secrets** (base64-encoded, not encrypted). `./output` is git-ignored. Never commit a backup. Store it somewhere private, ideally encrypted (see step 4).

## Requirements

- `bash`, `kubectl`
- [`yq` v4](https://github.com/mikefarah/yq) for `clean.sh` (`brew install yq`)
- Optional: [`age`](https://github.com/FiloSottile/age) to encrypt the backup (`brew install age`)

## USAGE

`cd ./kubernetes/tools/k8-backup`

1. Make sure the script is executable (first time only)

   ```
   chmod +x ./scripts/*.sh
   ```

2. Run the backup, pointing it at your cluster's kubeconfig

   ```
   KUBECONFIG=/path/to/your-kubeconfig.yaml ./scripts/backup.sh
   ```

   If you leave out `KUBECONFIG`, it uses your current `kubectl` context. The script prints the context it's using before it starts, so check that it's the right cluster.

   To write somewhere other than `./output`:

   ```
   KUBECONFIG=/path/to/your-kubeconfig.yaml \
   OUTPUT_PATH=$HOME/backups/my-cluster-$(date +%Y%m%d) \
   ./scripts/backup.sh
   ```

   You should see `saved ...` lines for each namespace. Output layout:

   ```
   output/backup-20260101-120000/
   ├── _cluster/                     # cluster-scoped: namespaces, CRDs, ClusterRoles, StorageClasses...
   ├── <namespace>/
   │   ├── deployments.apps.yaml
   │   ├── services.yaml
   │   ├── configmaps.yaml
   │   ├── secrets.yaml
   │   └── ...
   └── ...
   ```

   Skipped on purpose: `pods`, `replicasets`, `endpoints`, `events`, `leases`, `controllerrevisions`, `nodes`. Controllers recreate these, or they only make sense on the old cluster.

3. If you installed anything with Helm, also save each release's values. It's cleaner to reinstall charts than to apply their rendered YAML.

   ```
   helm list -A
   helm get values <release> -n <namespace> > <release>-values.yaml
   ```

4. Encrypt the backup and move it to private storage

   ```
   tar czf - output/backup-20260101-120000 | age -p > backup-20260101-120000.tar.gz.age
   ```

   To decrypt later:

   ```
   age -d backup-20260101-120000.tar.gz.age | tar xzf -
   ```

5. When you're ready to restore, follow [RESTORE.md](./RESTORE.md).

## Troubleshooting

- **`grep: ^(events|...): No such file or directory`, or a backup with no `saved` lines.** The script was probably pasted through an editor that swapped `-` for a "smart" dash. Check with `LC_ALL=C grep -n '[^ -~]' scripts/backup.sh` and re-copy the file as plain text.
- **"Cannot reach the cluster".** Run `KUBECONFIG=/path/to/your-kubeconfig.yaml kubectl get nodes` to confirm the kubeconfig works.
- **Some resource types are missing.** The script hides per-resource errors (e.g. types you lack RBAC permission to list). Run `kubectl get <resource> -A` to see the actual error.
