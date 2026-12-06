# Assisted Installer on premise deep dive

The Assisted Installer is the OpenShift installer that discovers the machines before installing
them. You boot each machine from a discovery ISO; an agent on the ISO reports the hardware and the
network of the machine, the service checks that everything is in place for the cluster you
described, and only then does it install. Red Hat runs it as a service on console.redhat.com, but
it is open source and also runs on premise.

This repository runs the Assisted Installer in podman on a single KVM host and drives it through its
REST API. Terraform creates KVM virtual machines that play the bare metal servers; with real servers,
only the "boot the ISO" step changes. The goal is to understand how the API works, so this README
walks through a whole installation call by call. The [`docs/`](docs/) folder goes further (compact
cluster, operators, OpenShift AI, troubleshooting), and the [`scripts/`](scripts/) automate the same
calls once you know them.

- [How the Assisted Installer works](#how-the-assisted-installer-works)
- [The lab](#the-lab)
- [Your first cluster with the API](#your-first-cluster-with-the-api)
- [Going further](#going-further)
- [Automating it: scripts, configuration, agent skill](#automating-it-scripts-configuration-agent-skill)
- [Repository layout](#repository-layout)

## How the Assisted Installer works

### Components

```
                         ┌──────────────── podman pod "assisted-installer" ────────────────┐
  you (curl, UI :8080) ──►  assisted-service :8090   REST API, validations, state machine  │
                         │        │                  PostgreSQL holds clusters and hosts    │
                         │  image-service :8888      builds the discovery ISO of each       │
                         │                           infra-env from the RHCOS live ISO      │
                         └────────▲──────────────────────────────────────┬─────────────────┘
                                  │ inventory, check results, progress   │ discovery ISO
                         ┌────────┴──────────────────────────────────────▼─────────────────┐
                         │  machine booted on the ISO: RHCOS live + discovery agent        │
                         │  the agent registers, reports, then installs RHCOS on the disk  │
                         └─────────────────────────────────────────────────────────────────┘
```

| Component | Role |
| --- | --- |
| assisted-service | The REST API. Stores clusters, infra-envs and hosts, runs the validations, generates the install configuration and drives the installation |
| image-service | Serves the discovery ISOs. It downloads the RHCOS live ISO of each OpenShift version at startup and adds the infra-env settings (SSH key, network configuration, ignition) to it |
| discovery agent | Runs on every machine booted from the ISO. Sends the hardware inventory, runs the checks the service asks for (connectivity between hosts, DNS, NTP, disk speed, image pulls), then writes RHCOS to disk and reboots the machine when the installation starts |
| UI | Web console on port 8080. Optional, but useful to watch what the API calls do |

### The API objects

| Object | What it is | Endpoint |
| --- | --- | --- |
| cluster | What you want to install: name, base domain, OpenShift version, topology, networks, VIPs, operators | `/v2/clusters` |
| infra-env | What goes into the discovery ISO: pull secret, SSH key, static network configuration of each machine, ignition overrides. Usually bound to one cluster | `/v2/infra-envs` |
| host | A machine whose agent registered. It belongs to an infra-env and, through it, to a cluster | `/v2/infra-envs/{id}/hosts` |
| manifest | Extra Kubernetes YAML added to the installation (MachineConfig, Subscription...) | `/v2/clusters/{id}/manifests` |
| event | What happened to a cluster or a host, with timestamps | `/v2/events` |

The API reference is the [swagger file](https://github.com/openshift/assisted-service/blob/master/swagger.yaml).
This local deployment has no authentication (`AUTH_TYPE: none`).

### The flow

1. Create the cluster definition (`POST /v2/clusters`).
2. Optionally add manifests (`POST /v2/clusters/{id}/manifests`).
3. Create an infra-env for the cluster (`POST /v2/infra-envs`) and download its discovery ISO.
4. Boot the machines from the ISO. Each agent registers its machine as a host.
5. Fix what the validations report, set host names and roles if needed. The cluster becomes `ready`.
6. Start the installation (`POST /v2/clusters/{id}/actions/install`) and follow its progress.
7. Download the kubeconfig and the kubeadmin password.

### Validations

The service never installs a cluster it has not validated. It evaluates validations on each host and
on the cluster, continuously, and reports them in the `validations_info` field (a JSON string):

| Level | Category | Examples |
| --- | --- | --- |
| host | hardware | `has-min-cpu-cores`, `has-memory-for-role`, `has-min-valid-disks`, `sufficient-installation-disk-speed`, `hostname-unique` |
| host | network | `belongs-to-machine-cidr`, `api-domain-name-resolved-correctly`, `apps-domain-name-resolved-correctly`, `ntp-synced`, `container-images-available` |
| host | operators | one per operator: `lvm-requirements-satisfied`, `odf-requirements-satisfied`... |
| cluster | configuration, network, hosts-data, operators | `pull-secret-set`, `api-vips-valid`, `no-cidrs-overlapping`, `sufficient-masters-count`, `all-hosts-are-ready-to-install` |

A failing validation gives a host or cluster status of `insufficient` (or `pending-for-input` when a
value is missing). Reading the failing validations is the first thing to do when a cluster does not
become `ready`.

### States

| Host | Meaning |
| --- | --- |
| `discovering` | The agent registered, the inventory is being collected |
| `insufficient`, `pending-for-input` | A host validation fails |
| `known` | All host validations pass |
| `preparing-for-installation`, `installing`, `installing-in-progress`, `installed` | Installation; `progress.current_stage` gives the step |

| Cluster | Meaning |
| --- | --- |
| `insufficient`, `pending-for-input` | Hosts missing, a value missing, or a validation failing |
| `ready` | The installation can start |
| `preparing-for-installation`, `installing`, `finalizing` | Installation; `progress.total_percentage` gives the progress |
| `installed` | Done. Cluster operators can still be rolling out for a few minutes |
| `error`, `cancelled` | Failed or stopped: read `status_info` and the events |

## The lab

| Item | Value |
| --- | --- |
| Host | One Linux machine with KVM (written on Fedora 44), run as root. ~100 GiB RAM for an SNO |
| Networks | `lab-net`: NAT, `10.17.3.0/24`, no DHCP, every node gets a static IP. `osp-trunk-network`: Open vSwitch bridge carrying VLANs 20-25. `rhoso-ctlplane`: NAT, `192.168.122.0/24` |
| Host services | Gateway, DNS (dnsmasq) and NTP (chronyd) for the lab on `10.17.3.1` |
| Assisted Installer | podman pod on the host: API `http://10.17.3.1:8090`, UI `:8080`, image-service `:8888` |
| Nodes | KVM VMs created by Terraform (provider `dmacvicar/libvirt` 0.9.x). The SNO has 4 NICs: one per network, two of them bonded on the trunk |
| Base domain | `lab.test`; the SNO is `hub-cluster.lab.test`, node `sno-hub` = `10.17.3.10` |

Setting it up, once ([docs/00-lab-setup.md](docs/00-lab-setup.md) explains each step):

```bash
git clone https://github.com/latouchek/assisted-installer-deepdive.git
cd assisted-installer-deepdive
cp ~/Downloads/pull-secret.txt pull-secret.json        # https://console.redhat.com/openshift/install/pull-secret

dnf install -y openvswitch && systemctl enable --now openvswitch                     # the trunk needs Open vSwitch
terraform -chdir=terraform/network init && terraform -chdir=terraform/network apply   # 3 networks, ovsbr0, 2 pools
cp config/dnsmasq-ocp.conf /etc/dnsmasq.d/ocp.conf && systemctl restart dnsmasq        # api, api-int, *.apps
cat config/chrony-lab.conf >> /etc/chrony.conf && systemctl restart chronyd            # NTP for the lab

(cd assisted-installer && podman play kube --configmap configmap.yml pod.yml)
curl -s http://127.0.0.1:8888/health -o /dev/null -w '%{http_code}\n'   # 200 once the ISOs are downloaded
scripts/preflight.sh sno                                                # checks all of the above
```

## Your first cluster with the API

This section installs a Single Node OpenShift (SNO) by hand. One VM is control plane and worker at
the same time. The outputs shown come from a real run with OpenShift 5.0.1 in December 2026,
shortened where they are long.
[docs/02-sno.md](docs/02-sno.md) has the same steps with more options, and `scripts/deploy-sno.sh`
runs them all.

Load the lab variables first, so the commands can be pasted as they are:

```bash
source config/lab.env && source config/sno.env
echo $API          # http://10.17.3.1:8090/api/assisted-install/v2
```

### 1. See what the service offers

```bash
curl -s $API/openshift-versions | jq -r 'to_entries[] | "\(.key)\(if .value.default then " (default)" else "" end)"'
```
```
4.21.42 (default)
4.22.22
5.0.1
```

The versions come from `assisted-installer/configmap.yml`
([docs/09-openshift-versions.md](docs/09-openshift-versions.md)). The service can also install
operators with the cluster, and tells you which features each version supports:

```bash
curl -s $API/supported-operators | jq -c .
curl -s "$API/support-levels/features?openshift_version=5.0&cpu_architecture=x86_64" | jq -c .features
```

### 2. Create the cluster definition

```bash
jq -n --arg name "$CLUSTER_NAME" --arg domain "$BASE_DOMAIN" --arg cidr "$MACHINE_CIDR" --arg ntp "$NTP_SOURCE" \
      --rawfile ps "$PULL_SECRET_FILE" --rawfile ssh "$SSH_PUB_KEY_FILE" '
{
  name: $name,                                  # hub-cluster
  openshift_version: "5.0",
  base_dns_domain: $domain,                     # lab.test: API at api.hub-cluster.lab.test
  high_availability_mode: "None",               # single node
  control_plane_count: 1,
  schedulable_masters: true,
  platform: {type: "none"},                     # no VIPs: DNS points at the node
  user_managed_networking: true,
  network_type: "OVNKubernetes",
  cluster_networks: [{cidr: "172.20.0.0/16", host_prefix: 23}],   # pod network
  service_networks: [{cidr: "172.31.0.0/16"}],                    # service network
  machine_networks: [{cidr: $cidr}],                              # the nodes subnet, 10.17.3.0/24
  additional_ntp_source: $ntp,                  # the lab host, checked by the ntp-synced validation
  olm_operators: [{name: "lvm"}, {name: "nmstate"}],
  ssh_public_key: ($ssh | rtrimstr("\n")),
  pull_secret: ($ps | rtrimstr("\n"))
}' > /tmp/cluster.json

CLUSTER_ID=$(curl -s -X POST $API/clusters -H 'Content-Type: application/json' -d @/tmp/cluster.json | jq -r .id)
rm -f /tmp/cluster.json                         # it contains the pull secret
```

(jq accepts the `#` comments above in a filter; remove them if you copy the JSON elsewhere.)

The fields that decide the topology:

| Topology | `high_availability_mode` | `control_plane_count` | `schedulable_masters` | `platform` |
| --- | --- | --- | --- | --- |
| Single node | `None` | 1 | `true` | `none`: DNS records point at the node |
| Compact, 3 nodes | `Full` | 3 | `true` | `baremetal` with `api_vips` and `ingress_vips` ([docs/03-compact.md](docs/03-compact.md)) |
| 3 control plane nodes + workers | `Full` | 3 | `false` | `baremetal` with VIPs, or `none` with your own load balancer |

With `platform: baremetal`, the cluster runs keepalived and haproxy itself and holds the API and
Ingress VIPs. With `platform: none` (`user_managed_networking: true`), you provide the load balancer
and the DNS records; for an SNO, DNS pointing at the node is enough.

The service validates the definition right away. With no host yet:

```bash
curl -s $API/clusters/$CLUSTER_ID | jq -r '"status: \(.status)", (.validations_info | fromjson
  | to_entries[] | .value[] | select(.status != "success") | "\(.status) \(.id): \(.message)")'
```
```
status: insufficient
failure sufficient-masters-count: Single-node clusters must have a single control plane node and no workers.
```

### 3. Add manifests (optional)

Any Kubernetes YAML can be added to the installation, base64 encoded. Here a MachineConfig puts
`/var/lib/containers` on the third disk of the VM:

```bash
jq -n --rawfile c manifests/98-var-lib-containers.yaml \
  '{folder: "openshift", file_name: "98-var-lib-containers.yaml", content: ($c | @base64)}' \
| curl -s -X POST $API/clusters/$CLUSTER_ID/manifests -H 'Content-Type: application/json' -d @- | jq -r .file_name
```

### 4. Create the infra-env

The infra-env describes the discovery ISO. The lab has no DHCP, so the network configuration of each
machine goes into the ISO as an nmstate document. The SNO has 4 NICs,
[`nmstate/sno/sno-hub.yaml`](nmstate/sno/sno-hub.yaml) (shortened here):

```yaml
interfaces:
  - name: ens3                          # lab-net: node IP, default route
    type: ethernet
    identifier: mac-address
    mac-address: ba:bb:cc:11:82:20
    ipv4: {enabled: true, dhcp: false, address: [{ip: 10.17.3.10, prefix-length: 24}]}
  - name: ens6                          # rhoso-ctlplane: secondary network
    type: ethernet
    identifier: mac-address
    mac-address: ba:bb:cc:11:85:20
    ipv4: {enabled: true, dhcp: false, address: [{ip: 192.168.122.10, prefix-length: 24}]}
  - name: ens4                          # osp-trunk-network, bond leg
    type: ethernet
    identifier: mac-address
    mac-address: ba:bb:cc:11:83:20
    ipv4: {enabled: false}
  - name: ens5                          # osp-trunk-network, bond leg
    type: ethernet
    identifier: mac-address
    mac-address: ba:bb:cc:11:84:20
    ipv4: {enabled: false}
  - name: bond2                         # active-backup, no IP: VLANs are added after the installation
    type: bond
    link-aggregation: {mode: active-backup, options: {miimon: "100"}, port: [ens4, ens5]}
    ipv4: {enabled: false}
dns-resolver:
  config:
    server: [10.17.3.1]
routes:
  config:
    - destination: 0.0.0.0/0
      next-hop-address: 10.17.3.1
      next-hop-interface: ens3
```

`identifier: mac-address` binds each block to a card by its MAC, whatever name the kernel gives it.
One ISO serves every machine of the cluster, so each nmstate document comes with a `mac_interface_map`:
when a machine boots, the agent looks for its own MAC addresses in these maps and applies the matching
document. The MAC addresses must therefore match the VMs (or the real NICs). The bond has no MAC of
its own and is not in the map:

```bash
jq -n --arg name "${CLUSTER_NAME}_infra-env" --arg cid "$CLUSTER_ID" \
      --rawfile ps "$PULL_SECRET_FILE" --rawfile ssh "$SSH_PUB_KEY_FILE" --rawfile yaml nmstate/sno/sno-hub.yaml '
{
  name: $name,
  cluster_id: $cid,
  openshift_version: "5.0",
  cpu_architecture: "x86_64",
  image_type: "full-iso",
  pull_secret: ($ps | rtrimstr("\n")),
  ssh_authorized_key: ($ssh | rtrimstr("\n")),
  static_network_config: [{
    network_yaml: $yaml,
    mac_interface_map: [
      {mac_address: "ba:bb:cc:11:82:20", logical_nic_name: "ens3"},
      {mac_address: "ba:bb:cc:11:83:20", logical_nic_name: "ens4"},
      {mac_address: "ba:bb:cc:11:84:20", logical_nic_name: "ens5"},
      {mac_address: "ba:bb:cc:11:85:20", logical_nic_name: "ens6"}
    ]
  }]
}' > /tmp/infraenv.json

INFRAENV_ID=$(curl -s -X POST $API/infra-envs -H 'Content-Type: application/json' -d @/tmp/infraenv.json | jq -r .id)
rm -f /tmp/infraenv.json
```

`full-iso` contains the whole RHCOS image (about 1.2 GiB). `minimal-iso` is much smaller and
downloads the rest when the machine boots, which needs network access at that point.

### 5. Download the ISO and boot the machine

```bash
ISO_URL=$(curl -s $API/infra-envs/$INFRAENV_ID/downloads/image-url | jq -r .url)
curl -s "$ISO_URL" -o /var/lib/libvirt/images/discovery-hub-cluster.iso

terraform -chdir=terraform/sno init
terraform -chdir=terraform/sno apply -var iso_path=/var/lib/libvirt/images/discovery-hub-cluster.iso
```

The VM has 24 vCPU, ~94 GiB of RAM, three empty disks and four NICs (`ens3` on `lab-net`, `ens4` and
`ens5` on the Open vSwitch trunk, `ens6` on `rhoso-ctlplane`), and boots from the ISO. On real servers,
this is where you attach the ISO through the BMC (virtual media) or a USB key.

### 6. Watch the host register

About two minutes after the boot, the agent registers. The events tell the story:

```bash
curl -s "$API/events?cluster_id=$CLUSTER_ID" | jq -r '.[] | "\(.event_time[11:19]) \(.message)"'
```
```
09:56:48 Host 76685d13-bf60-4e93-b03c-af6d9b98aa15: Successfully registered
09:56:49 Host sno-hub.hub-cluster.lab.test: updated status from discovering to insufficient (Host cannot be installed due to following failing validation(s): Host couldn't synchronize with any NTP server ...
09:56:54 Cluster validation 'sufficient-masters-count' is now fixed
09:57:53 Host sno-hub: validation 'ntp-synced' is now fixed
09:57:53 Host sno-hub: updated status from insufficient to known (Host is ready to be installed)
09:57:57 Cluster validation 'all-hosts-are-ready-to-install' is now fixed
```

`ntp-synced` failing for the first minute is normal: the clock syncs right after boot. The host
reports its full inventory. A summary (this run used the single-NIC variant,
[`examples/sno-1nic`](examples/sno-1nic/); with 4 NICs, `nics` lists `ens3` to `ens6`):

```bash
curl -s $API/infra-envs/$INFRAENV_ID/hosts | jq '.[] | {id, requested_hostname, role, status,
  inventory: (.inventory | fromjson | {cpus: .cpu.count, memory_gib: (.memory.physical_bytes / 1073741824 | floor),
    disks: [.disks[] | "\(.name) \(.size_bytes / 1e9 | floor) GB"],
    nics: [.interfaces[] | "\(.name) \(.mac_address) \(.ipv4_addresses | join(","))"],
    product: .system_vendor.product_name})}'
```
```json
{
  "id": "76685d13-bf60-4e93-b03c-af6d9b98aa15",
  "requested_hostname": "sno-hub.hub-cluster.lab.test",
  "role": "auto-assign",
  "status": "known",
  "inventory": {
    "cpus": 24,
    "memory_gib": 93,
    "disks": ["sr0 1 GB", "vda 139 GB", "vdb 139 GB", "vdc 139 GB"],
    "nics": ["ens3 ba:bb:cc:11:82:20 10.17.3.10/24"],
    "product": "Standard PC (i440FX + PIIX, 1996)"
  }
}
```

The host name comes from reverse DNS (dnsmasq on the lab host). The validations of a host, failing or not:

```bash
curl -s $API/infra-envs/$INFRAENV_ID/hosts | jq -r '.[].validations_info | fromjson | to_entries[] | .value[]
  | "\(.status) \(.id)"'
```

### 7. Set the role and the installation disk

A new host has the role `auto-assign`, and the service picks the smallest eligible disk to install on.
This VM has three disks of the same size and boots from `vda`, so set it explicitly, with the name and
the role:

```bash
HOST_ID=$(curl -s $API/infra-envs/$INFRAENV_ID/hosts | jq -r '.[0].id')
DISK_ID=$(curl -s $API/infra-envs/$INFRAENV_ID/hosts | jq -r '.[0].inventory | fromjson | .disks[] | select(.name == "vda") | .id')

jq -nc --arg d "$DISK_ID" '{host_name: "sno-hub", host_role: "master", disks_selected_config: [{id: $d, role: "install"}]}' \
| curl -s -X PATCH $API/infra-envs/$INFRAENV_ID/hosts/$HOST_ID -H 'Content-Type: application/json' -d @- \
| jq -r '"\(.requested_hostname) \(.role) \(.installation_disk_path)"'

curl -s $API/clusters/$CLUSTER_ID | jq -r .status
```
```
sno-hub master /dev/vda
ready
```

### 8. Install and follow the progress

```bash
curl -s -X POST $API/clusters/$CLUSTER_ID/actions/install | jq -r .status      # preparing-for-installation

while sleep 30; do
  curl -s $API/clusters/$CLUSTER_ID | jq -r '"\(now | strftime("%T")) \(.status) \(.progress.total_percentage)% \(.status_info)"'
done
```

What happens, as the events show it:

```
09:58:18 Cluster starting to prepare for installation
09:59:04 Host sno-hub: New image status quay.io/openshift-release-dev/ocp-release:5.0.1-x86_64. result: success ...
09:59:15 Host's disk /dev/disk/by-path/pci-0000:00:05.0 is slower than the supported speed, and may cause degraded cluster performance (fdatasync duration: 11 ms)
09:59:49 Host: sno-hub, reached installation stage Starting installation: bootstrap
10:00:47 Host: sno-hub, reached installation stage Waiting for bootkube
10:04:02 Host: sno-hub, reached installation stage Writing image to disk
10:04:09 Host: sno-hub, reached installation stage Writing image to disk: 100%
```

- Preparation: each host pulls the release images, so a registry problem shows up before anything
  is written. The disk speed warning is common on VMs and does not block.
- Installation: there is no separate bootstrap machine. On an SNO, the node runs a temporary
  control plane from the live ISO (bootkube), writes RHCOS to its disk, reboots and becomes the
  final control plane: "bootstrap in place". On a multi-node cluster, one control plane node plays
  the bootstrap role until the two others are up, then reboots and joins them.
- Finalizing: the service waits for the cluster operators, and for the OLM operators requested in
  the definition (`monitored_operators`), to be available.

Per host:

```bash
curl -s $API/infra-envs/$INFRAENV_ID/hosts | jq -r '.[] | "\(.requested_hostname) \(.status) \(.progress.current_stage)"'
```

In this run the cluster was `installed` 31 minutes after the install call.

### 9. Get the credentials

```bash
mkdir -p kube credentials
curl -s "$API/clusters/$CLUSTER_ID/downloads/credentials?file_name=kubeconfig" -o kube/config-hub-cluster
curl -s "$API/clusters/$CLUSTER_ID/downloads/credentials?file_name=kubeadmin-password" -o credentials/pwd-hub-cluster
export KUBECONFIG=$PWD/kube/config-hub-cluster

oc get nodes
oc get clusterversion
```
```
NAME      STATUS   ROLES                         AGE   VERSION
sno-hub   Ready    control-plane,master,worker   23m   v1.36.5
```

`installed` comes a few minutes before the end of the rollout: ClusterVersion can show
`Available=False` while the last operators (monitoring, console) start. Wait for `Available=True`.

The web console is at `https://console-openshift-console.apps.hub-cluster.lab.test`, user `kubeadmin`.

To start again: `scripts/destroy-cluster.sh sno` deletes the VM, the cluster and the infra-env
([docs/06-destroy.md](docs/06-destroy.md) shows the API calls).

## Going further

| Topic | Guide |
| --- | --- |
| Lab setup in detail: networks, Open vSwitch, DNS, NTP, Assisted Installer pod | [00-lab-setup](docs/00-lab-setup.md) |
| Open vSwitch trunk and simulated VLANs, VLAN networks on the SNO | [10-ovs-vlans](docs/10-ovs-vlans.md) |
| More read calls: events, logs, generated install-config, validations | [01-api-basics](docs/01-api-basics.md) |
| The SNO steps with every option | [02-sno](docs/02-sno.md) |
| Compact cluster: 3 nodes, API and Ingress VIPs, bonded NICs, hosts matched by MAC | [03-compact](docs/03-compact.md) |
| Operators: at install time through the API, as manifests, or on a running cluster | [04-operators](docs/04-operators.md) |
| OpenShift AI on SNO, S3 storage | [05-openshift-ai-s3](docs/05-openshift-ai-s3.md) |
| Destroying a cluster | [06-destroy](docs/06-destroy.md) |
| Post-install configuration by profile: image registry, OpenShift AI, operators, S3 | [07-day2](docs/07-day2.md) |
| OpenShift AI on a compact cluster with ODF | [08-compact-odf-ai](docs/08-compact-odf-ai.md) |
| Choosing the OpenShift version, updating the Assisted Installer | [09-openshift-versions](docs/09-openshift-versions.md) |
| Problems met and their fixes | [troubleshooting](docs/troubleshooting.md) |

## Automating it: scripts, configuration, agent skill

The scripts make the calls above. Settings live in [`config/`](config/): `lab.env` for what every
cluster shares (Assisted Installer URL, network, OpenShift version, secrets) and one file per
topology, whose name is the argument the scripts take:

| Topology | File | Deploy script | What you get |
| --- | --- | --- | --- |
| `sno` | `sno.env` | `deploy-sno.sh` | SNO with LVM Storage and NMState |
| `sno-ai` | `sno-ai.env` | `deploy-sno-ai.sh` | SNO with OpenShift AI and S3 storage |
| `compact` | `compact.env` | `deploy-compact.sh` | 3-node cluster with VIPs and bonds |
| `compact-ai` | `compact-ai.env` | `deploy-compact-ai.sh` | 3-node cluster with ODF, OpenShift AI and S3 |

```bash
scripts/preflight.sh sno            # host checks before a deployment
scripts/deploy-sno.sh               # steps 2 to 9 above, then the post-install configuration
scripts/status.sh sno
scripts/destroy-cluster.sh sno
```

Any variable can be set on the command line, for example
`OCP_VERSION=4.22 OLM_OPERATORS=lvm,nmstate,metallb scripts/deploy-sno.sh`.

The skill in [`skills/assisted-installer-lab`](skills/assisted-installer-lab/) lets an AI agent that
supports skills run these scripts, follow them and report, or walk you through the API calls one at
a time. Its [user guide](skills/assisted-installer-lab/README.md) explains how to install it.

## Repository layout

| Path | Content |
| --- | --- |
| `assisted-installer/` | podman pod and its ConfigMap: UI, API, image-service, PostgreSQL |
| `config/` | Lab and topology variables, dnsmasq and chrony snippets for the host |
| `nmstate/` | Static network configuration, one file per node, NICs matched by MAC address |
| `terraform/` | `network`: libvirt networks, pools, Open vSwitch setup. `sno`, `compact`: the VMs |
| `manifests/` | Extra install manifests and the post-install DataScienceCluster |
| `scripts/` | Deploy, post-install, destroy, preflight, status, operator install, image registry, S3 storage, version updates |
| `docs/` | Step-by-step guides |
| `skills/assisted-installer-lab/` | Agent skill |
| `examples/` | Variants, such as an SNO with a single NIC |
| `legacy-2021/` | The 2021 version of this repository (OpenShift 4.8, API v1) |

The 2021 version built the Assisted Installer from source, used API v1, DHCP with static leases and
5-node clusters. This version uses the upstream images, API v2 only and static IPs set by nmstate.
The [2021 README](legacy-2021/README.md) still documents adding workers to an installed cluster.

## KVM notes

- Use machine type `pc` (i440fx). With `q35`, the RHCOS 9.6 kernel leaves the virtio NICs in D3cold.
  With `pc`, enable ACPI explicitly: `features = { acpi = true, apic = {} }`. OpenShift 5.0 (RHCOS 10.2)
  installs on the same VMs.
- The libvirt provider 0.9.x only starts a domain that has `running = true`.
- The host must serve NTP to the lab network, or hosts stay `insufficient` on `ntp-synced`.
- Keep `OS_IMAGES` in the Assisted Installer ConfigMap short: one failed ISO download at startup
  stops the image-service.

More in [docs/troubleshooting.md](docs/troubleshooting.md).

## References

- [assisted-service](https://github.com/openshift/assisted-service) and its [API definition](https://github.com/openshift/assisted-service/blob/master/swagger.yaml)
- [Running the Assisted Installer with podman](https://github.com/openshift/assisted-service/tree/master/deploy/podman)
- [nmstate](https://nmstate.io/)
- [libvirt Terraform provider](https://registry.terraform.io/providers/dmacvicar/libvirt/latest/docs)
- [Installing OpenShift with the Assisted Installer](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/html/installing_on-premise_with_assisted_installer/)
