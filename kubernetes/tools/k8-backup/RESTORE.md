# Restoring a cluster from a k8-backup export

This guide re-creates a cluster on a **new, empty** Kubernetes cluster from a backup made with [`scripts/backup.sh`](./scripts/backup.sh).

**The order matters:**

1. Point kubectl at the new cluster
2. Clean the backup
3. Reinstall cluster add-ons (Helm)
4. Apply cluster-scoped resources
5. Apply each app namespace
6. Restore volume data
7. Verify, update DNS, then retire the old cluster

> **Reminder:** the backup holds configuration only. Data in PersistentVolumes has to come from a separate data backup (step 6).

---

## 0. Prerequisites

- `kubectl` with a version within one minor version of the new cluster
- [`yq` v4](https://github.com/mikefarah/yq) (`brew install yq`)
- `helm`, if you reinstall charts
- Your decrypted backup folder and any saved Helm `*-values.yaml` files:

  ```
  age -d backup-YYYYMMDD-HHMMSS.tar.gz.age | tar xzf -
  ```

The commands below run from `./kubernetes/tools/k8-backup` and use these placeholders:

| Placeholder | Meaning |
|---|---|
| `$BACKUP` | path to the backup folder, e.g. `./output/backup-20260101-120000` |
| `/path/to/new-kubeconfig.yaml` | kubeconfig of the **new** cluster |
| `<app-namespace>` | one of your own namespaces |

---

## 1. Create the new cluster and point kubectl at it

Create the cluster with your provider. Then:

```
export KUBECONFIG=/path/to/new-kubeconfig.yaml
kubectl config current-context
kubectl get nodes
```

**Double-check that this is the new cluster** before running anything else. Everything below writes to whatever `KUBECONFIG` points at. Keep this terminal for the whole restore, so the variable stays set.

---

## 2. Clean the backup

The raw backup contains fields that only make sense on the old cluster: UIDs, resource versions, status, ClusterIPs, and bindings to old volumes and nodes. Strip them into a new folder:

```
./scripts/clean.sh $BACKUP
export CLEAN=${BACKUP%/}-clean
```

The original backup is left unchanged. See the header of [`scripts/clean.sh`](./scripts/clean.sh) for exactly what it removes.

Then list what's in the backup:

```
ls $CLEAN            # one folder per namespace, plus _cluster
ls $CLEAN/_cluster
```

**Decide which namespaces to restore:**

| Namespace | Restore? |
|---|---|
| Your app namespaces | **Yes**, in step 5 |
| `kube-system`, `kube-public`, `kube-node-lease` | **No.** The new cluster creates and manages its own. Keep them only for reference. |
| `default` | Only if you deployed your own things there |
| Namespaces of Helm-installed add-ons (ingress controller, cert-manager, monitoring agents...) | **No.** Reinstall them with Helm in step 3. |

---

## 3. Reinstall cluster add-ons with Helm

Shared infrastructure goes in first, because your apps depend on it. Examples: the ingress controller (whose Service gets the public LoadBalancer IP), cert-manager, and monitoring/logging agents. Reinstall each one from its chart, using the values you saved:

```
helm repo add <repo-name> <repo-url>
helm repo update
helm install <release> <repo-name>/<chart> \
  -n <namespace> --create-namespace \
  -f <release>-values.yaml
```

Examples for this repo's setup live under [`kubernetes/examples`](../../examples), e.g. [cert-manager](../../examples/cert-manager).

If you don't know how an add-on was installed, look in its namespace's files for `app.kubernetes.io/managed-by: Helm` labels:

```
grep -l "managed-by: Helm" $CLEAN/<namespace>/*.yaml
```

Wait for the add-ons to be ready:

```
kubectl get pods -A
kubectl get svc -A | grep LoadBalancer    # note the new external IP(s)
```

---

## 4. Apply cluster-scoped resources

`$CLEAN/_cluster` has one file per resource type. Apply only what you created yourself. The provider and your Helm charts already created the rest.

**Always apply:**

```
kubectl apply --server-side -f $CLEAN/_cluster/namespaces.yaml
```

This is safe even though the file also lists system namespaces, which already exist.

**Apply if present and not already installed by Helm in step 3:**

| File | Notes |
|---|---|
| `customresourcedefinitions.apiextensions.k8s.io.yaml` | CRDs. Skip any your charts installed (`kubectl get crd` shows what exists). |
| Custom resources, e.g. `clusterissuers.cert-manager.io.yaml` | Apply **after** their CRDs and controllers exist |
| `ingressclasses.networking.k8s.io.yaml` | Usually created by the ingress controller chart |
| `storageclasses.storage.k8s.io.yaml` | Only your own custom classes. The provider supplies its defaults. |
| `priorityclasses.scheduling.k8s.io.yaml` | Only non-`system-` ones |
| `clusterroles...yaml` / `clusterrolebindings...yaml` | Only your own (see below) |

ClusterRoles and bindings are mostly `system:*` or created by the provider or charts. To see only the others:

```
yq '.items[].metadata.name | select(test("^system:") | not)' \
  $CLEAN/_cluster/clusterroles.rbac.authorization.k8s.io.yaml
```

To apply only specific ones:

```
yq '.items |= map(select(.metadata.name == "my-role" or .metadata.name == "my-other-role"))' \
  $CLEAN/_cluster/clusterroles.rbac.authorization.k8s.io.yaml | kubectl apply --server-side -f -
```

**Do NOT apply** these. They belong to the old cluster's nodes, disks or provider, or the add-ons recreate them:

- `persistentvolumes.yaml`, `volumeattachments.storage.k8s.io.yaml`
- `csinodes.storage.k8s.io.yaml`, `csidrivers.storage.k8s.io.yaml`
- `apiservices.apiregistration.k8s.io.yaml`
- `certificatesigningrequests.certificates.k8s.io.yaml`
- `mutatingwebhookconfigurations...yaml`, `validatingwebhookconfigurations...yaml`
- `flowschemas...yaml`, `prioritylevelconfigurations...yaml`, `runtimeclasses...yaml`

---

## 5. Apply each app namespace

Restore one namespace at a time. Run a dry-run first: the API server validates everything without changing anything.

```
NS=<app-namespace>

# 1. Dry run: fix any errors before continuing
kubectl apply --server-side --dry-run=server -R -f $CLEAN/$NS

# 2. Config first: service accounts, secrets, configmaps, volumes, RBAC
for f in serviceaccounts secrets configmaps persistentvolumeclaims \
         roles.rbac.authorization.k8s.io rolebindings.rbac.authorization.k8s.io; do
  [ -f "$CLEAN/$NS/$f.yaml" ] && kubectl apply --server-side -f "$CLEAN/$NS/$f.yaml"
done

# 3. Everything else: deployments, services, ingresses, cronjobs...
kubectl apply --server-side -R -f $CLEAN/$NS
```

Notes:

- If step 3 reports a conflict with another field manager (common when re-running), add `--force-conflicts`.
- If something fails because a dependency didn't exist yet, run step 3 again. Apply is idempotent.
- If your apps were deployed with Helm, reinstall them with `helm install` (as in step 3) instead of applying their YAML.
- PVCs are recreated **empty**, using the new cluster's storage. Restore their contents in step 6.

Repeat for each app namespace (and `default`, if it applies).

---

## 6. Restore volume data

For each app that keeps state in a PVC, restore its data from your data backup. Examples:

- Databases: `pg_restore` / `mysql < dump.sql`, run with `kubectl exec` or a one-off Job once the pod is up
- Files: `kubectl cp ./data <namespace>/<pod>:/path/in/container`
- Volume snapshots: restore with your provider's snapshot tooling or Velero

To find out which apps need data:

```
kubectl get pvc -A
```

---

## 7. Verify and cut over

```
kubectl get pods -A | grep -v -E 'Running|Completed'   # anything still broken?
kubectl get pvc -A                                     # all Bound?
kubectl get ingress -A                                 # hosts + address
kubectl get certificates -A                            # if using cert-manager: READY=True
kubectl get events -A --sort-by=.lastTimestamp | tail -30
```

Then:

1. **Update DNS.** The ingress controller's LoadBalancer has a new external IP (`kubectl get svc -A | grep LoadBalancer`). Point your domains' A records at it.
2. **Wait for TLS.** cert-manager reissues certificates once DNS resolves to the new cluster. Check with `kubectl describe certificate -n <app-namespace>`.
3. **Test each app** through its public URL.
4. **Retire the old cluster only after everything checks out.** Take one last backup of it first.

---

## Quick reference

```
export KUBECONFIG=/path/to/new-kubeconfig.yaml && kubectl get nodes
./scripts/clean.sh $BACKUP && export CLEAN=${BACKUP%/}-clean
# reinstall Helm add-ons (ingress, cert-manager, monitoring...)
kubectl apply --server-side -f $CLEAN/_cluster/namespaces.yaml
# apply your CRDs / ClusterIssuers / custom cluster resources as needed
kubectl apply --server-side --dry-run=server -R -f $CLEAN/<app-namespace>
kubectl apply --server-side -R -f $CLEAN/<app-namespace>
# restore volume data, update DNS, verify
```
