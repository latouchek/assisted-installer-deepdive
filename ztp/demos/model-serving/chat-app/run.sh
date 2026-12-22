#!/usr/bin/env bash
# The chat app of README part 23 (Step 77) on the hub cluster: outside the spoke, calling the model through its Routes.
# Writes the CA of the Routes of the spoke into spoke-ingress-ca.crt (public data), applies this folder
# (kustomization.yaml: namespace model-chat, the code from app.py, Deployment, Service, Route), waits, prints the URL.
#
# Usage: demos/model-serving/chat-app/run.sh [spoke] [--stop]
#   spoke     default spoke03 (kubeconfigs of the hub and the spoke: kube/config-hub-cluster, kube/config-<spoke>)
#   --stop    delete the namespace model-chat on the hub
# Placed by ACM instead (README Step 78): deployment/model-chat.yaml, label model-chat=active on a cluster; then Argo CD
# owns the app: move it with move.sh, do not run this script (Argo CD would undo it).
# Elsewhere (a laptop): MODEL_CA=<ca file> python3 app.py, then http://localhost:8088
set -euo pipefail
SPOKE=spoke03; STOP=no
for a in "$@"; do case $a in --stop) STOP=yes ;; *) SPOKE=$a ;; esac; done
HERE=$(cd "$(dirname "$0")" && pwd)
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}
HUB=$CREDS/kube/config-hub-cluster
SPK=$CREDS/kube/config-$SPOKE
if [ "$STOP" = yes ]; then oc --kubeconfig "$HUB" delete namespace model-chat --ignore-not-found; exit 0; fi
for k in "$HUB" "$SPK"; do [ -s "$k" ] || { echo "no kubeconfig $k" >&2; exit 1; }; done

# The CA that signs the Routes of the spoke (its ingress certificate, public): https verified, no --insecure. Written
# into spoke-ingress-ca.crt, which kustomization.yaml turns into the ConfigMap model-chat-spoke-ca
CA=$(oc --kubeconfig "$SPK" -n openshift-config-managed get configmap default-ingress-cert -o jsonpath='{.data.ca-bundle\.crt}')
grep -q 'BEGIN CERTIFICATE' <<<"$CA" || { echo "no ingress CA read from $SPOKE" >&2; exit 1; }
{ sed -n '1,/^# after/p' "$HERE/spoke-ingress-ca.crt" | grep '^#'; echo "$CA"; } > "$HERE/spoke-ingress-ca.crt.new"
mv -f "$HERE/spoke-ingress-ca.crt.new" "$HERE/spoke-ingress-ca.crt"
oc --kubeconfig "$HUB" apply -k "$HERE"
oc --kubeconfig "$HUB" -n model-chat rollout status deployment/model-chat --timeout=10m
echo "chat app: https://$(oc --kubeconfig "$HUB" -n model-chat get route model-chat -o jsonpath='{.spec.host}')"
