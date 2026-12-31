#!/usr/bin/env bash
# Health of the whole lab: the three hosts, network, services, hub, spokes. Read only, a few seconds.
#
# Usage: scripts/lab-health.sh        (on the spokes host, as root)
#   OK    checked and good           WARN  look at it, the lab works without it
#   KO    broken; both: "fix:" says how, [alone] or [ask]
#           INFO  context
# Exit code: number of KO. It never repairs anything.
# Variables: HUB_HOST, SPOKES_HOST, GPU_HOST (host of spoke04): found by scripts/lab-hosts.py; KUBE_DIR (<repo>/kube), VLANS ("20 21 22 23 24 25"),
#            LEASE_MAX (300 s: older heartbeat of a spoke = its state on the hub is stale)
set -uo pipefail
REPO_DIR=$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)
. "$REPO_DIR/scripts/lib/hosts.sh"
KUBE_DIR=${KUBE_DIR:-$REPO_DIR/kube}
# The hub and the spokes were removed on 2026-12-28 for hci-cluster, on the same hosts: without a hub, that cluster is the lab
if [ ! -s "$KUBE_DIR/config-hub-cluster" ] && [ -s "$KUBE_DIR/config-hci-cluster" ]; then
  echo "== The lab is hci-cluster (skill hci-cluster), no hub"
  if m=$("$REPO_DIR/scripts/hci-stop-test.sh" check); then echo "  OK    $m"; echo "== Result: 0 KO"; exit 0; fi
  sed 's/^/  KO    /' <<<"$m"; echo "  fix: scripts/hci-next.sh names the next command"; echo "== Result: $(wc -l <<<"$m") KO"; exit "$(wc -l <<<"$m")"
fi
VLANS=${VLANS:-20 21 22 23 24 25}
LEASE_MAX=${LEASE_MAX:-300}
HUB_KUBECONFIG=$KUBE_DIR/config-hub-cluster
OUT=$(mktemp -d); trap 'rm -rf "$OUT"' EXIT

ok()   { echo "  OK    $*"; }
warn() { echo "  WARN  $*"; }
ko()   { echo "  KO    $*"; }
info() { echo "  INFO  $*"; }
# A failed unit that is not of the lab is only context: the hosts run other things
LAB_UNITS='^(virt|libvirt|openvswitch|ovs|lab-|gpu-|dnsmasq|chronyd|sushy|quay|podman|NetworkManager|sshd|haproxy|registry)'
units() { local u lab="" other=""; for u in $1; do if [[ $u =~ $LAB_UNITS ]]; then lab+=" $u"; else other+=" $u"; fi; done
  [ -z "$lab" ] || warn "failed units of the lab:$lab"; [ -z "$other" ] || info "failed units, not of the lab:$other"; }
# Each KO and WARN ends with what to do, and who decides: [alone] = the agent does it and reports, [ask] = the user first (AGENTS.md).
# One table here, so that no line is left to a guess. First match wins.
advise() {
  local l fix; while IFS= read -r l; do
    fix=""
    case "$l" in
      "  KO "*|"  WARN "*) ;;
      *) echo "$l"; continue ;;
    esac
    case "$l" in
      *setup-ovs.sh*|*host-pci-passthrough*|*16-gpu-passthrough*|*"is the host on?"*) echo "$l [ask]"; continue ;;
      *"; fix: "*) echo "$l [alone]"; continue ;;
      *"min ago"*|*"min only"*|*progressing*|*"GPU Operator"*|*STALE*) fix="wait 5 min, run this again; still there 20 min after the start: references/debug.md [alone]" ;;
      *"policy "*cluster-version*"at its target"*) fix="scripts/apply-policies.sh ${CUR} --yes $(sed -E 's/.*policy ztp-policies\.([^:]*):.*/\1/' <<<"$l") (nothing is updated) [alone]" ;;
      *"policy "*cluster-version*) fix="an update of OpenShift, ~1 h and reboots: references/configuration.md [ask]" ;;
      *"policy "*lab-admin*) fix="scripts/lab-admin.sh [alone]" ;;
      *"policy "*shared-s3-ca*) fix="scripts/shared-s3-ca.sh [alone]" ;;
      *"policy "*) fix="scripts/apply-policies.sh ${CUR} (dry run), then --yes; twice without effect: references/debug.md [alone]" ;;
      *"Application policies"*) fix="the KO of the policies, below: this one follows them [alone]" ;;
      *"pod "*ImagePullBackOff*|*"pod "*ErrImagePull*) fix="scripts/clean-leftover-pods.sh ${CUR}; if it says nothing about this pod: its events, then references/debug.md [alone]" ;;
      *"clusteroperator authentication"*) fix="scripts/spoke-users.sh ${CUR} --check; else references/debug.md [alone]" ;;
      *"no spoke"*|*"no policy"*) fix="scripts/build-next.sh [alone]" ;;
      *"silent for"*|*"API of "*|*"last heartbeat"*) fix="is its VM running (above)? then references/debug.md [alone]" ;;
      *lab-ovs.service*) fix="systemctl enable lab-ovs.service [ask]" ;;
      *Ollama*) fix="ollama stop <model>, if a spoke needs the memory [ask]" ;;
      *) fix="the cause first: events and logs, references/debug.md [alone]" ;;
    esac
    echo "$l; fix: $fix"
  done
}
k()    { local cfg=$1; shift; oc --kubeconfig "$cfg" --request-timeout=8s "$@"; }

