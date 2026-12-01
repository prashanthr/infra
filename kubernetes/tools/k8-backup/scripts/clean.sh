#!/usr/bin/env bash
# k8-backup clean - strip cluster-specific fields from a backup so it can be
# applied to a NEW cluster. The original backup is left untouched; a cleaned
# copy is written next to it.
#
# Requires yq v4 (https://github.com/mikefarah/yq) - `brew install yq`
#
# Example usage
#   cd ./kubernetes/tools/k8-backup
#   ./scripts/clean.sh ./output/backup-20260101-120000
#   # -> ./output/backup-20260101-120000-clean
#
# What gets removed
#   - uid, resourceVersion, creationTimestamp, generation, managedFields,
#     last-applied-configuration annotation and .status on every object
#   - objects owned by another object (ownerReferences) - their controller
#     recreates them (e.g. Jobs created by CronJobs, cert-manager Orders)
#   - the auto-generated kube-root-ca.crt ConfigMap in every namespace
#   - legacy service-account-token Secrets (the new cluster mints its own)
#   - Service clusterIP/clusterIPs (headless "None" services are kept as-is)
#   - PVC bindings to the old cluster's volumes/nodes

set -euo pipefail

SRC="${1:-}"
if [ -z "$SRC" ] || [ ! -d "$SRC" ]; then
  echo "Usage: $0 <backup-dir> [output-dir]" >&2
  exit 1
fi
SRC="${SRC%/}"
DEST="${2:-${SRC}-clean}"

if ! command -v yq >/dev/null 2>&1; then
  echo "yq not found. Install yq v4: brew install yq" >&2
  exit 1
fi
if ! yq --version 2>&1 | grep -Eq 'version v?4\.'; then
  echo "yq v4 (mikefarah/yq) is required. Found: $(yq --version 2>&1)" >&2
  exit 1
fi

if [ -e "$DEST" ]; then
  echo "$DEST already exists - remove it or pass a different output dir" >&2
  exit 1
fi

cp -R "$SRC" "$DEST"

FILTER='
  del(.items[] | select(.metadata.ownerReferences)) |
  del(.items[] | select(.kind == "ConfigMap" and .metadata.name == "kube-root-ca.crt")) |
  del(.items[] | select(.kind == "Secret" and .type == "kubernetes.io/service-account-token")) |
  del(.items[].metadata.uid,
      .items[].metadata.resourceVersion,
      .items[].metadata.creationTimestamp,
      .items[].metadata.generation,
      .items[].metadata.managedFields,
      .items[].metadata.annotations."kubectl.kubernetes.io/last-applied-configuration",
      .items[].status) |
  del(.items[] | select(.kind == "Service" and .spec.clusterIP != "None") | .spec.clusterIP, .spec.clusterIPs) |
  del(.items[] | select(.kind == "PersistentVolumeClaim") |
      .spec.volumeName,
      .metadata.annotations."pv.kubernetes.io/bind-completed",
      .metadata.annotations."pv.kubernetes.io/bound-by-controller",
      .metadata.annotations."volume.kubernetes.io/selected-node")
'

find "$DEST" -name '*.yaml' | while read -r f; do
  yq -i "$FILTER" "$f"
  # Drop files that are now empty (everything in them was auto-generated)
  if [ "$(yq '.items | length' "$f")" = "0" ]; then
    rm "$f"
  else
    echo "  cleaned $f"
  fi
done

# Remove folders left empty
find "$DEST" -type d -empty -delete

echo "Done -> $DEST"
