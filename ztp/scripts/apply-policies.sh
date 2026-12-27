#!/usr/bin/env bash
# Applies changed policies to a spoke that is already installed. TALM enforces them once, at the installation; afterwards a
# ClusterGroupUpgrade does it (README part 13). Run it after the merge, when Argo CD has synced `policies`.
#
# Usage: scripts/apply-policies.sh <spoke> [policy...]          shows what would be applied (server-side dry run)
#        scripts/apply-policies.sh <spoke> --yes [policy...]    applies and waits
# Default: every NonCompliant policy, in the order of the waves, except <profile>-cluster-version: that one updates OpenShift
# (about an hour, reboots), so it must be named.
# exit 0 done or nothing to do, 1 failed, 2 not finished in time. Variables: KUBE_DIR, TIMEOUT (minutes, 60; 120 for an update)
set -euo pipefail
S=${1:?usage: $0 <spoke> [--yes] [policy...]}; shift
YES=; args=(); for a in "$@"; do if [ "$a" = --yes ]; then YES=1; else args+=("$a"); fi; done; set -- ${args[@]+"${args[@]}"}   # --yes anywhere
KUBE_DIR=${KUBE_DIR:-/opt/assisted-installer-deepdive/kube}; TIMEOUT=${TIMEOUT:-60}
hub() { oc --kubeconfig "$KUBE_DIR/config-hub-cluster" "$@"; }
hub get managedcluster "$S" -o name >/dev/null
state=$(hub -n "$S" get policies -o json | jq -r '.items[] | "\(.metadata.name | sub("^ztp-policies\\."; "")) \(.status.compliant // "Pending")"')
if [ $# -gt 0 ]; then
  want=("$@"); for p in "$@"; do grep -q "^$p " <<<"$state" || { echo "$p is not a policy of $S:"; echo "$state"; exit 1; }; done
else
  mapfile -t want < <(awk '$2 != "Compliant" && $1 !~ /-cluster-version$/ {print $1}' <<<"$state")
  awk '$2 != "Compliant" && $1 ~ /-cluster-version$/ {print "left out, it updates OpenShift: " $1}' <<<"$state"
fi
[ ${#want[@]} -gt 0 ] || { echo "nothing to apply: the policies of $S are Compliant (changed in Git? merged and synced?)"; exit 0; }
list=$(hub -n ztp-policies get policies -o json | jq -c '[.items[] | select(.metadata.name | IN($ARGS.positional[]))]
  | sort_by((.metadata.annotations["ran.openshift.io/ztp-deploy-wave"] // "9999") | tonumber) | map(.metadata.name)' --args "${want[@]}")
CGU=$S-$(date +%m%d%H%M)
# TALM names a Placement <cgu>-<policy>-placement-xxxxx; over 63 characters no cluster is ever selected
for p in $(jq -r '.[]' <<<"$list"); do n="$CGU-$p-placement-xxxxx"; [ ${#n} -le 63 ] || { echo "names too long for TALM: $n (${#n} > 63)"; exit 1; }; done
manifest=$(jq -n --arg n "$CGU" --arg s "$S" --argjson p "$list" --argjson t "$TIMEOUT" '{apiVersion: "ran.openshift.io/v1alpha1", kind: "ClusterGroupUpgrade",
  metadata: {name: $n, namespace: "ztp-install"}, spec: {clusters: [$s], managedPolicies: $p, enable: true, remediationStrategy: {maxConcurrency: 1, timeout: $t}}}')
echo "$S: $(jq -r 'join(", ")' <<<"$list")"
if [ -z "$YES" ]; then hub create --dry-run=server -f - <<<"$manifest"; echo "nothing applied: add --yes"; exit 0; fi
hub create -f - <<<"$manifest"
prev=
for _ in $(seq 1 $((TIMEOUT * 6 + 12))); do
  c=$(hub -n ztp-install get clustergroupupgrade "$CGU" -o json 2>/dev/null || echo '{}')
  now=$(jq -r '[.status.conditions[]? | "\(.type)=\(.status)"] | join(" ")' <<<"$c")
  [ "$now" = "$prev" ] || { echo "$(date +%T) $now"; prev=$now; }
  case " $now " in *" Succeeded=True "*) echo "done: now check the effect on $S itself"; exit 0 ;; *" Succeeded=False "*" Progressing=False "*|*" Progressing=False "*" Succeeded=False "*|*" Validated=False "*)
    jq -r '.status.conditions[] | "\(.type): \(.message)"' <<<"$c"; exit 1 ;; esac
  sleep 10
done
echo "not finished after $TIMEOUT min: scripts/status.sh $S"; exit 2
