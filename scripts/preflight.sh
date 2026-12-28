#!/usr/bin/env bash
# Checks the host before a deployment. Exit code = number of KO.
# Usage: scripts/preflight.sh <sno|sno-ai|compact|compact-ai>
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
TOPO=${1:-}
[ -n "$TOPO" ] || { sed -n '2,3p' "$0"; exit 2; }
load_config "$TOPO"

KO=0
ok()   { echo "OK   $*"; }
ko()   { echo "KO   $*"; KO=$((KO + 1)); }
note() { echo "WARN $*"; }

# Tools and secrets
for c in podman terraform virsh curl jq oc openssl python3 dig coreos-installer; do
  command -v $c >/dev/null && ok "command $c" || ko "command $c missing"
done
[ -n "$PY3" ] && ok "python3 with PyYAML: $PY3" || ko "no python3 with PyYAML (dnf install python3-pyyaml, or PYTHON=/path/to/python3)"
[ -s "$PULL_SECRET_FILE" ] && ok "pull secret $PULL_SECRET_FILE" || ko "pull secret missing: $PULL_SECRET_FILE"
# One key only: the cluster keeps the file as one string, and on a hub the cluster-baremetal-operator puts
# it on the kernel command line of the Ironic ramdisk (sshkey="..."): a second line makes metal3-ironic
# crash at startup ("Kernel command line did not parse"), and no BareMetalHost is ever provisioned.
if [ ! -s "$SSH_PUB_KEY_FILE" ]; then
  ko "SSH public key missing: $SSH_PUB_KEY_FILE"
elif [ "$(grep -c '^ssh-' "$SSH_PUB_KEY_FILE")" -gt 1 ]; then
  ko "SSH key file $SSH_PUB_KEY_FILE holds several keys: keep one (metal3 of a hub fails otherwise)"
else
  ok "SSH key $SSH_PUB_KEY_FILE"
fi

# libvirt
for net in ${LIBVIRT_NETWORKS:-$LAB_NETWORK}; do
  virsh -c "$LIBVIRT_URI" net-info "$net" 2>/dev/null | grep -q 'Active:.*yes' \
    && ok "libvirt network $net active" || ko "libvirt network $net not active (terraform/network, docs/00-lab-setup.md)"
done
# osp-trunk-network is an Open vSwitch bridge: the bridge must exist on the host
if [[ " ${LIBVIRT_NETWORKS:-} " == *" osp-trunk-network "* ]]; then
  ovs-vsctl br-exists ovsbr0 2>/dev/null && ok "Open vSwitch bridge ovsbr0" || ko "Open vSwitch bridge ovsbr0 missing (terraform/network/setup-ovs.sh)"
fi
virsh -c "$LIBVIRT_URI" pool-info "$LIBVIRT_POOL" 2>/dev/null | grep -q 'State:.*running' \
  && ok "libvirt pool $LIBVIRT_POOL running" || ko "libvirt pool $LIBVIRT_POOL not running (terraform/network)"

# DNS, as the nodes see it (host dnsmasq, config/dnsmasq-ocp.conf)
FQDN=$CLUSTER_NAME.$BASE_DOMAIN
API_IP=${API_VIP:-${NODE_IPS[0]}}
APPS_IP=${INGRESS_VIP:-${NODE_IPS[0]}}
check_dns() {
  local name=$1 want=$2 got
  got=$(dig +short +time=2 +tries=1 @"$DNS_SERVER" "$name" | tail -1)
  [ "$got" = "$want" ] && ok "DNS $name -> $got" || ko "DNS $name -> '${got:-nothing}' (expected $want, see config/dnsmasq-ocp.conf)"
}
check_dns "api.$FQDN" "$API_IP"
check_dns "api-int.$FQDN" "$API_IP"
check_dns "test.apps.$FQDN" "$APPS_IP"
for i in "${!NODE_NAMES[@]}"; do check_dns "${NODE_NAMES[$i]}.$FQDN" "${NODE_IPS[$i]}"; done

