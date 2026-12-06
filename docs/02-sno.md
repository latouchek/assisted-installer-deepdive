# 2. Single Node OpenShift, step by step with the API

What `scripts/deploy-sno.sh` does, one curl at a time. One node (`sno-hub`, `10.17.3.10`) is both
control plane and worker. It has 4 NICs: `ens3` on `lab-net`, `ens4` + `ens5` bonded (`bond2`) on the
Open vSwitch trunk `osp-trunk-network`, `ens6` on `rhoso-ctlplane` (single NIC: `examples/sno-1nic`). No VIP: `api` and `*.apps` resolve to the node IP
(`platform: none`, `user_managed_networking: true`).

**With the script:** `scripts/deploy-sno.sh` (~33 min), `scripts/deploy-sno-ai.sh` for OpenShift AI (~40 min).
Any variable of `config/` can be overridden: `OLM_OPERATORS=lvm,nmstate,metallb scripts/deploy-sno.sh`.

```bash
source config/lab.env && source config/sno.env
scripts/preflight.sh sno          # DNS, NTP, network, Assisted Installer, no leftover cluster/VM
```

## Step 1: create the cluster

```bash
jq -n --arg name "$CLUSTER_NAME" --arg version "$OCP_VERSION" --arg domain "$BASE_DOMAIN" \
      --arg cidr "$MACHINE_CIDR" --arg ntp "$NTP_SOURCE" \
      --rawfile ps "$PULL_SECRET_FILE" --rawfile ssh "$SSH_PUB_KEY_FILE" '
{
  name: $name,
  openshift_version: $version,
  base_dns_domain: $domain,
  high_availability_mode: "None",
  control_plane_count: 1,
  schedulable_masters: true,
  platform: {type: "none"},
  user_managed_networking: true,
  network_type: "OVNKubernetes",
  cluster_networks: [{cidr: "172.20.0.0/16", host_prefix: 23}],
  service_networks: [{cidr: "172.31.0.0/16"}],
  machine_networks: [{cidr: $cidr}],
  additional_ntp_source: $ntp,
  olm_operators: [{name: "lvm"}, {name: "nmstate"}],
  ssh_public_key: ($ssh | rtrimstr("\n")),
  pull_secret: ($ps | rtrimstr("\n"))
}' > /tmp/cluster.json

CLUSTER_ID=$(curl -s -X POST $API/clusters -H 'Content-Type: application/json' -d @/tmp/cluster.json | jq -r .id)
rm -f /tmp/cluster.json                       # it contains the pull secret
echo $CLUSTER_ID
curl -s $API/clusters/$CLUSTER_ID | jq -r .status          # pending-for-input: no host yet
```

| Field | Why |
| --- | --- |
| `high_availability_mode: None`, `control_plane_count: 1` | Single node |
| `platform: none` + `user_managed_networking: true` | No VIP, no keepalived: DNS points to the node |
| `machine_networks` | The node's subnet |
| `additional_ntp_source` | The host's chronyd (validation `ntp-synced`) |
| `olm_operators` | Operators installed with the cluster: see [04-operators.md](04-operators.md) |

## Step 2 (optional): add manifests

Any YAML (MachineConfig, Subscription, ConfigMap...) can be added to the installation, base64 encoded.
Folder `openshift` = applied with the cluster manifests, `manifests` = with the installer manifests.
Here `/var/lib/containers` goes to the 3rd disk of the VM (`/dev/vdc`):

```bash
jq -n --rawfile c manifests/98-var-lib-containers.yaml \
  '{folder: "openshift", file_name: "98-var-lib-containers.yaml", content: ($c | @base64)}' \
| curl -s -X POST $API/clusters/$CLUSTER_ID/manifests -H 'Content-Type: application/json' -d @- | jq .

curl -s $API/clusters/$CLUSTER_ID/manifests | jq -r '.[] | "\(.folder)/\(.file_name)"'
```

## Step 3: create the infra-env with a static network

The nodes have no DHCP. Each node's network is an nmstate YAML (`nmstate/sno/sno-hub.yaml`) plus a
`mac_interface_map` that tells the agent which file belongs to which machine (by MAC). It lists the
NICs that have a MAC in the YAML; the bond has none:

```bash
NODE=sno-hub
MAP='[{"mac_address": "ba:bb:cc:11:82:20", "logical_nic_name": "ens3"},
      {"mac_address": "ba:bb:cc:11:83:20", "logical_nic_name": "ens4"},
      {"mac_address": "ba:bb:cc:11:84:20", "logical_nic_name": "ens5"},
      {"mac_address": "ba:bb:cc:11:85:20", "logical_nic_name": "ens6"}]'   # must match the YAML and terraform

jq -n --arg name "${CLUSTER_NAME}_infra-env" --arg cid "$CLUSTER_ID" --arg version "$OCP_VERSION" \
      --rawfile ps "$PULL_SECRET_FILE" --rawfile ssh "$SSH_PUB_KEY_FILE" \
      --rawfile yaml "$NMSTATE_DIR/$NODE.yaml" --argjson map "$MAP" '
{
  name: $name,
  cluster_id: $cid,
  openshift_version: $version,
  cpu_architecture: "x86_64",
  image_type: "full-iso",
  pull_secret: ($ps | rtrimstr("\n")),
  ssh_authorized_key: ($ssh | rtrimstr("\n")),
  static_network_config: [{network_yaml: $yaml, mac_interface_map: $map}]
}' > /tmp/infraenv.json

INFRAENV_ID=$(curl -s -X POST $API/infra-envs -H 'Content-Type: application/json' -d @/tmp/infraenv.json | jq -r .id)
rm -f /tmp/infraenv.json
echo $INFRAENV_ID
```