boot_info() {   # <seconds since boot>
  [ "$1" -lt 1200 ] && warn "booted $(($1 / 60)) min ago: clusters may still settle, run this again before repairing pods"
}

check_spokes_host() {
  echo "== Spokes host"
  boot_info "$(cut -d. -f1 /proc/uptime)"
  local s v missing="" name state
  # libvirt: virtqemud, or libvirtd, which replaces it (sushy-tools.container pulls it in)
  virt=virtqemud; systemctl is-active -q virtqemud || { systemctl is-active -q libvirtd && virt=libvirtd; }
  for s in $virt openvswitch dnsmasq chronyd sushy-tools; do
    systemctl is-active -q "$s" && ok "service $s" || ko "service $s not active; fix: journalctl -u $s, then systemctl start $s"
  done
  for v in $VLANS; do ip -4 -br addr show dev "vlan$v" 2>/dev/null | grep -q "10\.$v\.0\.1/" || missing+=" vlan$v"; done
  [ -z "$missing" ] && ok "VLAN ports have their address ($VLANS)" \
    || ko "no address on$missing (lost at each reboot); fix: terraform/network/setup-ovs.sh"
  systemctl is-enabled -q lab-ovs.service 2>/dev/null || warn "lab-ovs.service not enabled: the VLAN addresses are lost at the next reboot"
  while read -r name; do
    [ -n "$name" ] || continue
    state=$(virsh domstate "$name" 2>/dev/null | head -1)
    [ "$state" = running ] && ok "VM $name running" || ko "VM $name $state; fix: virsh start $name"
    v=$(ps -o etimes= -p "$(cat "/run/libvirt/qemu/$name.pid" 2>/dev/null || echo 0)" 2>/dev/null | tr -d ' ')
    [ -n "$v" ] && [ "$v" -lt 1200 ] \
      && warn "VM $name started $((v / 60)) min ago: the statuses of its cluster (models, operators) may still be the old ones"
  done < <(virsh list --all --name 2>/dev/null)
  info "memory available: $(free -g | awk '/^Mem/{print $7}') GiB; disk /: $(df --output=pcent / | tail -1 | tr -d ' ') used"
  [ -n "$(curl -s -m 3 http://127.0.0.1:11434/api/ps 2>/dev/null | jq -r '.models[]?.name' 2>/dev/null)" ] \
    && warn "Ollama has a model loaded: memory taken from the spokes"
  units "$(systemctl --failed --no-legend --plain | awk '{print $1}' | xargs)"
}

