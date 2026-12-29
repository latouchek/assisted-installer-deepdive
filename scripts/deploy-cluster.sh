#!/usr/bin/env bash
# Deploys an OpenShift cluster on the KVM lab with the Assisted Installer REST API (v2).
#
# Usage: scripts/deploy-cluster.sh <sno|sno-ai|compact|compact-ai|hci-cluster>      (topology = config/<topology>.env)
#   OLM_OPERATORS=lvm,openshift-ai scripts/deploy-cluster.sh sno     # override any config/*.env variable
#
# Steps (each one = a section of docs/, with the same curl to run it by hand):
#   1. checks                       docs/01-api-basics.md
#   2. POST /v2/clusters             docs/02-sno.md, docs/03-compact.md
#      disconnected (MIRROR_RESOURCES_DIR): PATCH /v2/clusters/{id}/install-config, docs/14-disconnected.md
#   3. POST /v2/clusters/{id}/manifests (optional; disconnected: OperatorHub, catalog, tag mirrors, signatures)
#   4. POST /v2/infra-envs (static nmstate per node) + PATCH (discovery password)
#   5. ISO download, VM(s) with terraform
#   6. hosts discovered -> names/roles (PATCH host) -> cluster 'ready'
#   7. POST /v2/clusters/{id}/actions/install, follow progress
#   8. kubeconfig + kubeadmin password, ClusterVersion rollout finished
#   9. day 2 according to the profile: scripts/day2.sh (SKIP_DAY2=1 to skip)
set -o pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"

