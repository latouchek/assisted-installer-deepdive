#!/usr/bin/env bash
# Move the chat app to another cluster with ACM (README part 23, Step 78): the label model-chat=active goes to the target,
# the other candidates get model-chat=standby. ACM changes the decision of the Placement model-chat, the ApplicationSet
# model-chat creates the Application of the target and deletes the one of the old cluster (with the app there).
# Prints the timeline: decision, Applications, and the answers of the app on the old and the new cluster.
#
# Usage: demos/model-serving/chat-app/move.sh <cluster>      e.g. spoke03, or local-cluster for the hub
# Needs deployment/model-chat.yaml applied on the hub (scripts/bootstrap-gitops.sh) and the kubeconfig of the hub.
set -euo pipefail
TARGET=${1:?usage: move.sh <cluster> (spoke03, local-cluster...)}
export KUBECONFIG=${CREDS_DIR:-/opt/assisted-installer-deepdive}/kube/config-hub-cluster
NS=openshift-gitops
oc get managedcluster "$TARGET" >/dev/null
decision() {
  oc -n $NS get placementdecision -l cluster.open-cluster-management.io/placement=model-chat \
    -o jsonpath='{.items[*].status.decisions[*].clusterName}'
}
# The address of the app on a cluster: model-chat-model-chat.<apps domain of the cluster>
url() {
  local d
  if [ "$1" = local-cluster ]; then d=$(oc get ingresses.config cluster -o jsonpath='{.spec.domain}')
  else d=apps.$1.lab.test; fi
  echo "https://model-chat-model-chat.$d/healthz"
}
FROM=$(decision)
[ "$FROM" = "$TARGET" ] && { echo "the app is already on $TARGET"; exit 0; }
echo "the app is on ${FROM:-no cluster}, moving to $TARGET"
for c in $(oc get managedcluster -l model-chat -o jsonpath='{.items[*].metadata.name}'); do
  [ "$c" != "$TARGET" ] && oc label managedcluster "$c" model-chat=standby --overwrite >/dev/null
done
START=$(date +%s)
oc label managedcluster "$TARGET" model-chat=active --overwrite >/dev/null
echo "t+0s    label model-chat=active on $TARGET"

t() { echo "t+$(( $(date +%s) - START ))s"; }
code() { curl -sk -m 3 -o /dev/null -w '%{http_code}' "$1" || true; }
last=""
while :; do
  d=$(decision)
  apps=$(oc -n $NS get applications.argoproj.io -o jsonpath='{range .items[?(@.spec.project=="model-chat")]}{.metadata.name}={.status.sync.status}/{.status.health.status}{.metadata.deletionTimestamp} {end}')
  old=${FROM:+$(code "$(url "$FROM")")}
  new=$(code "$(url "$TARGET")")
  line="decision=$d | $apps| app on ${FROM:-none}: ${old:--} | app on $TARGET: $new"
  [ "$line" != "$last" ] && printf '%-7s %s\n' "$(t)" "$line" && last=$line
  if [ "$new" = 200 ] && { [ -z "$FROM" ] || ! grep -q "model-chat-$FROM=" <<<"$apps"; }; then break; fi
  [ $(( $(date +%s) - START )) -gt 600 ] && { echo "not moved after 10 minutes" >&2; exit 1; }
  sleep 2
done
echo "moved in $(( $(date +%s) - START ))s: $(url "$TARGET" | sed 's#/healthz##')"
