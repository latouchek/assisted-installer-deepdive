# 3. Compact cluster (3 nodes), step by step with the API

Three control-plane nodes that also run workloads (`schedulable_masters: true`), on
`platform: baremetal`: the cluster runs keepalived and haproxy itself and holds two virtual IPs,
one for the API and one for the Ingress. Each node has two NICs bonded (`bond0`, active-backup)
with a static IP.

| | Value |
| --- | --- |
| Cluster | `compact.lab.test` |
| API VIP | `10.17.3.20` (`api`, `api-int`) |
| Ingress VIP | `10.17.3.21` (`*.apps`) |
| Nodes | `compact-master0..2` = `10.17.3.22-24`, 8 vCPU / 24 GiB / 120 + 100 GiB each |
| nmstate | `nmstate/compact/compact-master{0,1,2}.yaml` |
| Terraform | `terraform/compact` |

**With the script:** `scripts/deploy-compact.sh` (`OLM_OPERATORS=... scripts/deploy-compact.sh` to change the operators).
For OpenShift AI with full ODF on these nodes (bigger VMs): `scripts/deploy-compact-ai.sh`, see [08-compact-odf-ai.md](08-compact-odf-ai.md).
Measured: ~26 min of installation, ~45 min for the whole script: day 2 then waits ~10 min for kube-apiserver
and openshift-apiserver to roll out the new revision triggered by the registry configuration.

Only the differences with the SNO ([02-sno.md](02-sno.md)) are explained here.

```bash
source config/lab.env && source config/compact.env
scripts/preflight.sh compact     # DNS records of config/dnsmasq-ocp.conf must be in place
```

## Step 1: create the cluster, with VIPs

```bash
jq -n --arg name "$CLUSTER_NAME" --arg version "$OCP_VERSION" --arg domain "$BASE_DOMAIN" \
      --arg cidr "$MACHINE_CIDR" --arg ntp "$NTP_SOURCE" \
      --arg api_vip "$API_VIP" --arg ingress_vip "$INGRESS_VIP" \
      --rawfile ps "$PULL_SECRET_FILE" --rawfile ssh "$SSH_PUB_KEY_FILE" '
{
  name: $name,
  openshift_version: $version,
  base_dns_domain: $domain,
  high_availability_mode: "Full",
  control_plane_count: 3,
  schedulable_masters: true,
  platform: {type: "baremetal"},
  user_managed_networking: false,
  api_vips: [{ip: $api_vip}],
  ingress_vips: [{ip: $ingress_vip}],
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
rm -f /tmp/cluster.json
```

| Field | SNO | Compact |
| --- | --- | --- |
| `high_availability_mode` / `control_plane_count` | `None` / 1 | `Full` / 3 |
| `platform.type` | `none` | `baremetal` |
| `user_managed_networking` | `true` | `false` (the cluster manages its VIPs) |
| `api_vips`, `ingress_vips` | - | in `machine_networks`, free, in DNS |
| `schedulable_masters` | implicit | `true`: no worker, workloads run on the masters |

A 3 masters + N workers cluster is the same call with `schedulable_masters: false`; the extra
hosts get `host_role: worker` in step 4.

## Step 2: infra-env with three static network configs

One entry per node in `static_network_config`. The agent of each machine picks the entry whose
`mac_interface_map` contains one of its MACs.

```bash
NET='[]'
for i in 0 1 2; do
  NODE=compact-master$i
  MAP=$(jq -nc --arg a "ba:bb:cc:22:0$i:10" --arg b "ba:bb:cc:22:0$i:11" \
        '[{mac_address: $a, logical_nic_name: "ens3"}, {mac_address: $b, logical_nic_name: "ens4"}]')
  NET=$(jq --rawfile y "$NMSTATE_DIR/$NODE.yaml" --argjson m "$MAP" '. + [{network_yaml: $y, mac_interface_map: $m}]' <<<"$NET")
done

jq -n --arg name "${CLUSTER_NAME}_infra-env" --arg cid "$CLUSTER_ID" --arg version "$OCP_VERSION" \
      --rawfile ps "$PULL_SECRET_FILE" --rawfile ssh "$SSH_PUB_KEY_FILE" --argjson net "$NET" '
{
  name: $name, cluster_id: $cid, openshift_version: $version, cpu_architecture: "x86_64",
  image_type: "full-iso",
  pull_secret: ($ps | rtrimstr("\n")), ssh_authorized_key: ($ssh | rtrimstr("\n")),
  static_network_config: $net
}' > /tmp/infraenv.json
INFRAENV_ID=$(curl -s -X POST $API/infra-envs -H 'Content-Type: application/json' -d @/tmp/infraenv.json | jq -r .id)
rm -f /tmp/infraenv.json
```

