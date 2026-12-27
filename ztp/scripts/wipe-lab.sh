#!/usr/bin/env bash
# Wipes the clusters of the lab: the spoke VMs of this host, then the hub, to start again from nothing.
#   1. each spoke: terraform destroy of its workspace (lab/terraform/spoke), the ISO sushy-tools copied when the
#      hub inserted it, kube/config-<spoke> and credentials/pwd-<spoke> (scripts/spoke-credentials.sh --remove);
#   2. the hub: scripts/destroy-cluster.sh sno-hub of the assisted-installer-deepdive repository, on the hub host
#      (ssh) or here; the local copies of its kubeconfig and password.
# Kept: the Assisted Installer pod, the mirror registry, Gitea, the image server, the network (bridge, air-gap
# boundary), DNS records and sushy-tools: a new hub and new spokes can be deployed right after.
#
# Usage: scripts/wipe-lab.sh [-y|--yes] [-n|--dry-run] [--spokes "spoke03 ..."] [--keep-hub] [--keep-spokes]
# Variables: HUB_HOST (default: the one of scripts/lab-hosts.py; "local" if the hub runs on this host), HUB_REPO (the deepdive
# repository on the hub host, default /opt/assisted-installer-deepdive), CREDS_DIR (default the same path here).
#
# A spoke wiped while the hub keeps its ClusterInstance (--keep-hub) is installed again by ZTP as soon as its VM
# exists again: remove it from siteconfig/ first if it should stay away (README part 9, step 11).
set -euo pipefail
cd "$(dirname "$0")/.."
log() { printf '%s %s\n' "$(date +%T)" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

. ../scripts/lib/hosts.sh
HUB_REPO=${HUB_REPO:-/opt/assisted-installer-deepdive}
CREDS_DIR=${CREDS_DIR:-/opt/assisted-installer-deepdive}
TF=${TF_DIR:-lab/terraform/spoke}      # the state is in the main checkout: TF_DIR from a worktree
SPOKES=""; YES=0; DRY=0; HUB=1; SPOKE=1
while [ $# -gt 0 ]; do
  case "$1" in
    -y|--yes) YES=1 ;;
    -n|--dry-run) DRY=1 ;;
    --spokes) SPOKES=$2; shift ;;
    --keep-hub) HUB=0 ;;
    --keep-spokes) SPOKE=0 ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) die "unknown argument $1 (scripts/wipe-lab.sh -h)" ;;
  esac
  shift
done
run() { if [ $DRY = 1 ]; then echo "  [dry-run] $*"; else "$@"; fi; }
on_hub() { if [ "$HUB_HOST" = local ] || [ "$HUB_HOST" = "${CONTROL_HOST:-}" ]; then bash -c "$1"; else ssh -o BatchMode=yes "root@$HUB_HOST" "$1" </dev/null; fi; }

# Workspace of a spoke: spoke01 is the default workspace, the others have their own and a .tfvars file
workspace() { [ "$1" = spoke01 ] && echo default || echo "$1"; }
tfvars() { [ -f "$TF/$1.tfvars" ] && echo "-var-file=$1.tfvars"; }

# The libvirt of the host of the VM: spoke04 is on another host (libvirt_uri of its .tfvars)
uri() { local u; u=$(sed -nE 's/^libvirt_uri *= *"([^"]+)".*/\1/p' "$TF/$1.tfvars" 2>/dev/null); echo "${u:-qemu:///system}"; }

#### Inventory ####
if [ $SPOKE = 1 ] && [ -z "$SPOKES" ]; then
  # Every workspace with resources (the current workspace is selected again afterwards)
  current=$(terraform -chdir="$TF" workspace show 2>/dev/null || echo default)
  for ws in $(terraform -chdir="$TF" workspace list 2>/dev/null | tr -d '* '); do
    [ -n "$(terraform -chdir="$TF" workspace select "$ws" >/dev/null 2>&1 && terraform -chdir="$TF" state list 2>/dev/null)" ] || continue
    [ "$ws" = default ] && SPOKES="$SPOKES spoke01" || SPOKES="$SPOKES $ws"
  done
  terraform -chdir="$TF" workspace select "$current" >/dev/null 2>&1 || true