`full-iso` embeds the whole RHCOS image (~1.2 GiB); `minimal-iso` downloads the rootfs at boot.

## Step 4 (optional): console password on the discovery ISO

Useful to log in on `virsh console` when the network does not come up. The override is a JSON
ignition, passed **as a string**:

```bash
HASH=$(openssl passwd -6 coreos)
IGN=$(jq -nc --arg h "$HASH" '{ignition: {version: "3.1.0"}, passwd: {users: [{name: "core", passwordHash: $h}]}}')
jq -nc --arg ign "$IGN" '{ignition_config_override: $ign}' \
| curl -s -X PATCH $API/infra-envs/$INFRAENV_ID -H 'Content-Type: application/json' -d @- | jq -r .ignition_config_override
```
Every PATCH of the infra-env regenerates the ISO: download it **after**.

## Step 5: download the ISO and boot the VM

```bash
ISO_URL=$(curl -s $API/infra-envs/$INFRAENV_ID/downloads/image-url | jq -r .url)
curl -s "$ISO_URL" -o $ISO_PATH                   # /var/lib/libvirt/images/discovery-hub-cluster.iso

# Kernel messages on the serial console (virsh console sno-hub)
coreos-installer iso kargs modify --append console=tty0 --append console=ttyS0,115200n8 $ISO_PATH

terraform -chdir=terraform/sno init
terraform -chdir=terraform/sno apply -var iso_path=$ISO_PATH
```

The VM boots the ISO (its disk is empty), the agent applies the nmstate config and registers.

## Step 6: wait for the host, name it

```bash
watch -n10 "curl -s $API/infra-envs/$INFRAENV_ID/hosts | jq -r '.[] | \"\(.id) \(.requested_hostname) \(.status)\"'"
```

The host goes `discovering` → `known` (`insufficient` for a minute is normal: `ntp-synced` right
after boot). The name comes from reverse DNS; it can be forced, with the role and the installation disk
(by default the smallest eligible disk is used, see [03-compact.md](03-compact.md#step-4-name-the-hosts-by-mac-set-the-roles)):

```bash
HOSTS=$(curl -s $API/infra-envs/$INFRAENV_ID/hosts)
HOST_ID=$(jq -r '.[0].id' <<<"$HOSTS")
DISK_ID=$(jq -r '.[0].inventory | fromjson | .disks[] | select(.name == "vda") | .id' <<<"$HOSTS")   # disk the VM boots from
jq -nc --arg d "$DISK_ID" '{host_name: "sno-hub", host_role: "master", disks_selected_config: [{id: $d, role: "install"}]}' \
| curl -s -X PATCH $API/infra-envs/$INFRAENV_ID/hosts/$HOST_ID -H 'Content-Type: application/json' -d @- \
| jq -r '"\(.requested_hostname) \(.role) \(.installation_disk_path)"'

curl -s $API/clusters/$CLUSTER_ID | jq -r .status       # ready
```

Not `ready`? Read the failing validations ([01-api-basics.md](01-api-basics.md#following-a-cluster)).

## Step 7: install

```bash
curl -s -X POST $API/clusters/$CLUSTER_ID/actions/install | jq -r '"\(.status) - \(.status_info)"'

while sleep 30; do
  curl -s $API/clusters/$CLUSTER_ID | jq -r '"\(now | strftime("%T")) \(.status) \(.progress.total_percentage)% \(.status_info)"'
done
```

`preparing-for-installation` → `installing` (writes RHCOS to disk, reboots, bootstrap in place)
→ `finalizing` (operators) → `installed`. About 30 min, 40 with OpenShift AI (a plateau of up to
25 min at 80% is normal, see [troubleshooting.md](troubleshooting.md)).

## Step 8: credentials

```bash
mkdir -p kube credentials
curl -s "$API/clusters/$CLUSTER_ID/downloads/credentials?file_name=kubeconfig" -o kube/config-$CLUSTER_NAME
curl -s "$API/clusters/$CLUSTER_ID/downloads/credentials?file_name=kubeadmin-password" -o credentials/pwd-$CLUSTER_NAME
export KUBECONFIG=$PWD/kube/config-$CLUSTER_NAME

oc get nodes
oc get clusterversion        # wait for Available=True: 'installed' comes a few minutes before
oc get co
```
Console: `https://console-openshift-console.apps.hub-cluster.lab.test` (user `kubeadmin`).

The scripts then run the day-2 step ([07-day2.md](07-day2.md)): image registry on LVM, OpenShift AI
fixes, day-2 operators, S3 storage, depending on the profile.

Next: operators ([04-operators.md](04-operators.md)), OpenShift AI and S3 ([05-openshift-ai-s3.md](05-openshift-ai-s3.md)),
destruction ([06-destroy.md](06-destroy.md)).
