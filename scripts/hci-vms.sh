#!/usr/bin/env bash
# The VMs of hci-cluster, one per host (config/hci-cluster.env), from the control host through ssh and terraform/hci (a workspace per node).
#
# Usage: scripts/hci-vms.sh check     read only: memory, disk, card and network of each host, former VMs still there. Exit code = KO
#        scripts/hci-vms.sh create    copies the discovery ISO to each host, creates and starts the VMs
#        scripts/hci-vms.sh start-at-boot   the VMs start with their host (with a card: gpu-vm-start, else libvirt)
#        scripts/hci-vms.sh card <0|1|2>           read only: the card of that host, and what is missing for its node to get it (a card was changed)
#        scripts/hci-vms.sh card <0|1|2> --apply   reserves it for the VM. Then: stop of the node, reboot of the host (ask), and the same command to check
#        scripts/hci-vms.sh node <0|1|2>           the plan of terraform for that VM only (host installed again: docs/21). Exit code 1 = something to do
#        scripts/hci-vms.sh node <0|1|2> --apply   does it. The disks must be there already: a plan that creates, replaces or deletes one is refused
#        scripts/hci-vms.sh restore <0|1|2> <folder>   puts back the 2 disks of a VM from a backup made here (qcow2 and SHA256SUMS). Never over a disk that is there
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
  TF_WORKSPACE=$n terraform -chdir="$TF_DIR" "$what" $([ "$what" = plan ] || echo -auto-approve) ${TF_OUT:+-out=$TF_OUT} -input=false -no-color \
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
  card)
    i=${2:-}; [[ $i =~ ^[012]$ ]] || die "which node: 0, 1 or 2"; h=${hosts[$i]} n=${NODE_NAMES[$i]}; E=/opt/assisted-installer-deepdive/config/local.env
    facts=$(if local_host "$h"; then python3 "$REPO_DIR/scripts/host-facts.py"; else ssh -o BatchMode=yes -o ConnectTimeout=8 "root@$h" 'timeout 90 python3 -' < "$REPO_DIR/scripts/host-facts.py"; fi) || die "$h cannot be read"
    # a card that can be plugged: not a part of the processor. Every function of it goes to the VM
    card=$(jq -c '[.gpus[] | select((.root_bus | not) and (.vendor == "10de" or .vendor == "1002"))]' <<<"$facts")
    [ "$(jq length <<<"$card")" != 0 ] || { [ -z "$(on "$h" "sed -nE 's/^DEVS=\"(.*)\"/\1/p' /usr/local/sbin/gpu-vm-start.sh 2>/dev/null")" ] && { ok "no card in $h, none expected"; exit 0; }; ko "no card seen in $h, one is expected: power of the dock, cable, then a full stop of the host"; exit 1; }
    [ "$(jq length <<<"$card")" = 1 ] || die "$(jq length <<<"$card") cards that can go to a VM on $h, 1 expected: $(jq -r '[.[].name] | join(", ")' <<<"$card")"
    card=$(jq -c '.[0]' <<<"$card"); devs=$(jq -r '.functions | join(" ")' <<<"$card"); echo "$n on $h: $(jq -r '"\(.name) [\(.vendor):\(.device)]"' <<<"$card"), $devs"
    [ "$(jq .alone <<<"$card")" = true ] || die "its IOMMU group holds other devices: $(jq -r '.group | join(" ")' <<<"$card"). It cannot go to a VM alone"
    now=$(cards "$h"); vm=$(jq -r --arg n "$n" '.libvirt.vms[$n].pci // [] | sort | join(" ")' <<<"$facts"); want=$(on "$h" "sed -nE 's/^DEVS=\"(.*)\"/\1/p' /usr/local/sbin/gpu-vm-start.sh")
    [ "$want" = "$devs" ] && ok "boot settings are for this card" || ko "boot settings are for '${want:-no card}': --apply"
    [ "$now" = "$devs" ] && ok "reserved for a VM (vfio-pci)" || ko "driver '$(jq -r .driver <<<"$card")': the host still has it. After --apply: stop of the node, then a reboot of the host"
    [ "$vm" = "$devs" ] && ok "$n has it" || ko "$n has '${vm:-no card}': comes with the start of the VM once the card is reserved"
    [ $KO = 0 ] && { echo "NEXT the operator: scripts/hci-day2.sh gpu"; exit 0; }
    [ "${3:-}" = --apply ] || exit 1
    [ "$want" != "$devs" ] || { log "settings already written: stop $n, reboot $h"; exit 1; }
    # the scripts of this repository, not those of the clone of the host, which can be older
    on "$h" "set -e; cp -p $E $E.bak-\$(date +%F-%H%M%S); sed -i -E '/^PCI_PASSTHROUGH(_VM)?=/d' $E; printf 'PCI_PASSTHROUGH=\"%s\"\nPCI_PASSTHROUGH_VM=\"%s\"\n' '$devs' '$n' >> $E; rm -rf /run/lab-card; mkdir -p /run/lab-card/scripts /run/lab-card/config; cp $E /run/lab-card/config/" || die "local.env of $h"
    tar -C "$REPO_DIR" -c scripts/lib scripts/host-pci-passthrough.sh | ssh -o BatchMode=yes "root@$h" 'tar -C /run/lab-card -x --no-same-owner' || die "copy of the scripts"
    on "$h" "/run/lab-card/scripts/host-pci-passthrough.sh setup" || die "not reserved: do not reboot $h"
    log "written. NEXT (ask): stop $n cleanly, reboot $h, then: scripts/hci-vms.sh card $i"; exit 1 ;;
  node)
    i=${2:-}; [[ $i =~ ^[012]$ ]] || die "which node: 0, 1 or 2"; h=${hosts[$i]} n=${NODE_NAMES[$i]}; tf_init
    iso=$(pool_path "$h")/$(basename "$ISO_PATH")
    if ! on "$h" "test -s '$iso'"; then [ "${3:-}" = --apply ] || log "the ISO of the VM is missing on $h: --apply copies it"; fi
    P=$(mktemp); trap 'rm -f "$P"' EXIT
    TF_OUT=$P tf "$i" plan > "$P.txt" || { tail -20 "$P.txt"; rm -f "$P.txt"; die "terraform plan failed for $n"; }
    js=$(terraform -chdir="$TF_DIR" show -json "$P"); grep -E '^  *[#~+-]|^Plan|No changes' "$P.txt" | cut -c1-160; rm -f "$P.txt"
    bad=$(jq -r '[.resource_changes[] | select(.type == "libvirt_volume" and .change.actions != ["no-op"] and .change.actions != ["read"]) | "\(.address): \(.change.actions | join("+"))"] | join(", ")' <<<"$js")
    [ -z "$bad" ] || die "terraform would touch a disk of $n, refused: $bad"
    ok "the disks of $n stay as they are"
    todo=$(jq '[.resource_changes[] | select(.change.actions != ["no-op"])] | length' <<<"$js"); [ "$todo" != 0 ] || { ok "$n is what terraform says"; exit 0; }
    [ "${3:-}" = --apply ] || exit 1
    [ "$(on "$h" virsh domstate "$n" 2>/dev/null | head -1)" != running ] || die "$n runs: stop it cleanly first (virsh shutdown), then the same command"
    on "$h" "test -s '$iso'" || { [ -s "$ISO_PATH" ] || die "no $ISO_PATH here"; scp -q -o BatchMode=yes "$ISO_PATH" "root@$h:$iso" || die "ISO not copied"; }
    TF_WORKSPACE=$n terraform -chdir="$TF_DIR" apply -input=false -no-color "$P" | tail -4; [ "${PIPESTATUS[0]}" = 0 ] || die "terraform apply failed for $n"
    ok "$n is made by terraform" ;;
  restore)
    i=${2:-} B=${3:-}; [[ $i =~ ^[012]$ ]] && [ -s "$B/SHA256SUMS" ] || die "restore <0|1|2> <folder with SHA256SUMS>"; h=${hosts[$i]} n=${NODE_NAMES[$i]}; d=$(pool_path "$h"); [ -n "$d" ] || die "no pool on $h"
    ! local_host "$h" || die "$h is this host: copy them by hand"
    for f in "$n-os.qcow2" "$n-data.qcow2"; do
      on "$h" "test ! -e '$d/$f'" || { ok "$f is there: not touched"; continue; }     # a node that ran since the backup is newer than it
      want=$(awk -v f="$f" '$2 == f {print $1}' "$B/SHA256SUMS"); [ -n "$want" ] || die "$f is not in $B/SHA256SUMS"
      log "$f: copy"; rsync --sparse --whole-file -e "ssh -o BatchMode=yes" "$B/$f" "root@$h:$d/.$f.part" || die "$f not copied"
      [ "$(on "$h" "sync '$d/.$f.part'; sha256sum '$d/.$f.part'" | cut -c1-64)" = "$want" ] || die "$f: another checksum on $h"
      on "$h" "chmod 600 '$d/.$f.part' && mv -n '$d/.$f.part' '$d/$f'" && ok "$f, checksum identical"; done
    on "$h" "virsh pool-refresh $LIBVIRT_POOL" >/dev/null; echo "NEXT scripts/hci-vms.sh node $i" ;;
  status) for i in "${!hosts[@]}"; do echo "${NODE_NAMES[$i]} on ${hosts[$i]}: $(virsh -c "$(uri "${hosts[$i]}")" domstate "${NODE_NAMES[$i]}" 2>/dev/null | head -1 | grep . || echo 'no VM')"; done ;;
  destroy)
    tf_init
    for i in "${!hosts[@]}"; do h=${hosts[$i]}; log "destroy ${NODE_NAMES[$i]} on $h"; tf "$i" destroy | tail -1; [ "${PIPESTATUS[0]}" = 0 ] || ko "terraform destroy failed for ${NODE_NAMES[$i]}"
      local_host "$h" || on "$h" "rm -f '$(pool_path "$h")/$(basename "$ISO_PATH")'"; done; exit $KO ;;
  plan) tf_init; for i in "${!hosts[@]}"; do echo "== ${NODE_NAMES[$i]} on ${hosts[$i]}"; tf "$i" plan | grep -E '^Plan|Error|hostdev|will be created|memory +=|vcpu +=| autostart|libvirt_uri|file +=' ; done ;;
  *) sed -n '4,14p' "$0"; exit 2 ;;
esac