check_hub_host() {
  echo "== Hub host $HUB_HOST"
  local r
  r=$(timeout 20 ssh -n -o BatchMode=yes -o ConnectTimeout=5 "root@$HUB_HOST" '
    echo "up $(cut -d. -f1 /proc/uptime)"; echo "vm $(virsh domstate sno-hub 2>/dev/null | head -1)"
    echo "failed $(systemctl --failed --no-legend --plain | awk "{print \$1}" | xargs)"
    echo "disk $(df --output=pcent / | tail -1 | tr -d " ")"
    echo "ai $(podman pod inspect assisted-installer --format "{{.State}}" 2>/dev/null)"') \
    || { ko "no ssh to root@$HUB_HOST; fix: is the host on?"; return; }
  get() { sed -n "s/^$1 //p" <<<"$r"; }
  boot_info "$(get up)"
  [ "$(get vm)" = running ] && ok "VM sno-hub running" \
    || ko "VM sno-hub $(get vm); fix: on $HUB_HOST, systemctl status gpu-vm-start, then virsh start sno-hub"
  units "$(get failed)"
  info "disk /: $(get disk) used; Assisted Installer pod: $(get ai) (needed only to deploy the hub or a compact cluster)"
}

check_gpu_host() {   # the host of spoke04 (README part 25)
  [ -n "${GPU_HOST:-}" ] && [ "$GPU_HOST" != "$SPOKES_HOST" ] || return 0
  echo "== GPU host $GPU_HOST"
  local r
  r=$(timeout 20 ssh -n -o BatchMode=yes -o ConnectTimeout=5 "root@$GPU_HOST" '
    echo "up $(cut -d. -f1 /proc/uptime)"; echo "vm $(virsh domstate spoke04-node0 2>/dev/null | head -1)"
    n=0 v=0; for a in $(virsh dumpxml spoke04-node0 2>/dev/null | tr -d "\n" | grep -oE "<hostdev[^>]*type=.pci.*</hostdev>" | grep -oE "<source>[^/]*<address [^/]*/>" | sed -E "s/.*domain=.0x([0-9a-f]+). bus=.0x([0-9a-f]+). slot=.0x([0-9a-f]+). function=.0x([0-9a-f]+).*/\1:\2:\3.\4/"); do
      n=$((n+1)); [ "$(basename "$(readlink "/sys/bus/pci/devices/$a/driver")")" = vfio-pci ] && v=$((v+1)); done; echo "gpu $v/$n"
    echo "sushy $(systemctl is-active sushy-tools)"
    echo "mem $(free -g | awk "/^Mem/{print \$7}")"; echo "disk $(df --output=pcent / | tail -1 | tr -d " ")"') \
    || { ko "no ssh to root@$GPU_HOST; fix: is the host on?"; return; }
  get() { sed -n "s/^$1 //p" <<<"$r"; }
  boot_info "$(get up)"
  [ "$(get vm)" = running ] && ok "VM spoke04-node0 running" \
    || ko "VM spoke04-node0 $(get vm); fix: on $GPU_HOST, systemctl status gpu-vm-start, then virsh start spoke04-node0"
  [[ $(get gpu) =~ ^([1-9][0-9]*)/([0-9]+)$ && ${BASH_REMATCH[1]} = "${BASH_REMATCH[2]}" ]] && ok "GPU of the VM on vfio-pci ($(get gpu) functions)" || ko "GPU not on vfio-pci ($(get gpu)); fix: scripts/host-pci-passthrough.sh status there"
  [ "$(get sushy)" = active ] && ok "BMC emulator sushy-tools" || warn "sushy-tools $(get sushy): needed only to install spoke04"
  info "memory available: $(get mem) GiB (the VM pins 50); disk /: $(get disk) used"
}

check_services() {
  echo "== Lab services"
  local n u c
  while read -r n u; do
    c=$(curl -sk -m 8 -o /dev/null -w '%{http_code}' "$u")
    [ "$c" = 200 ] && ok "$n" || ko "$n: HTTP $c on $u"
  done <<END
mirror-registry https://registry.lab.test:8443/health/instance
image-server http://images.lab.test/healthz
gitea http://git.lab.test:3000
bmc-sushy http://$SPOKES_HOST:8100/redfish/v1/
END
}

check_cluster() {   # <name> <kubeconfig>: what is the same on the hub and on a spoke
  local cfg=$2 r
  r=$(k "$cfg" get nodes --no-headers 2>&1) || { ko "API of $1 not reachable: $(tail -1 <<<"$r" | cut -c1-120)"; return 1; }
  awk '$2!="Ready"{b=1; print "  KO    node "$1" "$2} END{if(!b) print "  OK    "NR" node(s) Ready"}' <<<"$r"
  # just after a boot the API serves the statuses saved before the stop: only a fresh kubelet lease proves they are live
  r=$(k "$cfg" -n kube-node-lease get lease -o json 2>/dev/null) && jq -r '.items[]
    | (now - (.spec.renewTime | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) | floor) as $a
    | if $a > 120 then "  KO    kubelet of \(.metadata.name) silent for \($a)s: every status below is STALE" else empty end' <<<"$r" \
    || ko "node leases not readable"
  r=$(k "$cfg" get nodes -o json 2>/dev/null) && jq -r '.items[] | .metadata.name as $n | .status.conditions[]
    | select(.type=="Ready" and .status=="True") | (now - (.lastTransitionTime | fromdateiso8601) | floor)
    | select(. < 1200) | "  WARN  node \($n) Ready for \(. / 60 | floor) min only: it still settles, run this again"' <<<"$r"
  r=$(k "$cfg" get co --no-headers 2>/dev/null) && [ -n "$r" ] \
    && awk '$3!="True"||$5!="False"{b=1; print "  KO    clusteroperator "$1" available="$3" degraded="$5; next}
            $4!="False"{b=1; print "  WARN  clusteroperator "$1" progressing"}
            END{if(!b) print "  OK    "NR" clusteroperators"}' <<<"$r" || ko "clusteroperators not readable"
  r=$(k "$cfg" get clusterversion version -o jsonpath='{.status.desired.version}' 2>/dev/null); info "OpenShift ${r:-?}"
  # installer-*/revision-pruner-* in Error are leftovers of old revisions
  r=$(k "$cfg" get pods -A --no-headers 2>/dev/null) && [ -n "$r" ] \
    && awk 'NR==FNR{if($2~/^noobaa-core-/&&$3=="2/2") lead=1; next}      # its second pod is a standby, 1/2 for as long as the first leads
            $4=="Completed"||($4=="Error"&&$2~/^(installer|revision-pruner)-/)||(lead&&$2~/^noobaa-core-/&&$4=="Running"){next}
            {split($3,a,"/")} $4!="Running"||a[1]!=a[2]{n++; if(n<=10) print "  WARN  pod "$1"/"$2" "$3" "$4}
            END{if(n>10) print "  WARN  ... "n-10" more pods"; if(!n) print "  OK    pods"}' <(echo "$r") <(echo "$r") || ko "pods not readable"
  r=$(k "$cfg" get pods -A --field-selector=status.phase=Failed --no-headers 2>/dev/null | wc -l)
  [ "$r" = 0 ] || info "$r failed pod(s): scripts/clean-leftover-pods.sh deletes those that are leftovers"
  r=$(k "$cfg" get inferenceservice -A -o json 2>/dev/null) && jq -r '.items[]
    | (.metadata.namespace + "/" + .metadata.name) as $n | (.status.conditions // []) as $c
    | if any($c[]; .type=="Stopped" and .status=="True") then "  INFO  model \($n) stopped"
      elif any($c[]; .type=="Ready" and .status=="True") then "  OK    model \($n)"
      else "  KO    model \($n) not ready: \([$c[] | select(.type=="PredictorReady") | .message][0] // "?" | .[0:140])" end' <<<"$r"
  r=$(k "$cfg" get llminferenceservice -A -o json 2>/dev/null) && jq -r '.items[] | "\(.metadata.namespace)/\(.metadata.name)" as $n
    | if any(.status.conditions[]?; .type=="Ready" and .status=="True") then "  OK    model \($n) (Models-as-a-Service)" else "  KO    model \($n) not ready (Models-as-a-Service)" end' <<<"$r"
  r=$(k "$cfg" get datasciencecluster -o jsonpath='{range .items[*]}{.metadata.name}={.status.phase}{"\n"}{end}' 2>/dev/null)
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    [ "${r#*=}" = Ready ] && ok "DataScienceCluster ${r%%=*}" || ko "DataScienceCluster ${r%%=*}: ${r#*=}"
  done <<<"$r"
  return 0
}

check_hub() {
  echo "== Hub cluster"
  local cfg=$HUB_KUBECONFIG r
  [ -s "$cfg" ] || { ko "no kubeconfig $cfg"; return; }
  check_cluster hub "$cfg" || return
  r=$(k "$cfg" get mch -A -o jsonpath='{.items[0].status.phase}' 2>/dev/null)
  [ "$r" = Running ] && ok "ACM MultiClusterHub Running" || ko "ACM MultiClusterHub ${r:-not found}"
  r=$(k "$cfg" get clusterpolicies.nvidia.com -o jsonpath='{.items[0].status.state}' 2>/dev/null)
  if [ -n "$r" ]; then
    [ "$r" = ready ] && ok "GPU Operator ready" || ko "GPU Operator $r (normal for some minutes after a boot)"
    r=$(k "$cfg" get nodes -o jsonpath='{.items[0].status.allocatable.nvidia\.com/gpu}' 2>/dev/null)
    [ "${r:-0}" -ge 1 ] && ok "GPU allocatable: $r" || ko "no GPU allocatable; fix: docs/16-gpu-passthrough.md (is the dock on?)"
  fi
  r=$(k "$cfg" -n openshift-gitops get applications.argoproj.io -o json 2>/dev/null) && jq -r '
    [.items[] | select(.status.sync.status!="Synced" or .status.health.status!="Healthy")] as $b
    | if ($b|length)==0 then "  OK    \(.items|length) Argo CD Applications Synced, Healthy"
      else $b[] | "  KO    Application \(.metadata.name): \(.status.sync.status), \(.status.health.status)" end' <<<"$r" \
    || ko "Argo CD Applications not readable"
}

check_spokes() {
  local cfg=$HUB_KUBECONFIG names s
  [ -s "$cfg" ] || return
  names=$(k "$cfg" get managedcluster -o json 2>/dev/null | jq -r '.items[].metadata.name | select(. != "local-cluster")') \
    || { echo "== Spokes"; ko "managed clusters not readable on the hub"; return; }
  [ -n "$names" ] || { echo "== Spokes"; info "no spoke"; return; }
  for s in $names; do check_spoke "$s" > "$OUT/6-$s" 2>&1 & done
  wait
}

check_spoke() {
  local s=$1 cfg=$HUB_KUBECONFIG a t v age stale=""
  echo "== Spoke $s"
  a=$(k "$cfg" get managedcluster "$s" -o jsonpath='{.status.conditions[?(@.type=="ManagedClusterConditionAvailable")].status}' 2>/dev/null)
  t=$(k "$cfg" -n "$s" get lease managed-cluster-lease -o jsonpath='{.spec.renewTime}' 2>/dev/null)
  # ACM keeps Available=True for minutes after the spoke stopped: the age of the heartbeat is the truth
  if [ -n "$t" ]; then age=$(($(date +%s) - $(date -d "$t" +%s))); else age=999999; fi
  if [ "$a" = True ] && [ "$age" -le "$LEASE_MAX" ]; then ok "ACM Available, heartbeat ${age}s ago"
  else ko "ACM Available=${a:-?}, last heartbeat ${t:-never}"; stale=1; fi
  if [ -n "$stale" ]; then info "policies and Applications of $s on the hub are STALE: they date from before the loss"
  else
    v=$(k "$KUBE_DIR/config-$s" get clusterversion version -o jsonpath='{.status.desired.version}' 2>/dev/null)
    k "$cfg" -n "$s" get policies.policy.open-cluster-management.io -o json 2>/dev/null | jq -r --arg v "$v" '
      [.items[] | select(.status.compliant!="Compliant")] as $b
      | if (.items|length)==0 then "  WARN  no policy" elif ($b|length)==0 then "  OK    \(.items|length) policies Compliant"
        else $b[] | "  KO    policy \(.metadata.name): \(.status.compliant // "no status")\(if (.metadata.name | test("cluster-version$")) and $v != "" and ([.. | .desiredUpdate?.version? // empty][0] == $v) then ", at its target \($v)" else "" end)" end' || ko "policies not readable"
  fi
  if [ -s "$KUBE_DIR/config-$s" ]; then check_cluster "$s" "$KUBE_DIR/config-$s"
  else warn "no $KUBE_DIR/config-$s: the spoke itself was not checked; fix: scripts/spoke-credentials.sh $s"; fi
}

for c in oc jq curl virsh ssh ip; do command -v $c >/dev/null || { echo "missing command: $c" >&2; exit 99; }; done
date '+Lab health, %F %T %Z'
check_spokes_host > "$OUT/1" 2>&1 &
check_hub_host    > "$OUT/2" 2>&1 &
check_gpu_host    > "$OUT/2b" 2>&1 &
check_services    > "$OUT/3" 2>&1 &
check_hub         > "$OUT/4" 2>&1 &
check_spokes      > "$OUT/5" 2>&1 &
wait
for f in "$OUT"/*; do CUR=${f##*/6-}; [ "$CUR" != "$f" ] || CUR=hub-cluster; advise < "$f" > "$f.out"; mv "$f.out" "$f"; done
cat "$OUT"/*
n=$(cat "$OUT"/* | grep -c '^  KO ')
echo "== Result: $n KO, $(cat "$OUT"/* | grep -c '^  WARN ') WARN"
exit "$n"