fi
echo "=== Wiping the lab ==="
if [ $SPOKE = 1 ]; then
  for s in $SPOKES; do
    uuid=$(virsh -c "$(uri "$s")" domuuid "$s-node0" 2>/dev/null || true)
    echo "spoke $s: VM $s-node0 ${uuid:+(uuid $uuid)} $(virsh -c "$(uri "$s")" domstate "$s-node0" 2>/dev/null || echo '(no VM)'), workspace $(workspace "$s"), libvirt $(uri "$s")"
  done
  [ -n "$SPOKES" ] || echo "spokes: none (no terraform workspace with resources in $TF)"
fi
if [ $HUB = 1 ]; then
  echo "hub: on $HUB_HOST, $(on_hub "virsh -c qemu:///system domstate sno-hub 2>/dev/null || echo '(no VM)'") (VM sno-hub), $HUB_REPO/scripts/destroy-cluster.sh sno-hub"
fi
echo "kept: Assisted Installer pod, mirror registry, Gitea, image server, network, DNS, sushy-tools"
if [ $DRY = 0 ] && [ $YES = 0 ]; then
  read -r -p "Wipe? [y/N] " a; [ "$a" = y ] || [ "$a" = Y ] || { echo "Nothing done."; exit 0; }
fi

#### 1. Spokes ####
for s in $SPOKES; do
  [ $SPOKE = 1 ] || break
  log "spoke $s"
  uuid=$(virsh -c "$(uri "$s")" domuuid "$s-node0" 2>/dev/null || true)
  terraform -chdir="$TF" workspace select "$(workspace "$s")" >/dev/null
  # shellcheck disable=SC2046
  run terraform -chdir="$TF" destroy -auto-approve -input=false -no-color $(tfvars "$s") | tail -1
  # The ISO sushy-tools copied into the default pool when the hub inserted it: boot-<node>-iso-<VM uuid>.img
  if [ -n "$uuid" ]; then
    for v in $(virsh -c "$(uri "$s")" vol-list default 2>/dev/null | awk -v u="$uuid" '$1 ~ "^boot-" && $1 ~ u {print $1}'); do
      if [ $DRY = 1 ]; then run virsh -c "$(uri "$s")" vol-delete --pool default "$v"
      else virsh -c "$(uri "$s")" vol-delete --pool default "$v" >/dev/null && log "  removed ISO $v"; fi
    done
  fi
  run env CREDS_DIR="$CREDS_DIR" scripts/spoke-credentials.sh "$s" --remove
done

#### 2. Hub ####
if [ $HUB = 1 ]; then
  log "hub on $HUB_HOST"
  if [ $DRY = 1 ]; then
    on_hub "cd $HUB_REPO && scripts/destroy-cluster.sh sno-hub --dry-run" | sed 's/^/  /'
  else
    on_hub "cd $HUB_REPO && scripts/destroy-cluster.sh sno-hub -y" | tail -4
  fi
  # Copies of the hub credentials on this host (the spokes host keeps them for oc and the ZTP scripts)
  if [ "$HUB_HOST" != local ]; then
    for f in "$CREDS_DIR/kube/config-hub-cluster" "$CREDS_DIR/credentials/pwd-hub-cluster"; do
      [ -e "$f" ] || continue
      if [ $DRY = 1 ]; then run rm -f "$f"; else rm -f "$f" && log "  removed $f"; fi
    done
  fi
fi
log "Done. Next: deploy the hub (scripts/deploy-sno-hub.sh on $HUB_HOST), scripts/prepare-hub.sh, then the spokes:"
log "  terraform -chdir=$TF apply (workspace and .tfvars of the spoke), lab/setup-sushy.sh for the new VM UUID."