# NTP served by the host (the cluster declares additional_ntp_source=$NTP_SOURCE)
NET=${MACHINE_CIDR%/*}; NET=${NET%.*}
if ss -lun | grep -q ':123 ' && grep -qE "^allow +${NET//./\\.}\.0/" /etc/chrony.conf; then
  ok "chronyd serves NTP to $MACHINE_CIDR"
else
  ko "chronyd does not serve NTP to $MACHINE_CIDR (config/chrony-lab.conf)"
fi

# IPs must be free, unless our own VMs already exist
for ip in "${NODE_IPS[@]}" ${API_VIP:-} ${INGRESS_VIP:-}; do
  ping -c1 -W1 "$ip" >/dev/null 2>&1 && note "$ip answers ping (already used?)" || ok "$ip free"
done

if [ -n "${VM_SCRIPT:-}" ]; then      # one node per host: memory, disk, card, network, VMs of each of them
  "$VM_SCRIPT" check; KO=$((KO + $?))
else
# Host resources
NEED=${HOST_RAM_GIB:-72}
avail=$(free -g | awk '/^Mem:/{print $7}')
[ "${avail:-0}" -ge "$NEED" ] && ok "available RAM ${avail} GiB (needs ~$NEED)" || note "available RAM ${avail} GiB, the VMs need ~$NEED GiB (HOST_RAM_GIB, terraform variables)"
# Thin qcow2 disks grow with the cluster (images, etcd, Ceph data): a full pool pauses the VMs, and
# with the default pool (/var/lib/libvirt/images) it fills the host root file system.
pool_free=$(virsh -c "$LIBVIRT_URI" pool-info "$LIBVIRT_POOL" --bytes 2>/dev/null | awk '/^Available:/{printf "%d", $2 / 1073741824}')
[ "${pool_free:-0}" -ge "${POOL_MIN_FREE_GIB:-150}" ] && ok "pool $LIBVIRT_POOL: ${pool_free} GiB free (needs ~${POOL_MIN_FREE_GIB:-150})" \
  || ko "pool $LIBVIRT_POOL: ${pool_free:-?} GiB free, needs ~${POOL_MIN_FREE_GIB:-150} GiB (free space, or LIBVIRT_POOL=<pool on another disk>, docs/00-lab-setup.md)"

fi

# PCI passthrough (docs/16-gpu-passthrough.md): every device bound to vfio-pci, its whole IOMMU group given
for dev in ${PCI_PASSTHROUGH:-}; do
  if [ ! -e "/sys/bus/pci/devices/$dev" ]; then ko "PCI passthrough: no device $dev (lspci -D)"; continue; fi
  drv=$(basename "$(readlink "/sys/bus/pci/devices/$dev/driver" 2>/dev/null)" 2>/dev/null)
  [ "$drv" = vfio-pci ] && ok "PCI passthrough: $dev bound to vfio-pci" \
    || ko "PCI passthrough: $dev bound to '${drv:-none}', not vfio-pci (scripts/host-pci-passthrough.sh setup)"
  for g in /sys/bus/pci/devices/$dev/iommu_group/devices/*; do
    [[ " $PCI_PASSTHROUGH " == *" $(basename "$g") "* ]] \
      || ko "PCI passthrough: $(basename "$g") is in the IOMMU group of $dev but not in PCI_PASSTHROUGH"
  done
done

# Assisted Installer
if ai_ready; then
  ok "assisted-service /ready"
  [ "$(curl -s -m5 -o /dev/null -w '%{http_code}' "$IMAGE_SERVICE_URL/health")" = 200 ] \
    && ok "image-service /health" || ko "image-service not ready (podman logs assisted-installer-image-service)"
  # Rule of the lab: latest Assisted Installer, latest releases of 4.22 and later and of 5.x
  if [ -z "${MIRROR_RESOURCES_DIR:-}" ] && [[ "$TOPO" != *okd* ]]; then
    rc=0; if [ "${AI_HOST:-$LAB_HOST_IP}" = "$LAB_HOST_IP" ]; then r=$(set -o pipefail; "$REPO_DIR/scripts/ai-pod.sh" check 2>/dev/null | tail -1) || rc=$?
    else r=$(ssh -n -o BatchMode=yes "root@$AI_HOST" 'set -o pipefail; /opt/assisted-installer-deepdive/scripts/ai-pod.sh check 2>/dev/null | tail -1') || rc=$?; fi
    case $rc in 0) ok "Assisted Installer $r" ;; 1) ko "Assisted Installer $r (scripts/ai-pod.sh up)" ;; *) echo "WARN  Assisted Installer: ${r:-not compared}" ;; esac
  fi
  echo "     versions: $(curl -s "$API/openshift-versions" | jq -r 'to_entries | map(.key + (if .value.default then "*" else "" end)) | join(" ")')"
  [ -z "$(cluster_id_by_name "$CLUSTER_NAME")" ] && ok "no cluster named $CLUSTER_NAME" \
    || ko "a cluster named $CLUSTER_NAME already exists (scripts/destroy-cluster.sh $TOPO)"
else
  ko "assisted-service not reachable at $AI_URL (scripts/ai-pod.sh up)"
fi

# VMs
[ -n "${VM_SCRIPT:-}" ] || for n in "${NODE_NAMES[@]}"; do
  virsh -c "$LIBVIRT_URI" dominfo "$n" >/dev/null 2>&1 && ko "VM $n already exists (scripts/destroy-cluster.sh $TOPO)" || ok "no VM $n"
done

echo "---- $KO KO"
exit $KO
