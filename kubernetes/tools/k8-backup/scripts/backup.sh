#!/usr/bin/env bash
# k8-backup - export every resource in a Kubernetes cluster to YAML files
#
# Example usage
#   cd ./kubernetes/tools/k8-backup
#   KUBECONFIG=/path/to/kubeconfig.yaml ./scripts/backup.sh
#
# Optional env vars
#   KUBECONFIG   kubeconfig to use (defaults to kubectl's current context)
#   OUTPUT_PATH  where to write the backup (default: ./output/backup-<timestamp>)
#
# Output layout
#   $OUTPUT_PATH/_cluster/<resource>.yaml        cluster-scoped resources
#   $OUTPUT_PATH/<namespace>/<resource>.yaml     namespaced resources
#
# NOTE: The output contains your Secrets (base64, NOT encrypted).
#       Never commit it. ./output is git-ignored.

set -uo pipefail

if [ -z "${OUTPUT_PATH:-}" ]; then
  OUTPUT_PATH="./output/backup-$(date +%Y%m%d-%H%M%S)"
fi

# Resource types that are skipped: runtime objects that controllers
# recreate on their own (pods, replicasets...), node info, and noise.
skip() {
  case "$1" in
    events|events.events.k8s.io|pods|replicasets.apps|endpoints|\
    endpointslices.discovery.k8s.io|controllerrevisions.apps|\
    leases.coordination.k8s.io|pods.metrics.k8s.io|nodes.metrics.k8s.io|\
    nodes|componentstatuses) return 0 ;;
  esac
  return 1
}

# dump <resource> <outfile> [extra kubectl args...]
dump() {
  local r="$1" f="$2"; shift 2
  local y
  y=$(kubectl get "$r" "$@" -o yaml 2>/dev/null) || return
  [[ "$y" == *"items: []"* ]] && return        # skip empty lists
  mkdir -p "$(dirname "$f")"
  printf '%s\n' "$y" > "$f"
  echo "  saved $f"
}

if ! command -v kubectl >/dev/null 2>&1; then
  echo "kubectl not found in PATH" >&2
  exit 1
fi

CONTEXT=$(kubectl config current-context 2>/dev/null || echo "unknown")
echo "Backing up cluster (context: $CONTEXT) -> $OUTPUT_PATH"
if ! kubectl get ns >/dev/null 2>&1; then
  echo "Cannot reach the cluster. Check KUBECONFIG / your current context." >&2
  exit 1
fi

echo "== Cluster-scoped resources"
for r in $(kubectl api-resources --namespaced=false --verbs=list -o name); do
  skip "$r" && continue
  dump "$r" "$OUTPUT_PATH/_cluster/$r.yaml"
done

echo "== Namespaced resources"
NS_RES=$(kubectl api-resources --namespaced=true --verbs=list -o name)
for ns in $(kubectl get ns -o jsonpath='{.items[*].metadata.name}'); do
  echo "-- $ns"
  for r in $NS_RES; do
    skip "$r" && continue
    dump "$r" "$OUTPUT_PATH/$ns/$r.yaml" -n "$ns"
  done
done

echo "Done -> $OUTPUT_PATH"