TOPO=${1:-}
[ -n "$TOPO" ] || { sed -n '2,6p' "$0"; exit 2; }
load_config "$TOPO"
# One deployment per cluster at a time: a second run would fail on the existing cluster anyway, but
# truncating or deleting the log of the first run hides what it does (seen with an agent).
exec 9>"$REPO_DIR/.deploy-$CLUSTER_NAME.lock"
flock -n 9 || die "a deployment of $CLUSTER_NAME is already running (lock $REPO_DIR/.deploy-$CLUSTER_NAME.lock)"
NB_NODES=${#NODE_NAMES[@]}
START=$(date +%s)

#### 1. Checks ####
ai_ready || die "Assisted Installer not reachable at $AI_URL (see docs/00-lab-setup.md)"
[ -s "$PULL_SECRET_FILE" ] || die "pull secret not found: $PULL_SECRET_FILE"
[ -s "$SSH_PUB_KEY_FILE" ] || die "SSH public key not found: $SSH_PUB_KEY_FILE"
for n in "${NODE_NAMES[@]}"; do [ -s "$NMSTATE_DIR/$n.yaml" ] || die "missing nmstate file $NMSTATE_DIR/$n.yaml"; done
curl -s "$API/openshift-versions" | jq -e --arg v "$OCP_VERSION" 'keys | any(startswith($v))' >/dev/null \
  || die "OpenShift $OCP_VERSION not offered by the Assisted Installer: $(curl -s "$API/openshift-versions" | jq -c keys)"
SUPPORTED=$(curl -s "$API/supported-operators")
for op in ${OLM_OPERATORS//,/ }; do
  jq -e --arg op "$op" 'index($op)' <<<"$SUPPORTED" >/dev/null || die "unknown operator '$op'. Available: $(jq -r 'join(",")' <<<"$SUPPORTED")"
done
if [ -n "$MIRROR_RESOURCES_DIR" ]; then
  [ -n "$PY3" ] || die "disconnected installation: python3 with PyYAML needed"
  [ -s "$MIRROR_CA_FILE" ] || die "MIRROR_CA_FILE not found: '$MIRROR_CA_FILE' (CA of the mirror registry)"
  compgen -G "$MIRROR_RESOURCES_DIR/idms-*.yaml" >/dev/null || die "no idms-*.yaml in MIRROR_RESOURCES_DIR=$MIRROR_RESOURCES_DIR"
  compgen -G "$MIRROR_RESOURCES_DIR/cs-*.yaml" >/dev/null || die "no cs-*.yaml (operator catalog) in $MIRROR_RESOURCES_DIR"
  MIRROR_PY="$REPO_DIR/scripts/lib/mirror.py"
fi
[ -z "$(cluster_id_by_name "$CLUSTER_NAME")" ] || die "a cluster named '$CLUSTER_NAME' already exists (scripts/destroy-cluster.sh $TOPO)"
log "Topology $TOPO: cluster $CLUSTER_NAME.$BASE_DOMAIN, $NB_NODES node(s), OpenShift $OCP_VERSION, operators [${OLM_OPERATORS}]"

#### 2. Cluster definition ####
CLUSTER_JSON=$(jq -n \
  --arg name "$CLUSTER_NAME" --arg version "$OCP_VERSION" --arg domain "$BASE_DOMAIN" \
  --arg cidr "$MACHINE_CIDR" --arg cn "$CLUSTER_NETWORK_CIDR" --arg sn "$SERVICE_NETWORK_CIDR" \
  --arg ntp "$NTP_SOURCE" --arg ops "$OLM_OPERATORS" --arg ha "$HIGH_AVAILABILITY_MODE" \
  --arg platform "$PLATFORM_TYPE" --arg api_vip "${API_VIP:-}" --arg ingress_vip "${INGRESS_VIP:-}" \
  --argjson cp "$NB_NODES" \
  --rawfile ps "$PULL_SECRET_FILE" --rawfile ssh "$SSH_PUB_KEY_FILE" '
  {
    name: $name,
    openshift_version: $version,
    base_dns_domain: $domain,
    high_availability_mode: $ha,
    control_plane_count: $cp,
    schedulable_masters: true,
    platform: {type: $platform},
    user_managed_networking: ($platform == "none"),
    network_type: "OVNKubernetes",
    cluster_networks: [{cidr: $cn, host_prefix: 23}],
    service_networks: [{cidr: $sn}],
    machine_networks: [{cidr: $cidr}],
    additional_ntp_source: $ntp,
    olm_operators: ($ops | split(",") | map(select(length > 0) | {name: .})),
    ssh_public_key: ($ssh | rtrimstr("\n")),
    pull_secret: ($ps | rtrimstr("\n"))
  }
  + (if $api_vip != "" then {api_vips: [{ip: $api_vip}], ingress_vips: [{ip: $ingress_vip}]} else {} end)')

R=$(curl -s -X POST "$API/clusters" -H 'Content-Type: application/json' -d "$CLUSTER_JSON")
CLUSTER_ID=$(jq -r '.id // empty' <<<"$R")
[ -n "$CLUSTER_ID" ] || die "cluster creation failed: $(jq -c . <<<"$R")"
log "CLUSTER_ID=$CLUSTER_ID ($(jq -r .status <<<"$R"))"

# Disconnected: the nodes pull every release image from the mirror registry, which they trust.
# imageDigestSources (the ImageDigestMirrorSet oc-mirror wrote) and the CA go into install-config.yaml.
if [ -n "$MIRROR_RESOURCES_DIR" ]; then
  DIGEST_SOURCES=$("$PY3" -I "$MIRROR_PY" digest-sources "$MIRROR_RESOURCES_DIR") || die "cannot read the mirrors of $MIRROR_RESOURCES_DIR"
  OVERRIDES=$(jq -nc --rawfile ca "$MIRROR_CA_FILE" --argjson ids "$DIGEST_SOURCES" \
    '{additionalTrustBundle: $ca, additionalTrustBundlePolicy: "Always", imageDigestSources: $ids}')
  # The body is the overrides as a JSON string
  jq -n --arg o "$OVERRIDES" '$o' | curl -sf -X PATCH "$API/clusters/$CLUSTER_ID/install-config" \
    -H 'Content-Type: application/json' -d @- >/dev/null || die "install-config overrides failed"
  log "install-config: $(jq length <<<"$DIGEST_SOURCES") mirrored sources (${MIRROR_REGISTRY:-mirror}), CA $(basename "$MIRROR_CA_FILE")"
fi

#### 3. Extra manifests ####
# upload_manifest <file> <name in the openshift/ folder>
upload_manifest() {
  local f=$1 name=$2
  [ -s "$f" ] || die "manifest not found: $f"
  # A document without apiVersion or kind makes bootkube fail in a loop, 20 min later: check it now
  [ -n "$PY3" ] && { "$PY3" -I - "$f" <<'PY' || die "invalid manifest $name"
import sys, yaml
bad = [f"document {i}: missing {', '.join(k for k in ('apiVersion', 'kind') if k not in d)}"
       for i, d in enumerate(yaml.safe_load_all(open(sys.argv[1]))) if d is not None and not {"apiVersion", "kind"} <= d.keys()]
if bad:
    sys.exit("; ".join(bad))
PY
  }
  R=$(jq -n --arg name "$name" --rawfile c "$f" '{folder: "openshift", file_name: $name, content: ($c | @base64)}' \
    | curl -s -X POST "$API/clusters/$CLUSTER_ID/manifests" -H 'Content-Type: application/json' -d @-)
  jq -e '.file_name' <<<"$R" >/dev/null 2>&1 || die "manifest upload failed ($name): $(jq -r '.reason // .message // .' <<<"$R")"
  log "Manifest added: openshift/$name"
}
# file_name cannot contain a '/': upload under the base name
for m in $EXTRA_MANIFESTS; do upload_manifest "$REPO_DIR/manifests/$m" "$(basename "$m")"; done

# Disconnected: no default catalog, the mirrored one under the name redhat-operators (the Assisted Installer
# subscribes its operators, LVM Storage for instance, to that source), tag mirrors, release signatures.
if [ -n "$MIRROR_RESOURCES_DIR" ]; then
  MDIR=$(mktemp -d); trap 'rm -rf "$MDIR"' EXIT
  upload_manifest "$REPO_DIR/manifests/disconnected/operatorhub.yaml" 99-mirror-operatorhub.yaml
  if [ -n "${MIRROR_CATALOG_NAME:-}" ]; then
    "$PY3" -I "$MIRROR_PY" catalog-source "$MIRROR_RESOURCES_DIR" "$MIRROR_CATALOG_NAME" > "$MDIR/catalog.yaml" || die "no catalog in $MIRROR_RESOURCES_DIR"
    upload_manifest "$MDIR/catalog.yaml" "99-mirror-catalogsource-$MIRROR_CATALOG_NAME.yaml"
  fi
  for f in "$MIRROR_RESOURCES_DIR"/itms-*.yaml; do [ -s "$f" ] && upload_manifest "$f" "99-mirror-$(basename "$f")"; done
  [ -s "$MIRROR_RESOURCES_DIR/signature-configmap.yaml" ] && upload_manifest "$MIRROR_RESOURCES_DIR/signature-configmap.yaml" 99-mirror-release-signatures.yaml
fi

#### 4. Infra-env: one static network config per node ####
STATIC_NET="[]"
for i in "${!NODE_NAMES[@]}"; do
  n=${NODE_NAMES[$i]}
  STATIC_NET=$(jq --arg y "$(render_nmstate "$NMSTATE_DIR/$n.yaml" "${NODE_IPS[$i]}")" --argjson map "$(mac_interface_map "$NMSTATE_DIR/$n.yaml")" \
    '. + [{network_yaml: $y, mac_interface_map: $map}]' <<<"$STATIC_NET")
done
INFRAENV_JSON=$(jq -n --arg name "${CLUSTER_NAME}_infra-env" --arg cid "$CLUSTER_ID" --arg version "$OCP_VERSION" \
  --rawfile ps "$PULL_SECRET_FILE" --rawfile ssh "$SSH_PUB_KEY_FILE" --argjson net "$STATIC_NET" '
  {
    name: $name,
    cluster_id: $cid,
    openshift_version: $version,
    cpu_architecture: "x86_64",
    image_type: "full-iso",
    pull_secret: ($ps | rtrimstr("\n")),
    ssh_authorized_key: ($ssh | rtrimstr("\n")),
    static_network_config: $net
  }')
R=$(curl -s -X POST "$API/infra-envs" -H 'Content-Type: application/json' -d "$INFRAENV_JSON")
INFRAENV_ID=$(jq -r '.id // empty' <<<"$R")
[ -n "$INFRAENV_ID" ] || die "infra-env creation failed: $(jq -c . <<<"$R")"
log "INFRAENV_ID=$INFRAENV_ID"

# Ignition override of the discovery ISO:
#  - console password for the 'core' user (debugging only), DISCOVERY_PASSWORD;
#  - extra files, DISCOVERY_FILES="<path on the ISO>=<file of the repo> ...". The OKD profile adds
#    /etc/containers/policy.json: recent SCOS images ship it in /usr/share/containers only, where CRI-O does
#    not look, and no pod of the bootstrap control plane can start (docs/11-okd-sno.md).
IGN='{"ignition":{"version":"3.1.0"}}'
if [ -n "$DISCOVERY_PASSWORD" ]; then
  HASH=$(openssl passwd -6 -stdin <<<"$DISCOVERY_PASSWORD") || die "openssl did not hash DISCOVERY_PASSWORD"   # by stdin: an argument shows in ps
  IGN=$(jq -c --arg h "$HASH" '. + {passwd: {users: [{name: "core", passwordHash: $h}]}}' <<<"$IGN")
fi
# Disconnected: the discovery agent pulls its images from the mirror registry, and trusts it
if [ -n "$MIRROR_RESOURCES_DIR" ]; then
  IGN=$(jq -c --arg r "data:;base64,$("$PY3" -I "$MIRROR_PY" registries-conf "$MIRROR_RESOURCES_DIR" | base64 -w0)" \
              --arg ca "data:;base64,$(base64 -w0 "$MIRROR_CA_FILE")" \
    '.storage.files += [{path: "/etc/containers/registries.conf", mode: 420, overwrite: true, contents: {source: $r}},
                        {path: "/etc/pki/ca-trust/source/anchors/mirror-registry-ca.crt", mode: 420, overwrite: true, contents: {source: $ca}}]' <<<"$IGN")
fi
for entry in ${DISCOVERY_FILES:-}; do
  dest=${entry%%=*}; src=$REPO_DIR/${entry#*=}
  [ -s "$src" ] || die "DISCOVERY_FILES: $src not found"
  IGN=$(jq -c --arg p "$dest" --arg c "data:;base64,$(base64 -w0 "$src")" \
    '.storage.files += [{path: $p, mode: 420, overwrite: true, contents: {source: $c}}]' <<<"$IGN")
done
if [ "$IGN" != '{"ignition":{"version":"3.1.0"}}' ]; then
  jq -nc --arg ign "$IGN" '{ignition_config_override: $ign}' \
    | curl -sf -X PATCH "$API/infra-envs/$INFRAENV_ID" -H 'Content-Type: application/json' -d @- >/dev/null \
    || die "ignition override failed"
  [ -n "$DISCOVERY_PASSWORD" ] && log "Discovery ISO: console login core / $DISCOVERY_PASSWORD"
  for entry in ${DISCOVERY_FILES:-}; do log "Discovery ISO: file ${entry%%=*} from ${entry#*=}"; done
  [ -n "$MIRROR_RESOURCES_DIR" ] && log "Discovery ISO: registries.conf of the mirror and its CA"
fi

#### 5. Discovery ISO and VMs ####
ISO_URL=$(curl -s "$API/infra-envs/$INFRAENV_ID/downloads/image-url" | jq -r .url)
# The Assisted Installer gives the address of its own host (127.0.0.1): reach it where it runs (hci-cluster: on the hub host)
ISO_URL=$(sed -E "s|^https?://(127\.0\.0\.1\|localhost):8888|$IMAGE_SERVICE_URL|" <<<"$ISO_URL")
log "Downloading the discovery ISO -> $ISO_PATH"
# Its final name only once complete: hci-vms.sh create would start VMs from a cut download
rm -f "$ISO_PATH" "$ISO_PATH.part"
curl -sf "$ISO_URL" -o "$ISO_PATH.part" && mv -f "$ISO_PATH.part" "$ISO_PATH" || { rm -f "$ISO_PATH.part"; die "ISO download failed ($ISO_URL)"; }
# Kernel output on the serial console (virsh console <vm>). Must run AFTER the download.
if command -v coreos-installer >/dev/null; then
  coreos-installer iso kargs modify --append console=tty0 --append console=ttyS0,115200n8 "$ISO_PATH"
fi
virsh -c "$LIBVIRT_URI" pool-refresh "$LIBVIRT_POOL" >/dev/null 2>&1

if [ -n "${VM_SCRIPT:-}" ]; then      # VMs on several hosts (hci-cluster)
  "$VM_SCRIPT" create || die "$VM_SCRIPT create failed"
else
# PCI passthrough (GPU): terraform/sno variable pci_passthrough, from PCI_PASSTHROUGH (config/local.env)
if [ -n "${PCI_PASSTHROUGH:-}" ]; then
  grep -q 'variable "pci_passthrough"' "$TF_DIR"/*.tf || die "PCI_PASSTHROUGH is set but $TF_DIR has no pci_passthrough variable (SNO only)"
  TF_VAR_pci_passthrough=$(printf '%s\n' $PCI_PASSTHROUGH | jq -R . | jq -sc .)
  export TF_VAR_pci_passthrough
  log "PCI passthrough to the VM: $PCI_PASSTHROUGH"
fi
log "terraform apply ($TF_DIR)"
terraform -chdir="$TF_DIR" init -input=false -no-color >/dev/null || die "terraform init failed"
terraform -chdir="$TF_DIR" apply -auto-approve -input=false -no-color -var "iso_path=$ISO_PATH" -var "pool=$LIBVIRT_POOL" \
  ${TF_VAR_FILE:+-var-file="$TF_VAR_FILE"} | tail -3
[ "${PIPESTATUS[0]}" = 0 ] || die "terraform apply failed"
fi

#### 6. Host discovery, names and roles ####
log "Waiting for $NB_NODES host(s) (timeout 30 min)..."
NAMED=""
for i in $(seq 1 180); do
  HOSTS=$(curl -s "$API/infra-envs/$INFRAENV_ID/hosts")
  # Give each new host the name of the node whose MACs it reports (from the nmstate files)
  for hid in $(jq -r '.[].id' <<<"$HOSTS"); do
    [[ " $NAMED " == *" $hid "* ]] && continue
    MACS=$(jq -r --arg id "$hid" '.[] | select(.id == $id) | .inventory // "{}" | fromjson | .interfaces[]?.mac_address' <<<"$HOSTS")
    [ -n "$MACS" ] || continue
    NODE=""
    for mac in $MACS; do NODE=$(node_by_mac "$mac"); [ -n "$NODE" ] && break; done
    [ -n "$NODE" ] || { warn "host $hid: no nmstate file matches its MACs ($MACS)"; NAMED="$NAMED $hid"; continue; }
    # Installation disk: by default the Assisted Installer picks the smallest eligible disk, which can be a
    # data disk while the VM boots from vda. Select INSTALL_DISK explicitly (by its inventory id).
    DISK_ID=$(jq -r --arg id "$hid" --arg d "$INSTALL_DISK" '.[] | select(.id == $id) | .inventory | fromjson
      | .disks[] | select(.name == $d) | .id' <<<"$HOSTS")
    [ -n "$DISK_ID" ] || { warn "host $NODE: no disk named $INSTALL_DISK yet"; continue; }
    curl -sf -X PATCH "$API/infra-envs/$INFRAENV_ID/hosts/$hid" -H 'Content-Type: application/json' \
      -d "$(jq -nc --arg n "$NODE" --arg disk "$DISK_ID" \
            '{host_name: $n, host_role: "master", disks_selected_config: [{id: $disk, role: "install"}]}')" >/dev/null \
      && log "Host $hid -> $NODE (master, install disk $INSTALL_DISK)" && NAMED="$NAMED $hid"
  done
  CSTATUS=$(curl -s "$API/clusters/$CLUSTER_ID" | jq -r .status)
  echo "$(date +%T) hosts=$(jq -r '[.[] | .status] | join(",")' <<<"$HOSTS") cluster=$CSTATUS"
  [ "$CSTATUS" = ready ] && break
  # Failed validations are normal for a minute or two (e.g. ntp-synced right after boot)
  (( i % 6 == 0 )) && failed_validations "$HOSTS"
  sleep 10
done
[ "$CSTATUS" = ready ] || { failed_validations "$HOSTS"; die "cluster not 'ready' after 30 min (status: $CSTATUS)"; }

#### 7. Installation ####
start_install() { curl -s -X POST "$API/clusters/$CLUSTER_ID/actions/install" | jq -r '"install: \(.status) - \(.status_info)"'; }
# Disconnected: on a single node the bootstrap can end before OLM has created the CatalogSource kind, and the
# manifest of the mirrored catalog is then dropped. The operators of OLM_OPERATORS (LVM Storage...) wait for it,
# and the installation stays in 'finalizing'. Apply it as soon as the API answers (idempotent).
ensure_mirror_catalog() {
  local kc; kc=$(mktemp)
  if curl -sf "$API/clusters/$CLUSTER_ID/downloads/credentials?file_name=kubeconfig" -o "$kc" \
     && ! KUBECONFIG=$kc oc -n openshift-marketplace get catalogsource redhat-operators >/dev/null 2>&1; then
    KUBECONFIG=$kc oc apply -f "$MDIR/catalog.yaml" >/dev/null 2>&1 && log "CatalogSource redhat-operators (mirror) applied"
  fi
  rm -f "$kc"
}
start_install
log "Installation in progress (timeout 120 min)..."
LAST=""; RETRIES=0
for i in $(seq 1 240); do
  C=$(curl -s "$API/clusters/$CLUSTER_ID")
  CSTATUS=$(jq -r .status <<<"$C")
  CUR="$CSTATUS | $(jq -r '.progress.total_percentage // 0' <<<"$C")% | $(jq -r .status_info <<<"$C")"
  [ "$CUR" != "$LAST" ] && log "$CUR" && LAST=$CUR
  [ -n "$MIRROR_RESOURCES_DIR" ] && [ -n "${MIRROR_CATALOG_NAME:-}" ] && [ "$CSTATUS" = finalizing ] && ensure_mirror_catalog
  case "$CSTATUS" in
    installed) break ;;
    error|cancelled) die "installation failed: $(jq -r .status_info <<<"$C")" ;;
    # Back to 'ready': the preparation failed (e.g. one host could not pull a release image). Retry.
    ready)
      RETRIES=$((RETRIES + 1))
      [ $RETRIES -le 3 ] || die "preparation failed 3 times: curl -s \"$API/events?cluster_id=$CLUSTER_ID\" | jq"
      curl -s "$API/events?cluster_id=$CLUSTER_ID" | jq -r '[.[] | select(.message | test("failure|failed"; "i"))][-3:][] | "  \(.message)"'
      warn "preparation failed, retrying the installation ($RETRIES/3)"
      sleep 20; start_install ;;
    # A host rebooted on the ISO instead of its disk: boot order or installation disk is wrong
    installing-pending-user-action)
      die "a host needs a manual action: $(jq -r '[.hosts[] | select(.status == "installing-pending-user-action") | "\(.requested_hostname): \(.status_info)"] | join(" / ")' <<<"$C")" ;;
  esac
  sleep 30
done
[ "$CSTATUS" = installed ] || die "installation timeout (status: $CSTATUS)"

#### 8. Credentials and cluster checks ####
mkdir -p "$KUBE_DIR" "$CREDS_DIR"
export KUBECONFIG="$KUBE_DIR/config-$CLUSTER_NAME"
curl -sf "$API/clusters/$CLUSTER_ID/downloads/credentials?file_name=kubeconfig" -o "$KUBECONFIG" || die "kubeconfig download failed"
curl -sf "$API/clusters/$CLUSTER_ID/downloads/credentials?file_name=kubeadmin-password" -o "$CREDS_DIR/pwd-$CLUSTER_NAME"
chmod 600 "$KUBECONFIG" "$CREDS_DIR/pwd-$CLUSTER_NAME"

# The Assisted Installer reports 'installed' before the cluster operators have finished rolling out.
# Wait for the end of the rollout (Progressing=False). Available is checked by day2.sh, after its fixes
# (a failed image-pruner job keeps ClusterVersion not Available while the rollout is over).
cv_settled() { [ "$(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Progressing")].status}')" = False ]; }
wait_for 2700 "ClusterVersion rollout finished (Progressing=False)" cv_settled || warn "ClusterVersion still Progressing, check 'oc get co'"

#### 9. Day 2, according to the profile (scripts/day2.sh) ####
# image-pruner cleanup, ODF, registry, OpenShift AI, DAY2_OPERATORS, DAY2_S3, final checks
DAY2_RC=0
if [ "${SKIP_DAY2:-0}" != 1 ]; then
  bash "$(dirname "$(readlink -f "$0")")/day2.sh" "$TOPO"
  DAY2_RC=$?
fi

oc get nodes
oc get clusterversion
log "Done in $(( ($(date +%s) - START) / 60 )) min"
echo "export KUBECONFIG=$KUBECONFIG"
echo "Console: https://console-openshift-console.apps.$CLUSTER_NAME.$BASE_DOMAIN (user kubeadmin, password in $CREDS_DIR/pwd-$CLUSTER_NAME)"
[ "$DAY2_RC" = 0 ] || { warn "day 2 reported $DAY2_RC problem(s): scripts/day2.sh $TOPO can be run again"; exit 3; }
