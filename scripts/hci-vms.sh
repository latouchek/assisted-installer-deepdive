#!/usr/bin/env bash
# The VMs of hci-cluster, one per host (config/hci-cluster.env), from the control host through ssh and terraform/hci (a workspace per node).
#
# Usage: scripts/hci-vms.sh check     read only: memory, disk, card and network of each host, former VMs still there. Exit code = KO
#        scripts/hci-vms.sh create    copies the discovery ISO to each host, creates and starts the VMs
#        scripts/hci-vms.sh start-at-boot   the VMs start with their host (with a card: gpu-vm-start, else libvirt)
#        scripts/hci-vms.sh status    state of the VMs
#        scripts/hci-vms.sh destroy   the VMs of hci-cluster and their disks, nothing else (asked first: scripts/destroy-cluster.sh hci-cluster)
set -o pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
load_config hci-cluster
CMD=${1:-}; KO=0
ok() { echo "OK   $*"; }; ko() { echo "KO   $*"; KO=$((KO + 1)); }
local_host() { ip -4 -o addr show | grep -qF " $1/"; }
on() { local h=$1; shift; if local_host "$h"; then bash -c "$*" </dev/null; else ssh -n -o BatchMode=yes -o ConnectTimeout=8 "root@$h" "$*"; fi; }
uri() { local_host "$1" && echo qemu:///system || echo "qemu+ssh://root@$1/system"; }
pool_path() { virsh -c "$(uri "$1")" pool-dumpxml "$LIBVIRT_POOL" | sed -nE 's:.*<path>(.*)</path>.*:\1:p'; }
cards() { on "$1" 'ls /sys/bus/pci/drivers/vfio-pci 2>/dev/null | grep -E "^[0-9a-f]{4}:" | sort | xargs'; }     # reserved for a VM, any maker
hosts=() cpus=() mems=(); while read -r h c m; do hosts+=("$h") cpus+=("$c") mems+=("$m"); done <<<"$HCI_NODES"
[ ${#hosts[@]} = ${#NODE_NAMES[@]} ] || die "HCI_NODES: ${#hosts[@]} hosts for ${#NODE_NAMES[@]} nodes"
[ "$(printf '%s\n' "${hosts[@]}" | sort -u | wc -l)" = ${#hosts[@]} ] || die "HCI_NODES: one node per host, a host is there twice: ${hosts[*]}"

tf() {   # tf <node number> <apply|destroy|plan>
  local i=$1 what=$2 h=${hosts[$1]} n=${NODE_NAMES[$1]} pci auto=true; pci=$(cards "$h") || return 1
  [ -z "$pci" ] || auto=false      # gpu-vm-start starts it, with or without its card
  TF_WORKSPACE=$n terraform -chdir="$TF_DIR" "$what" $([ "$what" = plan ] || echo -auto-approve) -input=false -no-color \
    -var libvirt_uri="$(uri "$h")" -var name="$n" -var pool="$LIBVIRT_POOL" -var network="$LAB_NETWORK" \
    -var mac="$(mac_interface_map "$NMSTATE_DIR/$n.yaml" | jq -r '.[0].mac_address')" -var vcpu="${cpus[$i]}" -var memory_mib=$((mems[i] * 1024)) \
    -var os_disk_gib="$HCI_OS_DISK_GIB" -var data_disk_gib="$HCI_DATA_DISK_GIB" -var autostart=$auto \
    -var iso_path="$(pool_path "$h")/$(basename "$ISO_PATH")" -var pci_passthrough="$(jq -Rnc '[inputs | split(" ")[] | select(. != "")]' <<<"$pci")"
}
tf_init() {
  terraform -chdir="$TF_DIR" init -input=false -no-color >/dev/null || die "terraform init failed in $TF_DIR"
  local n l; l=" $(terraform -chdir="$TF_DIR" workspace list | tr -d '*' | xargs) "
  for n in "${NODE_NAMES[@]}"; do [[ $l == *" $n "* ]] || terraform -chdir="$TF_DIR" workspace new "$n" >/dev/null; done
  terraform -chdir="$TF_DIR" workspace select default >/dev/null
}

case $CMD in
  check)
    for i in "${!hosts[@]}"; do
      h=${hosts[$i]} n=${NODE_NAMES[$i]}; u=$(uri "$h"); echo "== $n on $h: ${cpus[$i]} vCPU, ${mems[$i]} GiB"
      r=$(on "$h" 'free -g | awk "/^Mem:/{print \$7, \$2}"; nproc') || { ko "no ssh to root@$h"; continue; }
      read -r free total <<<"$(head -1 <<<"$r")"
      [ "$free" -ge $((mems[i] + 6)) ] && ok "memory: $free GiB available of $total" || ko "memory: $free GiB available, $((mems[i] + 6)) needed (a VM still runs? scripts of the wipe: docs/18)"
      [ "$(tail -1 <<<"$r")" -ge "${cpus[$i]}" ] && ok "$(tail -1 <<<"$r") threads" || ko "only $(tail -1 <<<"$r") threads"
      f=$(virsh -c "$u" pool-info "$LIBVIRT_POOL" --bytes 2>/dev/null | awk '/^Available:/{printf "%d", $2 / 1073741824}')
      [ "${f:-0}" -ge "$POOL_MIN_FREE_GIB" ] && ok "pool $LIBVIRT_POOL: $f GiB free" || ko "pool $LIBVIRT_POOL: ${f:-?} GiB free, $POOL_MIN_FREE_GIB needed"
      [[ $(virsh -c "$u" net-info "$LAB_NETWORK" 2>/dev/null) =~ Active:\ *yes ]] && ok "network $LAB_NETWORK" || ko "network $LAB_NETWORK not active"
      p=$(cards "$h"); echo "     card for the VM: ${p:-none}"
      v=$(virsh -c "$u" list --all --name | grep . | xargs); [ -z "$v" ] && ok "no VM" || { [[ " $v " == *" $n "* ]] && ko "VM $n exists already" || echo "WARN other VMs: $v"; }
    done; echo "---- $KO KO"; exit $KO ;;
  create)
    [ -s "$ISO_PATH" ] || die "no discovery ISO $ISO_PATH (scripts/deploy-cluster.sh hci-cluster makes it)"
    tf_init; pids=()
    for i in "${!hosts[@]}"; do h=${hosts[$i]}; local_host "$h" && continue
      ( d=$(pool_path "$h"); scp -q -o BatchMode=yes "$ISO_PATH" "root@$h:$d/" && virsh -c "$(uri "$h")" pool-refresh "$LIBVIRT_POOL" >/dev/null && log "ISO on $h" ) & pids+=($!); done
    for p in "${pids[@]}"; do wait "$p" || die "the ISO was not copied to every host"; done
    for i in "${!hosts[@]}"; do log "VM ${NODE_NAMES[$i]} on ${hosts[$i]}"; tf "$i" apply | tail -3; [ "${PIPESTATUS[0]}" = 0 ] || die "terraform apply failed for ${NODE_NAMES[$i]}"; done ;;
  start-at-boot)
    for i in "${!hosts[@]}"; do h=${hosts[$i]} n=${NODE_NAMES[$i]}; p=$(cards "$h")
      if [ -z "$p" ]; then virsh -c "$(uri "$h")" autostart "$n" >/dev/null && ok "$n: autostart of libvirt on $h" || ko "$n: no autostart"; continue; fi
      # gpu-vm-start names the VM and the card it was written for: both change here, the boot settings of the host do not
      on "$h" "set -e; f=/usr/local/sbin/gpu-vm-start.sh; e=/opt/assisted-installer-deepdive/config/local.env; test -s \$f; cp -p \$f \$f.bak-\$(date +%F); cp -p \$e \$e.bak-\$(date +%F)
        sed -i -E 's/^VM=.*/VM=$n/; s/^DEVS=.*/DEVS=\"$p\"/' \$f; sed -i -E '/^PCI_PASSTHROUGH(_VM)?=/d' \$e
        printf 'PCI_PASSTHROUGH=\"%s\"\nPCI_PASSTHROUGH_VM=\"%s\"\n' '$p' '$n' >> \$e; bash -n \$f; systemctl enable -q gpu-vm-start.service; virsh autostart --disable $n >/dev/null
        GPU_VM_START_DRY=1 \$f" && ok "$n: gpu-vm-start on $h, card $p" || ko "$n: gpu-vm-start not changed on $h"
    done; exit $KO ;;
  status) for i in "${!hosts[@]}"; do echo "${NODE_NAMES[$i]} on ${hosts[$i]}: $(virsh -c "$(uri "${hosts[$i]}")" domstate "${NODE_NAMES[$i]}" 2>/dev/null | head -1 | grep . || echo 'no VM')"; done ;;
  destroy)
    tf_init
    for i in "${!hosts[@]}"; do h=${hosts[$i]}; log "destroy ${NODE_NAMES[$i]} on $h"; tf "$i" destroy | tail -1; [ "${PIPESTATUS[0]}" = 0 ] || ko "terraform destroy failed for ${NODE_NAMES[$i]}"
      local_host "$h" || on "$h" "rm -f '$(pool_path "$h")/$(basename "$ISO_PATH")'"; done; exit $KO ;;
  plan) tf_init; for i in "${!hosts[@]}"; do echo "== ${NODE_NAMES[$i]} on ${hosts[$i]}"; tf "$i" plan | grep -E '^Plan|Error|hostdev|will be created|memory +=|vcpu +=| autostart|libvirt_uri|file +=' ; done ;;
  *) sed -n '4,9p' "$0"; exit 2 ;;
esac
