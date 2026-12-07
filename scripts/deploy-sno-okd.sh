#!/usr/bin/env bash
# Single Node OpenShift with OKD (CentOS Stream CoreOS), no operator at install time.
# Needs the Assisted Installer started with assisted-installer/configmap-okd.yml. See config/sno-okd.env
# and docs/11-okd-sno.md.
REPO_DIR="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
SECRET="${OKD_PULL_SECRET_FILE:-$REPO_DIR/okd.pull-secret.json}"
# OKD needs no Red Hat pull secret, but the Assisted Installer requires one: a placeholder does it
if [ ! -s "$SECRET" ]; then
  echo '{"auths":{"fake":{"auth":"aWQ6cGFzcwo="}}}' > "$SECRET"
  echo "Created a placeholder pull secret: $SECRET"
fi
# OKD_TOPOLOGY: sno-okd (default) or sno-okd-ai (deploy-sno-okd-ai.sh)
exec bash "$REPO_DIR/scripts/deploy-cluster.sh" "${OKD_TOPOLOGY:-sno-okd}" "$@"
