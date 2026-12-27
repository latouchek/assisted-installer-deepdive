#!/usr/bin/env bash
# Creates the two Secrets a ClusterInstance refers to, which are kept out of Git:
#   pull-secret     the Red Hat pull secret (.dockerconfigjson) used to install the cluster
#   <cluster>-bmc   user and password of the BMC (here sushy-tools: /etc/sushy/bmc-password)
#
# Usage: scripts/create-spoke-secrets.sh [cluster]        default: spoke01
# Variables: PULL_SECRET_FILE (default /opt/assisted-installer-deepdive/pull-secret.json),
#            BMC_USER (admin), BMC_PASSWORD_FILE (/etc/sushy/bmc-password). Needs oc logged in to the hub.
set -euo pipefail
CLUSTER=${1:-spoke01}
PULL_SECRET_FILE=${PULL_SECRET_FILE:-/opt/assisted-installer-deepdive/pull-secret.json}
BMC_USER=${BMC_USER:-admin}
BMC_PASSWORD_FILE=${BMC_PASSWORD_FILE:-/etc/sushy/bmc-password}

[ -s "$PULL_SECRET_FILE" ] || { echo "pull secret not found: $PULL_SECRET_FILE" >&2; exit 1; }
[ -s "$BMC_PASSWORD_FILE" ] || { echo "BMC password not found: $BMC_PASSWORD_FILE (lab/setup-sushy.sh)" >&2; exit 1; }
export KUBECONFIG=${KUBECONFIG:-${KUBE_DIR:-/opt/assisted-installer-deepdive/kube}/config-hub-cluster}   # the hub, also in a shell without it
oc whoami >/dev/null

# The namespace is also in Git (siteconfig/<cluster>/namespace.yaml): whichever comes first creates it.
oc create namespace "$CLUSTER" --dry-run=client -o yaml | oc apply -f - >/dev/null

oc -n "$CLUSTER" create secret generic pull-secret --type=kubernetes.io/dockerconfigjson \
  --from-file=.dockerconfigjson="$PULL_SECRET_FILE" --dry-run=client -o yaml | oc apply -f - >/dev/null
oc -n "$CLUSTER" create secret generic "$CLUSTER-bmc" \
  --from-literal=username="$BMC_USER" --from-file=password="$BMC_PASSWORD_FILE" \
  --dry-run=client -o yaml | oc apply -f - >/dev/null

echo "Secrets in namespace $CLUSTER:"
oc -n "$CLUSTER" get secret pull-secret "$CLUSTER-bmc" -o custom-columns=NAME:.metadata.name,TYPE:.type --no-headers
