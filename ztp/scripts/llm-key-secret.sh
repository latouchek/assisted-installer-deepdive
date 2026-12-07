#!/usr/bin/env bash
# Puts the API key of the external LLM server into the Secret remote-llm-key of the project rhoai-demo on a
# spoke (README part 10, external model). The key is read from a file of the lab host, never from Git and
# never from the command line:
#   install -d -m 700 /etc/ztp-lab && (umask 077; read -rs -p "API key: " K && printf '%s' "$K" > /etc/ztp-lab/llm-api-key)
#
# Usage: scripts/llm-key-secret.sh [spoke]       default: spoke03
# Variables: KEY_FILE (default /etc/ztp-lab/llm-api-key), CREDS_DIR (default /opt/assisted-installer-deepdive).
set -euo pipefail
SPOKE=${1:-spoke03}
KEY_FILE=${KEY_FILE:-/etc/ztp-lab/llm-api-key}
KUBE=${CREDS_DIR:-/opt/assisted-installer-deepdive}/kube/config-$SPOKE
[ -s "$KEY_FILE" ] || { echo "no API key in $KEY_FILE" >&2; exit 1; }
[ -s "$KUBE" ] || { echo "no kubeconfig $KUBE: scripts/spoke-credentials.sh $SPOKE" >&2; exit 1; }
oc --kubeconfig "$KUBE" get namespace rhoai-demo >/dev/null \
  || { echo "no project rhoai-demo on $SPOKE yet (workloads/rhoai-demo, README part 10)" >&2; exit 1; }

# Server-side apply from a generated manifest: the key is not in the process list, and no
# last-applied-configuration annotation keeps it in clear text.
oc --kubeconfig "$KUBE" -n rhoai-demo create secret generic remote-llm-key \
  --from-file=OPENAI_API_KEY="$KEY_FILE" --dry-run=client -o yaml \
  | oc --kubeconfig "$KUBE" apply --server-side --force-conflicts --field-manager=llm-key-secret -f - >/dev/null
echo "Secret remote-llm-key in rhoai-demo on $SPOKE"
