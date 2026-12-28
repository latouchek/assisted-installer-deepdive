#!/usr/bin/env bash
# Destroys a cluster deployed by deploy-cluster.sh:
#   1. VM(s) and disks                  (terraform destroy in TF_DIR)
#   2. cluster and infra-env            (DELETE /v2/clusters/{id}, DELETE /v2/infra-envs/{id})
#   3. discovery ISO, kubeconfig, kubeadmin password
# The Assisted Installer pod is left running.
#
# Usage: scripts/destroy-cluster.sh <sno|sno-ai|compact|compact-ai> [-y|--yes] [-n|--dry-run]
# compact and compact-ai are the same VMs and cluster name: either one destroys it.
set -o pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"

TOPO=""; YES=0; DRY=0
for a in "$@"; do
  case "$a" in
    -y|--yes) YES=1 ;;
    -n|--dry-run) DRY=1 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    -*) die "unknown option $a" ;;
    *) TOPO=$a ;;
  esac
done
[ -n "$TOPO" ] || { sed -n '2,10p' "$0"; exit 2; }
load_config "$TOPO"

run() { if [ $DRY = 1 ]; then echo "  [dry-run] $*"; else "$@"; fi; }

# Inventory
AI_UP=0; ai_ready && AI_UP=1
# A stopped Assisted Installer still holds the cluster: left there, it blocks the next deployment (preflight.sh)
AI_POD=0; podman pod exists assisted-installer 2>/dev/null && AI_POD=1
if [ $AI_UP = 0 ] && [ $AI_POD = 1 ] && [ $DRY = 0 ]; then
  echo ">> starting the Assisted Installer, to remove the cluster from it"
  podman pod start assisted-installer >/dev/null 2>&1
  for _ in $(seq 30); do ai_ready && { AI_UP=1; break; }; sleep 3; done
fi
if [ $AI_UP = 1 ]; then
  CLUSTER_IDS=$(curl -s "$API/clusters" | jq -r --arg n "$CLUSTER_NAME" '.[] | select(.name == $n) | .id')
  INFRAENV_IDS=$(curl -s "$API/infra-envs" | jq -r --arg n "${CLUSTER_NAME}_infra-env" '.[] | select(.name == $n) | .id')
fi
if [ -n "${VM_SCRIPT:-}" ]; then TF_RES=$("$VM_SCRIPT" status); else TF_RES=$(terraform -chdir="$TF_DIR" state list 2>/dev/null); fi
FILES=()
for f in "$ISO_PATH" "$KUBE_DIR/config-$CLUSTER_NAME" "$CREDS_DIR/pwd-$CLUSTER_NAME"; do [ -e "$f" ] && FILES+=("$f"); done

echo "=== Destroying cluster '$CLUSTER_NAME' ($TOPO) ==="
echo "Terraform ($TF_DIR):"; echo "${TF_RES:-(no resource)}" | sed 's/^/  /'
if [ $AI_UP = 1 ]; then
  echo "Assisted Installer: clusters=[${CLUSTER_IDS//$'\n'/ }] infra-envs=[${INFRAENV_IDS//$'\n'/ }]"
elif [ $AI_POD = 1 ] && [ $DRY = 1 ]; then
  echo "Assisted Installer: stopped, it will be started to remove the cluster from it"
elif [ $AI_POD = 1 ]; then
  echo "Assisted Installer: does not answer ($AI_URL), the cluster stays in it"
else
  echo "Assisted Installer: no pod on this host, nothing to remove from it"
fi
for f in "${FILES[@]}"; do echo "File: $f"; done
echo

if [ $DRY = 0 ] && [ $YES = 0 ]; then
  read -r -p "Confirm destruction? [y/N] " r
  [[ "$r" =~ ^[yY]$ ]] || { echo "Cancelled."; exit 1; }
fi

if [ -n "${VM_SCRIPT:-}" ]; then
  echo ">> VMs on their hosts"; run "$VM_SCRIPT" destroy || { echo "KO: a VM was not destroyed, see above"; exit 1; }
elif [ -n "$TF_RES" ]; then
  echo ">> terraform destroy"
  run terraform -chdir="$TF_DIR" destroy -auto-approve -no-color -var "iso_path=$ISO_PATH" -var "pool=$LIBVIRT_POOL" ${TF_VAR_FILE:+-var-file="$TF_VAR_FILE"} | tail -1
fi

# Delete the cluster first: it releases its hosts, then the infra-env can go
if [ $AI_UP = 1 ]; then
  for id in $CLUSTER_IDS; do
    # A cluster being installed cannot be deleted (409): cancel the installation first
    case "$(curl -s "$API/clusters/$id" | jq -r .status)" in
      preparing-for-installation|installing|installing-pending-user-action|finalizing)
        echo ">> cancel installation of $id"
        run curl -sSf -X POST "$API/clusters/$id/actions/cancel" -o /dev/null || warn "cluster $id not cancelled" ;;
    esac
    echo ">> DELETE cluster $id"
    run curl -sSf -X DELETE "$API/clusters/$id" || warn "cluster $id not deleted"
  done
  for id in $INFRAENV_IDS; do
    echo ">> DELETE infra-env $id"
    run curl -sSf -X DELETE "$API/infra-envs/$id" || warn "infra-env $id not deleted"
  done
fi

if [ ${#FILES[@]} -gt 0 ]; then
  echo ">> removing files"
  run rm -f "${FILES[@]}"
fi
# Otherwise the pool keeps listing the deleted ISO
run virsh -c "$LIBVIRT_URI" pool-refresh "$LIBVIRT_POOL" >/dev/null 2>&1

if [ $DRY = 0 ]; then
  for n in "${NODE_NAMES[@]}"; do
    virsh -c "$LIBVIRT_URI" dominfo "$n" >/dev/null 2>&1 && warn "domain $n still exists" || echo "OK: VM $n removed"
  done
  [ $AI_UP = 1 ] && echo "OK: clusters left in the Assisted Installer: $(curl -s "$API/clusters" | jq length)"
fi
if [ $DRY = 0 ] && [ $AI_UP = 0 ] && [ $AI_POD = 1 ]; then
  echo "KO: '$CLUSTER_NAME' may still be in the Assisted Installer: scripts/ai-pod.sh up, then this script again"; exit 1
fi
echo "Done."
