#!/usr/bin/env bash
# Renders policies/ of this working copy exactly as Argo CD will: in its repo server on the hub, with the PolicyGenerator
# plugin installed there (nothing to install here, README part 6). Run it before committing a change of policies/.
#
# Usage: scripts/render-policies.sh            the manifests on stdout, a summary on stderr
#        scripts/render-policies.sh --check    no manifests: summary, length of the names, server-side dry run on the hub
# Changes nothing: a temporary folder in the pod, removed at the end. Exit code 1 when something is wrong.
# Variables: KUBE_DIR (/opt/assisted-installer-deepdive/kube)
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
KUBE_DIR=${KUBE_DIR:-/opt/assisted-installer-deepdive/kube}
hub() { oc --kubeconfig "$KUBE_DIR/config-hub-cluster" "$@"; }
OUT=$(mktemp); trap 'rm -f "$OUT"' EXIT

tar czf - policies | hub exec -i -n openshift-gitops deploy/openshift-gitops-repo-server -c argocd-repo-server -- sh -c '
  d=$(mktemp -d) && trap "rm -rf $d" EXIT && tar xzf - -C "$d" && cd "$d/policies" && kustomize build --enable-alpha-plugins .' > "$OUT"
[ -s "$OUT" ] || { echo "KO    nothing rendered" >&2; exit 1; }
echo "rendered: $(grep -E '^kind:' "$OUT" | sort | uniq -c | awk '{print $1, $3}' | paste -sd, | sed 's/,/, /g')" >&2
[ "${1:-}" = --check ] || { cat "$OUT"; exit 0; }

rc=0
# ACM copies a policy as <namespace>.<name>, in a label: 63 characters at most
while read -r ns name; do
  [ $((${#ns} + 1 + ${#name})) -le 63 ] || { echo "KO    policy name too long: $ns.$name"; rc=1; }
done < <(hub create --dry-run=client -o json -f "$OUT" | jq -r '(.items[]?, select(.kind=="Policy")) | select(.kind=="Policy") | "\(.metadata.namespace) \(.metadata.name)"')
# On a new hub the namespaces of policies/ do not exist before Argo CD creates them, and a dry run creates nothing: the objects
# of a missing namespace are checked in the namespace "default" (met on 2026-12-27: this check could not pass before bootstrap-gitops.sh)
DRY=$(mktemp); trap 'rm -f "$OUT" "$DRY"' EXIT; cp "$OUT" "$DRY"
for ns in $(hub create --dry-run=client -o json -f "$OUT" | jq -r '(.items[]?, .) | select(.kind=="Namespace") | .metadata.name' | sort -u); do
  hub get namespace "$ns" >/dev/null 2>&1 && continue
  echo "INFO  namespace $ns not created yet: its objects are checked in default" >&2
  sed -i -E "s/^(  namespace: )\"?$ns\"?\$/\1default/" "$DRY"
done
err=$(hub apply --dry-run=server -f "$DRY" 2>&1 >/dev/null) || { echo "KO    refused by the hub: $(grep -v '^Warning' <<<"$err" | head -5)"; rc=1; }
[ $rc = 0 ] && echo "OK    policies/ accepted by the hub (dry run)"
exit $rc
