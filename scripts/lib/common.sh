# Shared functions for the scripts of this repo. Source it, do not run it.
# Every API call made here is documented step by step, with the same curl, in docs/.

COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$COMMON_DIR/../.." && pwd)"

log()  { echo "$(date +%T) $*"; }
warn() { echo "$(date +%T) WARNING: $*" >&2; }
die()  { echo "$(date +%T) ERROR: $*" >&2; exit 1; }

# load_config <sno|sno-ai|compact|compact-ai>: config/lab.env + config/<topology>.env
load_config() {
  local topo=$1
  [ -f "$REPO_DIR/config/$topo.env" ] || die "unknown topology '$topo' (config/$topo.env not found)"
  # shellcheck disable=SC1091
  source "$REPO_DIR/config/lab.env"
  # shellcheck disable=SC1090
  source "$REPO_DIR/config/$topo.env"
}

# wait_for <timeout_s> <description> <command...>: retries every 10 s
wait_for() {
  local t=$1 d=$2; shift 2
  log "Waiting: $d (timeout ${t}s)"
  for ((i = 0; i < t; i += 10)); do
    "$@" >/dev/null 2>&1 && { log "OK: $d"; return 0; }
    sleep 10
  done
  return 1
}

# route_host <namespace> <route>: host of a route, waiting up to 3 min for it to be created
route_host() {
  local h i
  for i in $(seq 1 36); do
    h=$(oc get route "$2" -n "$1" -o jsonpath='{.spec.host}' 2>/dev/null)
    [ -n "$h" ] && { echo "$h"; return 0; }
    sleep 5
  done
  echo "(route $1/$2 not found)"
}

ai_ready() { [ "$(curl -s -m5 -o /dev/null -w '%{http_code}' "$AI_URL/ready")" = 200 ]; }

# A python3 that has PyYAML (python3-pyyaml), to read the nmstate files and the ConfigMap. The first python3
# of the PATH is not always the system one: an agent can put its own interpreter first (Hermes does), without
# PyYAML. PYTHON is tried first. Empty if none is found.
find_python() {
  local p
  for p in ${PYTHON:-} python3 /usr/bin/python3 /usr/local/bin/python3; do
    command -v "$p" >/dev/null 2>&1 && "$p" -I -c 'import yaml' 2>/dev/null && { command -v "$p"; return 0; }
  done
  return 1
}
PY3=$(find_python)

# cluster_id_by_name <name>: ID of the cluster with that name (empty if none)
cluster_id_by_name() {
  curl -s "$API/clusters" | jq -r --arg n "$1" '[.[] | select(.name == $n)][0].id // empty'
}

# mac_interface_map <nmstate.yaml>: JSON list [{mac_address, logical_nic_name}] built from the
# interfaces that declare a mac-address. The infra-env needs it to match each nmstate file to a host.
mac_interface_map() {
  [ -n "$PY3" ] || die "no python3 with PyYAML found (dnf install python3-pyyaml, or set PYTHON=/path/to/python3)"
  "$PY3" -I - "$1" <<'PY'
import json, sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
print(json.dumps([{"mac_address": i["mac-address"].lower(), "logical_nic_name": i["name"]}
                  for i in doc.get("interfaces", []) if i.get("mac-address")]))
PY
}

# render_nmstate <nmstate.yaml> <node-ip>: the file, with the lab network of this host. The nmstate files of
# the repo are written for 10.17.3.0/24 (host = 10.17.3.1). Rewritten here: the address of the node
# (- ip: 10.17.3.x) becomes <node-ip>, the default route GATEWAY, the DNS server DNS_SERVER, and any other
# 10.17.3.x <prefix>.x. Other networks (VLANs, 192.168.122.0/24) stay. Unchanged on the reference host.
render_nmstate() {
  sed -E -e "s/^(\s*- ip: )10\.17\.3\.[0-9]+\s*$/\1$2/" \
         -e "s/^(\s*next-hop-address: )10\.17\.3\.1\s*$/\1$GATEWAY/" \
         -e "s/^(\s*- )10\.17\.3\.1\s*$/\1$DNS_SERVER/" \
         -e "s/(^|[^0-9.])10\.17\.3\.([0-9])/\1${LAB_SUBNET_PREFIX}.\2/g" "$1"
}

# node_by_mac <mac>: name of the node whose nmstate file declares this MAC (empty if none)
node_by_mac() {
  local mac=${1,,} n
  for n in "${NODE_NAMES[@]}"; do
    mac_interface_map "$NMSTATE_DIR/$n.yaml" | jq -e --arg m "$mac" 'any(.[]; .mac_address == $m)' >/dev/null \
      && { echo "$n"; return 0; }
  done
}

# failed_validations <hosts JSON>: prints the host validations that are not successful
failed_validations() {
  jq -r '.[] | .requested_hostname as $h | (.validations_info // "{}") | fromjson | to_entries[] | .value[]
         | select(.status == "failure" or .status == "error") | "  KO \($h) \(.id): \(.message)"' <<<"$1"
}

# make_default_sc <storageclass>: makes it the default StorageClass, then checks that it stays so.
# lvms-<deviceclass> goes through the LVMCluster (default: true on the device class): the LVM Storage
# operator owns that class and drops an annotation set by hand. Other classes get the annotation.
make_default_sc() {
  local sc=$1 lvmc name idx
  if [[ "$sc" == lvms-* ]]; then
    lvmc=$(oc get lvmcluster -n openshift-storage -o json) || return 1
    name=$(jq -r '.items[0].metadata.name // empty' <<<"$lvmc")
    idx=$(jq -r --arg d "${sc#lvms-}" '.items[0].spec.storage.deviceClasses | map(.name) | index($d) // empty' <<<"$lvmc")
    [ -n "$name" ] && [ -n "$idx" ] || { warn "no LVMCluster device class for $sc"; return 1; }
    oc patch lvmcluster "$name" -n openshift-storage --type json \
      -p "[{\"op\":\"add\",\"path\":\"/spec/storage/deviceClasses/$idx/default\",\"value\":true}]" >/dev/null || return 1
  else
    oc patch sc "$sc" -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}' >/dev/null || return 1
  fi
  sc_is_default() { [ "$(oc get sc "$sc" -o jsonpath='{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}')" = true ]; }
  sleep 30   # an operator that owns the class would have reverted a change by now
  wait_for 120 "StorageClass $sc is the default" sc_is_default
}
