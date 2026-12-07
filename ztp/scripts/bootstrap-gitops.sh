#!/usr/bin/env bash
# Points Argo CD of the hub at this repository: creates the AppProjects, the RBAC and the two
# Applications of deployment/ ("clusters" -> siteconfig/, "policies" -> policies/).
# From then on, a commit in Git is enough to add, change or remove a cluster or a policy.
#
# Usage: scripts/bootstrap-gitops.sh [branch]      default: main
#   A branch other than main lets you test changes before merging them.
# Variable: GIT_REPO (default https://github.com/latouchek/ztp-blog.git) for a fork.
set -euo pipefail
cd "$(dirname "$0")/.."
REV=${1:-main}
REPO=${GIT_REPO:-https://github.com/latouchek/ztp-blog.git}
oc whoami >/dev/null

oc apply -k deployment/ >/dev/null
for app in clusters policies; do
  oc -n openshift-gitops patch application "$app" --type merge \
    -p "{\"spec\":{\"source\":{\"repoURL\":\"$REPO\",\"targetRevision\":\"$REV\"}}}" >/dev/null
done
echo "Argo CD follows $REPO, branch $REV:"
oc -n openshift-gitops get applications.argoproj.io clusters policies \
  -o custom-columns=APP:.metadata.name,PATH:.spec.source.path,REVISION:.spec.source.targetRevision,SYNC:.status.sync.status,HEALTH:.status.health.status
