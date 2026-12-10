#!/usr/bin/env bash
# Puts the API key of the external LLM server into the Secret remote-llm-key of a project (default rhoai-demo)
# on a spoke (README part 10, external model). The key is read from a file of the lab host, never from Git and
# never from the command line:
#   install -d -m 700 /etc/ztp-lab && (umask 077; read -rs -p "API key: " K && printf '%s' "$K" > /etc/ztp-lab/llm-api-key)
#
# Usage: scripts/llm-key-secret.sh [spoke] [project]       defaults: spoke03 rhoai-demo
# Variables: KEY_FILE (default /etc/ztp-lab/llm-api-key), CREDS_DIR (default /opt/assisted-installer-deepdive).
set -euo pipefail
SPOKE=${1:-spoke03}
NS=${2:-rhoai-demo}
KEY_FILE=${KEY_FILE:-/etc/ztp-lab/llm-api-key}
KUBE=${CREDS_DIR:-/opt/assisted-installer-deepdive}/kube/config-$SPOKE
[ -s "$KEY_FILE" ] || { echo "no API key in $KEY_FILE" >&2; exit 1; }
[ -s "$KUBE" ] || { echo "no kubeconfig $KUBE: scripts/spoke-credentials.sh $SPOKE" >&2; exit 1; }
oc --kubeconfig "$KUBE" get namespace "$NS" >/dev/null \
  || { echo "no project $NS on $SPOKE yet (workloads/, README part 10)" >&2; exit 1; }

# Server-side apply from a generated manifest: the key is not in the process list, and no
# last-applied-configuration annotation keeps it in clear text.
# Label ogx.io/watch: the OGX server of the project (Llama Stack) may read the key too.
oc --kubeconfig "$KUBE" -n "$NS" create secret generic remote-llm-key \
  --from-file=OPENAI_API_KEY="$KEY_FILE" --dry-run=client -o yaml \
  | oc label --local -f - ogx.io/watch=true -o yaml \
  | oc --kubeconfig "$KUBE" apply --server-side --force-conflicts --field-manager=llm-key-secret -f - >/dev/null
echo "Secret remote-llm-key in $NS on $SPOKE"
