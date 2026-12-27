#!/usr/bin/env bash
# Points Argo CD of the hub at this repository: creates the AppProjects, the RBAC and the two
# Applications of deployment/ ("clusters" -> siteconfig/, "policies" -> policies/).
# From then on, a commit in Git is enough to add, change or remove a cluster or a policy.
#
# Usage: scripts/bootstrap-gitops.sh [branch]      default: main
#   A branch other than main lets you test changes before merging them.
# Variable: GIT_REPO (default https://github.com/latouchek/assisted-installer-deepdive.git) for a fork.
set -euo pipefail
cd "$(dirname "$0")/.."
REV=${1:-main}
REPO=${GIT_REPO:-https://github.com/latouchek/assisted-installer-deepdive.git}
# Folder of the clusters: ztp/siteconfig, or ztp/siteconfig-disconnected for the disconnected lab
SITECONFIG_PATH=${SITECONFIG_PATH:-ztp/siteconfig}
# Folder of the policies: ztp/policies, or ztp/policies-disconnected
POLICIES_PATH=${POLICIES_PATH:-ztp/policies}
export KUBECONFIG=${KUBECONFIG:-${KUBE_DIR:-/opt/assisted-installer-deepdive/kube}/config-hub-cluster}   # the hub, also in a shell without it
oc whoami >/dev/null

# Repository and branch are set before the Applications are created: with automated sync, Argo CD
# would otherwise start syncing main right away.
oc kustomize deployment/ \
  | sed -e "s|repoURL: https://github.com/latouchek/assisted-installer-deepdive.git|repoURL: $REPO|" \
        -e "s|targetRevision: main|targetRevision: $REV|" \
        -e "s|  revision: main|  revision: $REV|" \
        -e "s|path: ztp/siteconfig$|path: $SITECONFIG_PATH|" \
        -e "s|path: ztp/policies$|path: $POLICIES_PATH|" \
  | oc apply -f - >/dev/null
echo "Argo CD follows $REPO, branch $REV:"
oc -n openshift-gitops get applications.argoproj.io clusters policies \
  -o custom-columns=APP:.metadata.name,PATH:.spec.source.path,REVISION:.spec.source.targetRevision,SYNC:.status.sync.status,HEALTH:.status.health.status