The bond is plain nmstate (excerpt of `compact-master0.yaml`):
```yaml
  - name: bond0
    type: bond
    link-aggregation:
      mode: active-backup
      options: {miimon: "100"}
      port: [ens3, ens4]
    ipv4: {enabled: true, dhcp: false, address: [{ip: 10.17.3.22, prefix-length: 24}]}
```

## Step 3: one ISO, three VMs

The same ISO boots every node: the static configs for all of them are inside.

```bash
ISO_URL=$(curl -s $API/infra-envs/$INFRAENV_ID/downloads/image-url | jq -r .url)
curl -s "$ISO_URL" -o $ISO_PATH
coreos-installer iso kargs modify --append console=tty0 --append console=ttyS0,115200n8 $ISO_PATH
terraform -chdir=terraform/compact init
terraform -chdir=terraform/compact apply -var iso_path=$ISO_PATH
```

## Step 4: name the hosts by MAC, set the roles

```bash
HOSTS=$(curl -s $API/infra-envs/$INFRAENV_ID/hosts)
jq -r '.[] | "\(.id) \(.inventory | fromjson | [.interfaces[].mac_address] | join(","))"' <<<"$HOSTS"

for i in 0 1 2; do
  HOST_ID=$(jq -r --arg m "ba:bb:cc:22:0$i:10" '.[] | select(.inventory | fromjson | any(.interfaces[]; .mac_address == $m)) | .id' <<<"$HOSTS")
  DISK_ID=$(jq -r --arg id "$HOST_ID" '.[] | select(.id == $id) | .inventory | fromjson | .disks[] | select(.name == "vda") | .id' <<<"$HOSTS")
  jq -nc --arg n compact-master$i --arg d "$DISK_ID" \
     '{host_name: $n, host_role: "master", disks_selected_config: [{id: $d, role: "install"}]}' \
  | curl -s -X PATCH $API/infra-envs/$INFRAENV_ID/hosts/$HOST_ID -H 'Content-Type: application/json' -d @- \
  | jq -r '"\(.requested_hostname) \(.role) \(.installation_disk_path) \(.status)"'
done
```

**Choose the installation disk.** By default the Assisted Installer writes RHCOS to the *smallest*
eligible disk. Here each node has `vda` (120 GiB, the boot disk of the VM) and `vdb` (100 GiB, data):
without `disks_selected_config` it installs on `vdb`, the VM reboots on the empty `vda`, then on the ISO,
and the cluster stops in `installing-pending-user-action` ("Expected the host to boot from disk, but it
booted the installation image"). The disk `id` is its `/dev/disk/by-path/...` path from the inventory:
```bash
jq -r '.[0].inventory | fromjson | .disks[] | "\(.name) \(.size_bytes / 1e9 | floor) GB \(.id) eligible=\(.installation_eligibility.eligible)"' <<<"$HOSTS"
```

With three hosts and `control_plane_count: 3`, `auto-assign` would pick the master role too; setting
it explicitly makes the result predictable. Unique, valid host names are a validation: without
reverse DNS the hosts would all be called `localhost`.

Specific validations of this topology, all visible in `validations_info`:
`api-vips-valid` / `ingress-vips-valid` (free and in the machine network), `belongs-to-majority-group`
(the nodes see each other), `sufficient-masters-count`.

## Step 5: install and get the credentials

Same as the SNO ([02-sno.md, steps 7-8](02-sno.md#step-7-install)):

```bash
curl -s -X POST $API/clusters/$CLUSTER_ID/actions/install | jq -r .status
# ... follow progress ...
curl -s "$API/clusters/$CLUSTER_ID/downloads/credentials?file_name=kubeconfig" -o kube/config-$CLUSTER_NAME
export KUBECONFIG=$PWD/kube/config-$CLUSTER_NAME
oc get nodes          # 3 nodes, roles control-plane,master,worker
```

During the installation one of the three nodes is the bootstrap: it installs the other two first,
then reboots and joins them (`progress.current_stage` of each host shows it).
