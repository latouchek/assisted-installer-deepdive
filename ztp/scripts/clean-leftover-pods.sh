#!/usr/bin/env bash
# Deletes the leftover pods of the hub and of the spokes: a rule of the lab, after an installation, a reboot or a repair.
# A leftover is a pod in phase Failed for more than MIN_AGE minutes, whose work is done by others:
#   - ReplicaSet, StatefulSet, DaemonSet: all the replicas wanted are ready (for a Deployment: those of the Deployment);
#   - installer-*, revision-pruner-* of the control plane: its ClusterOperator is Available, not Degraded, not Progressing;
#   - Job of a namespace openshift-*: the Job has ended (Failed or Complete), it will not use the pod again.
# Also deleted, in any phase: a pod that waits for an image of the internal registry without a pull secret, when its ServiceAccount has
# one now and a controller creates it again (it was created before the registry; its volumes stay).
# Kept, and listed: a pod without owner, a Job of a user (its log is the evidence), a pod whose owner is not healthy.
#
# Usage: scripts/clean-leftover-pods.sh [--dry-run] [cluster...]     default: hub-cluster and each spoke with a kubeconfig
# exit 0 done, 1 a cluster could not be read. Variables: KUBE_DIR, MIN_AGE (10)
set -uo pipefail
DRY=; [ "${1:-}" = --dry-run ] && { DRY=1; shift; }
KUBE_DIR=${KUBE_DIR:-/opt/assisted-installer-deepdive/kube}; MIN_AGE=${MIN_AGE:-10}; rc=0
if [ $# -gt 0 ]; then CLUSTERS=("$@"); else
  CLUSTERS=(hub-cluster)
  for c in $(oc --kubeconfig "$KUBE_DIR/config-hub-cluster" --request-timeout=10s get managedcluster -l 'local-cluster!=true' -o jsonpath='{.items[*].metadata.name}'); do
    [ -s "$KUBE_DIR/config-$c" ] && CLUSTERS+=("$c") || echo "$c: no kubeconfig, not cleaned (scripts/spoke-credentials.sh $c)"
  done
fi
for c in "${CLUSTERS[@]}"; do
  k() { oc --kubeconfig "$KUBE_DIR/config-$c" --request-timeout=20s "$@"; }
  if ! pods=$(k get pods -A --field-selector=status.phase=Failed -o json 2>/dev/null) \
     || ! own=$(k get replicasets,deployments,statefulsets,daemonsets,jobs -A -o json 2>/dev/null) || ! co=$(k get clusteroperators -o json 2>/dev/null); then
    echo "$c: not readable"; rc=1; continue
  fi
  if ! list=$(jq -rn --slurpfile p <(echo "$pods") --slurpfile o <(echo "$own") --slurpfile c <(echo "$co") --argjson min "$MIN_AGE" '
    ($o[0].items | INDEX("\(.kind)/\(.metadata.namespace)/\(.metadata.name)")) as $own
    | ($c[0].items | INDEX(.metadata.name)) as $co
    | def st($x; $t): [$x.status.conditions[]? | select(.type==$t) | .status][0];
      def ready($x): if $x == null then false
        elif $x.kind == "DaemonSet" then ($x.status.numberReady // 0) >= ($x.status.desiredNumberScheduled // 0)
        else ($x.status.readyReplicas // 0) >= ($x.spec.replicas // 1) end;
      def why: . as $p | .metadata.namespace as $ns | ([.metadata.ownerReferences[]? | select(.controller)][0] // .metadata.ownerReferences[0]) as $r
        | ($own["\($r.kind)/\($ns)/\($r.name)"]) as $x
        | if (now - (.metadata.creationTimestamp | fromdateiso8601)) < $min * 60 then "keep younger than \($min) min"
          elif $r == null then "keep no owner: nothing puts it back"
          elif (.metadata.name | test("^(installer|revision-pruner)-")) and ($ns | startswith("openshift-kube-") or . == "openshift-etcd") then
            ($co[if $ns == "openshift-etcd" then "etcd" else ($ns | sub("^openshift-"; "")) end]) as $op
            | if st($op; "Available") == "True" and st($op; "Degraded") == "False" and st($op; "Progressing") == "False"
              then "delete old installer, ClusterOperator \($op.metadata.name) healthy" else "keep its ClusterOperator is not healthy" end
          elif $r.kind == "ReplicaSet" then
            ([$x.metadata.ownerReferences[]? | select(.kind=="Deployment") | .name][0]) as $d
            | (if $d then $own["Deployment/\($ns)/\($d)"] else $x end) as $w
            | if ready($w) then "delete replaced, \($w.kind) \($w.metadata.name) ready" else "keep \($r.kind) \($r.name) is not ready" end
          elif ($r.kind == "StatefulSet" or $r.kind == "DaemonSet") then
            if ready($x) then "delete replaced, \($r.kind) \($r.name) ready" else "keep \($r.kind) \($r.name) is not ready" end
          elif $r.kind == "Job" then
            if ($ns | startswith("openshift-") | not) then "keep Job of a user: read its log first"
            elif $x == null or st($x; "Failed") == "True" or st($x; "Complete") == "True" then "delete Job \($r.name) has ended"
            else "keep Job \($r.name) still runs" end
          else "keep owner \($r.kind): not a known case" end;
      $p[0].items[] | "\(.metadata.namespace) \(.metadata.name) \(why)"'); then echo "$c: answer of the API not understood, nothing deleted"; rc=1; continue; fi
  stuck=$(jq -rn --slurpfile p <(k get pods -A --field-selector=status.phase=Pending -o json 2>/dev/null || echo '{"items":[]}') --slurpfile s <(k get serviceaccounts -A -o json 2>/dev/null || echo '{"items":[]}') '
    ($s[0].items | INDEX("\(.metadata.namespace)/\(.metadata.name)")) as $sa | $p[0].items[]
    | select((.spec.imagePullSecrets // []) == [] and any(.metadata.ownerReferences[]?; .controller)
        and any(.status.containerStatuses[]?; (.state.waiting.reason // "" | test("^(ImagePullBackOff|ErrImagePull)$")) and (.image | startswith("image-registry.openshift-image-registry.svc")))
        and (($sa["\(.metadata.namespace)/\(.spec.serviceAccountName)"].imagePullSecrets // []) != []))
    | "\(.metadata.namespace) \(.metadata.name) delete created before the registry, without a pull secret"')
  list=$(printf '%s\n%s\n' "$list" "$stuck" | sed '/^$/d')
  [ -n "$list" ] || { echo "$c: no leftover pod"; continue; }
  while read -r ns pod what why; do
    if [ "$what" = delete ] && [ -z "$DRY" ]; then k -n "$ns" delete pod "$pod" --wait=false >/dev/null && echo "$c: deleted $ns/$pod ($why)" || rc=1
    else echo "$c: $([ "$what" = delete ] && echo would delete || echo KEPT) $ns/$pod ($why)"; fi
  done <<<"$list"
done
exit $rc
