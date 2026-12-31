# Assisted Installer on premise deep dive

This repository teaches how the OpenShift Assisted Installer works by using it, on premise, through
its REST API. One Linux host runs everything: KVM virtual machines play the bare metal servers,
the Assisted Installer runs in podman, and you drive it with `curl`. With real servers, only the way
the machines boot changes.

You will install a Single Node OpenShift cluster call by call, then configure it after the
installation. The scripts in [`scripts/`](scripts/) do the same in one command once you know the steps.

The second guide of the repository, [`ztp/`](ztp/README.md), starts from there: the SNO becomes a hub
(Red Hat Advanced Cluster Management, OpenShift GitOps) that installs and configures other clusters from Git,
with GitOps Zero Touch Provisioning, up to OpenShift AI workloads.

## How to read this guide

The guide mixes two kinds of sections, and you can tell them apart by their title:

- **Step N.** sections are actions. Each one says in a sentence what it does, gives the commands to
  run, and shows what you should see. Run them in order, from Step 1 to Step 18.
- **How it works** sections explain what the steps do and why. Read them to understand, skip them to
  go fast: no command in them is needed for the installation.

Commands run as root on the host, from the root of the repository.

| Part | Steps | You get |
| --- | --- | --- |
| [1. Prepare the host](#1-prepare-the-host) | [1](#step-1-install-the-packages) Install the packages · [2](#step-2-get-the-repository-the-pull-secret-and-an-ssh-key) Repository, pull secret, SSH key · [3](#step-3-create-the-networks-and-the-storage-pools) Networks and pools · [4](#step-4-configure-dns-and-ntp) DNS and NTP · [5](#step-5-run-the-preflight-check) Preflight | A host ready to run VMs |
| [2. What we are going to build](#2-what-we-are-going-to-build) | (explanation only) | The target in mind |
| [3. The Assisted Installer](#3-the-assisted-installer) | [6](#step-6-start-the-assisted-installer) Start it · [7](#step-7-load-the-lab-variables-and-explore-the-api) Load the variables, explore the API | The installer running |
| [4. Configure a cluster](#4-configure-a-cluster) | [8](#step-8-create-the-cluster) Create the cluster · [9](#step-9-add-an-extra-manifest-optional) Extra manifest · [10](#step-10-create-the-infra-env) Create the infra-env | A cluster waiting for its machine |
| [5. Deploy the cluster](#5-deploy-the-cluster) | [11](#step-11-boot-the-machine) Boot the machine · [12](#step-12-wait-for-the-host-to-register) Wait for registration · [13](#step-13-set-the-name-role-and-installation-disk) Name, role, disk · [14](#step-14-start-the-installation) Install · [15](#step-15-get-the-credentials) Credentials | A running cluster |
| [6. Day 2](#6-day-2-after-the-installation) | [16](#step-16-check-that-the-installation-is-over) Check · [17](#step-17-enable-the-internal-image-registry) Image registry · [18](#step-18-add-a-vlan-network-on-the-bond) VLAN network | A cluster ready to use |
| [7. Further reading](#7-further-reading) | | |

---

## 1. Prepare the host

The host plays the data center: it provides the networks the machines plug into, the DNS and time
servers they need, and the disks of the virtual machines. This part is done once.

### Step 1. Install the packages

```bash
dnf install -y libvirt qemu-kvm openvswitch podman jq curl openssl python3-pyyaml bind-utils coreos-installer
dnf config-manager addrepo --from-repofile=https://rpm.releases.hashicorp.com/fedora/hashicorp.repo
dnf install -y terraform
systemctl enable --now libvirtd openvswitch
```

Terraform comes from the HashiCorp repository. Install the OpenShift client `oc` from the
[mirror](https://mirror.openshift.com/pub/openshift-v4/x86_64/clients/ocp/stable/) into
`/usr/local/bin`. Open vSwitch is only needed for the 4-NIC machine of this guide. Expected:
`terraform version` and `oc version --client` print a version.

The host needs about 32 cores, 128 GiB of RAM and 300 GiB free in `/var/lib/libvirt/images` for the
lab as described. The installer's minimum for this cluster is lower (5 cores, 16 GiB): the VM size,
24 vCPU and ~94 GiB, is a lab choice set in `terraform/sno`.

### Step 2. Get the repository, the pull secret and an SSH key

```bash
git clone https://github.com/latouchek/assisted-installer-deepdive.git
cd assisted-installer-deepdive
cp /path/to/pull-secret.txt pull-secret.json     # from https://console.redhat.com/openshift/install/pull-secret
ls ~/.ssh/id_ed25519.pub || ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519
```

Expected: `jq -r '.auths | keys[]' pull-secret.json` lists registries such as `quay.io` and
`registry.redhat.io`. The SSH key lets you log in to the nodes as `core`.

### Step 3. Create the networks and the storage pools

> [!WARNING]
> A stock libvirt installation has a network `default` on `192.168.122.0/24` and often a pool `default`
> on `/var/lib/libvirt/images`. They collide with the lab. Check with `virsh net-list --all` and
> `virsh pool-list --all --details`, and remove them if no VM uses them
> ([docs/00](docs/00-lab-setup.md#1-networks-and-storage-pools)).

```bash
terraform -chdir=terraform/network init
terraform -chdir=terraform/network apply
```

Expected: `virsh net-list` shows `lab-net`, `osp-trunk-network` and `rhoso-ctlplane` active, and
`ovs-vsctl show` shows the bridge `ovsbr0` with ports `trunk0`, `vlan20` to `vlan25` and `external0`.

The host addresses on the VLAN ports are lost at each reboot. To have them back automatically:

```bash
sed "s|@REPO@|$PWD|" terraform/network/lab-ovs.service > /etc/systemd/system/lab-ovs.service
systemctl daemon-reload && systemctl enable --now lab-ovs.service
```

### Step 4. Configure DNS and NTP

```bash
cp config/dnsmasq-ocp.conf /etc/dnsmasq.d/ocp.conf && systemctl restart dnsmasq
cat config/chrony-lab.conf >> /etc/chrony.conf && systemctl restart chronyd
```

Expected: `dig +short @10.17.3.1 api.hub-cluster.lab.test` and
`dig +short @10.17.3.1 test.apps.hub-cluster.lab.test` both answer `10.17.3.10`.

### Step 5. Run the preflight check

```bash
scripts/preflight.sh sno
```

Expected: every line `OK`, except the lines about the Assisted Installer, which you start in Step 6.
Each `KO` line says what to fix.

### How it works: the lab networks

The VMs plug into three libvirt networks:

| Network | What it is | In this guide |
| --- | --- | --- |
| `lab-net` | NAT, `10.17.3.0/24`, no DHCP | The machine network: node address, API, applications |
| `osp-trunk-network` | The Open vSwitch bridge `ovsbr0`, carrying VLANs 20 to 25 | Two bonded NICs of the node, for VLAN networks after the installation |
| `rhoso-ctlplane` | NAT, `192.168.122.0/24` | A secondary NIC of the node |

A real server is wired to a switch that carries several VLANs on one cable (a trunk). A single host
has no switch, so Open vSwitch plays it: `terraform/network/setup-ovs.sh`, run by Step 3, creates a
trunk, one port per VLAN where the host has the address `10.<vlan>.0.1/24`, and a flat port
`10.0.0.1/24`. [docs/10-ovs-vlans.md](docs/10-ovs-vlans.md) explains each command.

OpenShift needs DNS names before it is installed: `api` and `api-int` for the Kubernetes API, `*.apps`
for the application routes. dnsmasq on the host serves them. Every node must also have the right
time, so chronyd on the host serves NTP to the lab.

Two KVM details matter. The VMs use the machine type `pc` (i440fx): with `q35`, the RHCOS 9.6 kernel
leaves the virtio NICs powered off. With `pc`, ACPI must be enabled explicitly in Terraform. And the
libvirt Terraform provider 0.9.x only starts a domain that has `running = true`.

---

## 2. What we are going to build

There is no step in this part: it describes the target.

A Single Node OpenShift (SNO) is one machine that is at the same time the control plane (the API and
the cluster services) and the worker (the applications). It is the smallest OpenShift, and the
installation steps are those of a larger cluster.

```
                                  host (10.17.3.1: gateway, DNS, NTP)
 ┌──────────────────────────────────────────────────────────────────────────────────┐
 │  Assisted Installer (podman)   API :8090   UI :8080   image-service :8888        │
 │                                                                                  │
 │  lab-net 10.17.3.0/24 ─────────────── ens3   10.17.3.10    api, api-int, *.apps  │
 │                                       ┌──────────────────┐                       │
 │  osp-trunk-network (ovsbr0) ── ens4 ──┤ sno-hub          │                       │
 │      VLANs 20-25            ── ens5 ──┤ bond2, no IP     │                       │
 │                                       │ 24 vCPU, 94 GiB  │                       │
 │  rhoso-ctlplane 192.168.122.0/24 ─────┤ ens6 .10         │                       │
 │                                       │ 3 disks x 130 GiB│                       │
 │                                       └──────────────────┘                       │
 └──────────────────────────────────────────────────────────────────────────────────┘
```

| Item | Value | Why |
| --- | --- | --- |
| Cluster | `hub-cluster.lab.test` | The name comes from the original use of this lab: a hub cluster for management tools |
| Node | `sno-hub`, `10.17.3.10` on `ens3` | Static address: the lab has no DHCP, so the network configuration is given to the installer |
| `ens4` + `ens5` | Bonded as `bond2`, active-backup, no IP, on the VLAN trunk | Not used by the installation. VLAN networks are added on top of the bond after it (Step 18) |
| `ens6` | `192.168.122.10` on `rhoso-ctlplane` | A second, separate network (named after an OpenStack on OpenShift use case) |
| Disks | `vda` system, `vdb` LVM Storage (persistent volumes), `vdc` `/var/lib/containers` | |

A single-NIC variant, [`examples/sno-1nic`](examples/sno-1nic/), needs only `lab-net` and no Open
vSwitch. A three-node cluster is described in [docs/03-compact.md](docs/03-compact.md).

---

## 3. The Assisted Installer

### How it works: discovery first, installation second

Other OpenShift installers generate an installation and run it. The Assisted Installer first
discovers the machines. You boot each machine from a discovery ISO, and an agent on that ISO reports
what the machine has: CPUs, memory, disks, network cards, which hosts it can reach, whether DNS and
time are right. The service compares that with the cluster you described, and installs only when
everything matches.

Three objects carry this:

- the **cluster**: what you want (name, version, topology, networks), created in Step 8;
- the **infra-env**: how the machines boot (the discovery ISO, with your SSH key and the network
  configuration of each machine), created in Step 10;
- the **host**: a machine that booted the ISO and registered, from Step 12.

The **validations** measure the gap between the cluster and its hosts: enough CPU and memory, a usable
disk, DNS names that resolve, a synchronized clock. When the gap is closed, the cluster is `ready`.
Nothing is written to the disks before you start the installation: a machine can boot the ISO, be
examined and be thrown away at no cost.

```
  you: curl, or the UI on :8080
          │
          ▼
  ┌──────────────────── podman pod "assisted-installer" ────────────────────┐
  │  assisted-service :8090   REST API, validations, installation logic     │
  │  PostgreSQL               the clusters, infra-envs and hosts            │
  │  image-service :8888      builds the discovery ISO of each infra-env    │
  └──────────────▲───────────────────────────────────────┬──────────────────┘
                 │ inventory, checks, progress           │ discovery ISO
  ┌──────────────┴───────────────────────────────────────▼──────────────────┐
  │  machine booted on the ISO: RHCOS live system + discovery agent         │
  └─────────────────────────────────────────────────────────────────────────┘
```

The discovery ISO is a live RHCOS system (RHCOS: Red Hat Enterprise Linux CoreOS, the operating
system of OpenShift nodes). The image-service builds one per infra-env by adding its settings to a
generic RHCOS ISO, as an ignition file (the first-boot configuration format of RHCOS). When the
installation starts, the same agent writes RHCOS to the disk and reboots the machine.

Red Hat runs the Assisted Installer as a service on console.redhat.com; the same open source service
runs here. The Agent-based Installer is that service embedded in the ISO, for sites without access to
a central installer.

### Step 6. Start the Assisted Installer

```bash
scripts/ai-pod.sh up        # = cd assisted-installer && podman play kube --configmap configmap.yml pod.yml
```

The image-service downloads the RHCOS ISOs before it answers, which takes a few minutes. Expected,
once it is done:

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8888/health    # 200
curl -s -o /dev/null -w '%{http_code}\n' http://10.17.3.1:8090/ready     # 200
scripts/preflight.sh sno                                                 # no KO left
```

Open the UI, `http://<host>:8080`, next to your terminal: every call of the next steps shows up there.

### Step 7. Load the lab variables and explore the API

The commands of the next steps use the variables of `config/`. Load them in every new shell:

```bash
source config/lab.env && source config/sno.env
echo $API          # http://10.17.3.1:8090/api/assisted-install/v2
```

Ask the service what it can install:

```bash
curl -s $API/openshift-versions | jq -r 'to_entries[] | "\(.key)\(if .value.default then " (default)" else "" end)"'
```
```
4.22.27
5.0.6 (default)
```

`OCP_VERSION` in `config/lab.env` picks the version (default `5.0`). The outputs of this guide come
from a run with `export OCP_VERSION=5.0`. Two more questions you can ask:

```bash
curl -s $API/supported-operators | jq -c .                 # operators it can install with the cluster
curl -s "$API/support-levels/features?openshift_version=$OCP_VERSION&cpu_architecture=x86_64" | jq -c .features
```

### How it works: the Assisted Installer pod

`assisted-installer/configmap.yml` configures the service. `OS_IMAGES` lists the RHCOS ISO of each
OpenShift version; the image-service downloads all of them at startup, and one failed download stops
it, so the list stays short. `RELEASE_IMAGES` lists the OpenShift releases that can be installed.

The pod has no persistent volume, on purpose: the upstream images change often, and each start is a
clean install that pulls the newest images. Stopping the pod forgets every cluster it holds (the VMs
keep running). `scripts/update-ai-versions.sh` refreshes both lists to the latest releases
([docs/09-openshift-versions.md](docs/09-openshift-versions.md)).

---

## 4. Configure a cluster

Configuring means describing the cluster and preparing the ISO the machine will boot from. Nothing
runs on a machine yet.

### Step 8. Create the cluster

```bash
jq -n --arg name "$CLUSTER_NAME" --arg version "$OCP_VERSION" --arg domain "$BASE_DOMAIN" \
      --arg cidr "$MACHINE_CIDR" --arg ntp "$NTP_SOURCE" \
      --rawfile ps "$PULL_SECRET_FILE" --rawfile ssh "$SSH_PUB_KEY_FILE" '
{
  name: $name,                                   # hub-cluster
  openshift_version: $version,
  base_dns_domain: $domain,                      # lab.test: the API is api.hub-cluster.lab.test
  high_availability_mode: "None",                # these three lines make it a single node
  control_plane_count: 1,
  schedulable_masters: true,
  platform: {type: "none"},                      # no virtual IPs: DNS points at the node
  user_managed_networking: true,
  network_type: "OVNKubernetes",
  cluster_networks: [{cidr: "172.20.0.0/16", host_prefix: 23}],   # pod addresses
  service_networks: [{cidr: "172.31.0.0/16"}],                    # service addresses
  machine_networks: [{cidr: $cidr}],                              # node addresses: 10.17.3.0/24
  additional_ntp_source: $ntp,                   # the host
  olm_operators: [{name: "lvm"}, {name: "nmstate"}],             # LVM Storage, NMState
  ssh_public_key: ($ssh | rtrimstr("\n")),
  pull_secret: ($ps | rtrimstr("\n"))
}' > /tmp/cluster.json

CLUSTER_ID=$(curl -s -X POST $API/clusters -H 'Content-Type: application/json' -d @/tmp/cluster.json | jq -r .id)
rm -f /tmp/cluster.json                          # it contains the pull secret
echo $CLUSTER_ID
```

Expected: a UUID. `null` means the request failed: run the `curl` again without `| jq -r .id` to
read the error. Then:

```bash
curl -s $API/clusters/$CLUSTER_ID | jq -r '"status: \(.status)", (.validations_info | fromjson
  | to_entries[] | .value[] | select(.status != "success") | "\(.status) \(.id): \(.message)")'
```
```
status: insufficient
failure sufficient-masters-count: Single-node clusters must have a single control plane node and no workers.
```

`insufficient` is expected here: the cluster has no machine yet.

### Step 9. Add an extra manifest (optional)

This MachineConfig puts `/var/lib/containers`, where the container images live, on the disk `vdc`:

```bash
jq -n --rawfile c manifests/98-var-lib-containers.yaml \
  '{folder: "openshift", file_name: "98-var-lib-containers.yaml", content: ($c | @base64)}' \
| curl -s -X POST $API/clusters/$CLUSTER_ID/manifests -H 'Content-Type: application/json' -d @- | jq -r .file_name
```

Expected: `98-var-lib-containers.yaml`.

### Step 10. Create the infra-env

The infra-env carries the network configuration of the machine,
[`nmstate/sno/sno-hub.yaml`](nmstate/sno/sno-hub.yaml), and the list of its MAC addresses:

```bash
jq -n --arg name "${CLUSTER_NAME}_infra-env" --arg cid "$CLUSTER_ID" --arg version "$OCP_VERSION" \
      --rawfile ps "$PULL_SECRET_FILE" --rawfile ssh "$SSH_PUB_KEY_FILE" --rawfile yaml nmstate/sno/sno-hub.yaml '
{
  name: $name,
  cluster_id: $cid,
  openshift_version: $version,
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
echo $INFRAENV_ID
```

Expected: a UUID. The UI now shows the cluster waiting for its host.

### How it works: the cluster definition

The `jq -n ... --rawfile` construction builds the JSON and reads the pull secret and the SSH key from
their files, escaping them correctly; jq accepts the `#` comments inside the filter. The lab adds its
networks, its NTP server and two operators to the required fields. The operators are installed with
the cluster: LVM Storage turns the disk `vdb` into persistent volumes, and NMState lets you change the
node network after the installation ([docs/04-operators.md](docs/04-operators.md)).

Four fields decide the topology. In the API, a control plane node has the role `master`:

| Topology | `high_availability_mode` | `control_plane_count` | `schedulable_masters` | `platform` |
| --- | --- | --- | --- | --- |
| Single node | `None` | 1 | `true` | `none`: DNS points at the node |
| Compact, 3 nodes | `Full` | 3 | `true` | `baremetal`, with `api_vips` and `ingress_vips` ([docs/03](docs/03-compact.md)) |
| 3 control plane nodes + workers | `Full` | 3 | `false` | `baremetal` with virtual IPs, or `none` with your own load balancer |

With `platform: baremetal`, the cluster holds two virtual IPs itself (keepalived), one for the API and
one for the applications. With `platform: none`, you provide the load balancer and the DNS; for one
node, DNS pointing at it is enough.

### How it works: the network configuration in the ISO

The lab has no DHCP, so the ISO must carry the network configuration of the machine, written for
nmstate, the declarative network tool of RHCOS. The file of this machine, shortened:

```yaml
interfaces:
  - name: ens3                          # lab-net: node address, default route
    type: ethernet
    identifier: mac-address
    mac-address: ba:bb:cc:11:82:20
    ipv4: {enabled: true, dhcp: false, address: [{ip: 10.17.3.10, prefix-length: 24}]}
  - name: ens6                          # rhoso-ctlplane
    type: ethernet
    identifier: mac-address
    mac-address: ba:bb:cc:11:85:20
    ipv4: {enabled: true, dhcp: false, address: [{ip: 192.168.122.10, prefix-length: 24}]}
  - name: ens4                          # trunk, bond member
    type: ethernet
    identifier: mac-address
    mac-address: ba:bb:cc:11:83:20
    ipv4: {enabled: false}
  - name: ens5                          # trunk, bond member
    type: ethernet
    identifier: mac-address
    mac-address: ba:bb:cc:11:84:20
    ipv4: {enabled: false}
  - name: bond2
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

`identifier: mac-address` ties each block to a network card by its MAC address, whatever name the
kernel gives the card. One ISO serves every machine of a cluster, so each nmstate document comes with
a `mac_interface_map`: at boot, the agent finds its own MAC addresses in a map and applies that
document. The MAC addresses must match the VMs (`terraform/sno`) or the real cards. The bond has no
MAC address of its own and is not in the map.

`full-iso` contains the whole live system (about 1.2 GiB); `minimal-iso` is small and downloads the
rest at boot. Each change to the infra-env (`PATCH`) rebuilds the ISO, so download it after the last
change. To debug a machine that never shows up, add a console password to the ISO
([docs/02, step 4](docs/02-sno.md)).

---

## 5. Deploy the cluster

### Step 11. Boot the machine

```bash
ISO_URL=$(curl -s $API/infra-envs/$INFRAENV_ID/downloads/image-url | jq -r .url)
curl -s "$ISO_URL" -o /var/lib/libvirt/images/discovery-hub-cluster.iso

terraform -chdir=terraform/sno init
terraform -chdir=terraform/sno apply -var iso_path=/var/lib/libvirt/images/discovery-hub-cluster.iso
```

Expected: `virsh list` shows `sno-hub` running. The VM boots from the ISO since its disks are empty.
On real servers, this is where you attach the ISO through the BMC (virtual media).

### Step 12. Wait for the host to register

```bash
watch -n10 "curl -s $API/infra-envs/$INFRAENV_ID/hosts | jq -r '.[] | \"\(.requested_hostname) \(.status)\"'"
```

Expected within about two minutes: `sno-hub.hub-cluster.lab.test known`. The host may show
`insufficient` for a minute first, while its clock synchronizes. Leave `watch` with Ctrl-C.

What happened, in the events of the cluster:

```bash
curl -s "$API/events?cluster_id=$CLUSTER_ID" | jq -r '.[] | "\(.event_time[11:19]) \(.message)"'
```
```
11:14:10 Host 42e34e57-4c36-41d9-ae7e-959f71bdc23f: Successfully registered
11:14:11 Host sno-hub.hub-cluster.lab.test: updated status from discovering to insufficient (Host cannot be installed due to following failing validation(s): Host couldn't synchronize with any NTP server ...
11:14:14 Cluster validation 'sufficient-masters-count' is now fixed
11:15:15 Host sno-hub: validation 'ntp-synced' is now fixed
11:15:15 Host sno-hub: updated status from insufficient to known (Host is ready to be installed)
11:15:17 Cluster validation 'all-hosts-are-ready-to-install' is now fixed
```

What the host reported about itself:

```bash
curl -s $API/infra-envs/$INFRAENV_ID/hosts | jq '.[] | {requested_hostname, role, status,
  inventory: (.inventory | fromjson | {cpus: .cpu.count, memory_gib: (.memory.physical_bytes / 1073741824 | floor),
    disks: [.disks[] | "\(.name) \(.size_bytes / 1e9 | floor) GB"],
    nics: [.interfaces[] | "\(.name) \(.mac_address) \(.ipv4_addresses | join(","))"]})}'
```
```json
{
  "requested_hostname": "sno-hub.hub-cluster.lab.test",
  "role": "auto-assign",
  "status": "known",
  "inventory": {
    "cpus": 24,
    "memory_gib": 93,
    "disks": ["sr0 1 GB", "vda 139 GB", "vdb 139 GB", "vdc 139 GB"],
    "nics": [
      "ens3 ba:bb:cc:11:82:20 10.17.3.10/24",
      "ens4 ba:bb:cc:11:83:20 ",
      "ens5 ba:bb:cc:11:84:20 ",
      "ens6 ba:bb:cc:11:85:20 192.168.122.10/24",
      "bond2 ba:bb:cc:11:83:20 "
    ]
  }
}
```

If the host stays `insufficient`, list what fails, and see [When it goes wrong](#when-it-goes-wrong):

```bash
curl -s $API/infra-envs/$INFRAENV_ID/hosts | jq -r '.[].validations_info | fromjson | to_entries[] | .value[]
  | select(.status != "success") | "\(.status) \(.id): \(.message)"'
```

### Step 13. Set the name, role and installation disk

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

A new host has the role `auto-assign`, and the service installs on the smallest eligible disk. This VM
has three disks of the same size and boots from `vda`, so the step sets it.

### Step 14. Start the installation

```bash
curl -s -X POST $API/clusters/$CLUSTER_ID/actions/install | jq -r .status      # preparing-for-installation

while sleep 30; do
  curl -s $API/clusters/$CLUSTER_ID | jq -r '"\(now | strftime("%T")) \(.status) \(.progress.total_percentage)% \(.status_info)"'
done
```

Expected: `preparing-for-installation`, then `installing`, `finalizing`, and about 32 minutes later
`installed 100%`. Leave the loop with Ctrl-C.

### Step 15. Get the credentials

```bash
mkdir -p kube credentials
curl -s "$API/clusters/$CLUSTER_ID/downloads/credentials?file_name=kubeconfig" -o kube/config-hub-cluster
curl -s "$API/clusters/$CLUSTER_ID/downloads/credentials?file_name=kubeadmin-password" -o credentials/pwd-hub-cluster
export KUBECONFIG=$PWD/kube/config-hub-cluster
oc get nodes
```
```
NAME      STATUS   ROLES                         AGE   VERSION
sno-hub   Ready    control-plane,master,worker   33m   v1.36.5
```

The web console is `https://console-openshift-console.apps.hub-cluster.lab.test`, user `kubeadmin`,
password in `credentials/pwd-hub-cluster`.

### How it works: validations and states

The validations are grouped by category:

| Level | Category | Examples |
| --- | --- | --- |
| host | hardware | `has-min-cpu-cores`, `has-memory-for-role`, `has-min-valid-disks`, `sufficient-installation-disk-speed` |
| host | network | `belongs-to-machine-cidr`, `api-domain-name-resolved-correctly`, `apps-domain-name-resolved-correctly`, `ntp-synced` |
| host | operators | one per operator: `lvm-requirements-satisfied`, `nmstate-requirements-satisfied`... |
| cluster | configuration, network, hosts | `pull-secret-set`, `no-cidrs-overlapping`, `sufficient-masters-count`, `all-hosts-are-ready-to-install` |

A host goes `discovering` (registered, inventory being collected), then `insufficient` while a
validation fails, then `known` when all pass. The cluster is `insufficient` until its hosts are known,
then `ready`. The host name came from reverse DNS; Step 13 shortens it. The inventory in Step 12 shows
that the network configuration of the ISO was applied before registration: the four cards and the
bond have the addresses of the nmstate file. [docs/01-api-basics.md](docs/01-api-basics.md) lists every state.

### How it works: the installation

The installation has three phases:

1. **Preparation**: the host pulls the release images. A registry or pull secret problem shows up
   here, before anything is written.
2. **Installation**: on a single node there is no separate bootstrap machine. The node runs a
   temporary control plane from the live system (bootkube), writes RHCOS to `vda`, reboots on it and
   becomes the final control plane ("bootstrap in place"). On a multi-node cluster, one control plane
   node plays the bootstrap role until the two others are up, then joins them.
3. **Finalizing**: the service waits for the cluster operators and the operators requested in the
   definition. With OpenShift AI, this phase can stay at 80% for up to 25 minutes.

From the events of a 5.0.1 run:

```
09:59:15 Host's disk /dev/disk/by-path/pci-0000:00:05.0 is slower than the supported speed, and may cause degraded cluster performance (fdatasync duration: 11 ms)
09:59:49 Host: sno-hub, reached installation stage Starting installation: bootstrap
10:00:47 Host: sno-hub, reached installation stage Waiting for bootkube
10:04:02 Host: sno-hub, reached installation stage Writing image to disk
10:04:09 Host: sno-hub, reached installation stage Writing image to disk: 100%
```

The disk speed warning is common on VMs and does not block. The node runs RHCOS 10.2 at the end: the
installed system comes from the OpenShift release, not from the discovery ISO (RHCOS 9.8 for 5.0 at
the time).

### When it goes wrong

| Symptom | Usual cause | See |
| --- | --- | --- |
| The host never registers | Network configuration not applied: the MAC addresses of the nmstate file differ from the VM | [troubleshooting](docs/troubleshooting.md#virtual-machines-libvirt-provider-v09x), console password ([docs/02](docs/02-sno.md)) |
| `insufficient` on `ntp-synced` for more than a few minutes | The host does not serve NTP to the lab | [Step 4](#step-4-configure-dns-and-ntp) |
| `api-domain-name-resolved-correctly` or `apps-...` fails | DNS records missing | [Step 4](#step-4-configure-dns-and-ntp) |
| The image-service container exits at startup | One ISO of `OS_IMAGES` could not be downloaded | [troubleshooting](docs/troubleshooting.md#assisted-installer-pod) |
| The machine boots the ISO again after the disk write | Boot order, or the installation disk is not the boot disk | [troubleshooting](docs/troubleshooting.md#installation) |

To start again: `scripts/destroy-cluster.sh sno` removes the VM and its disks, the cluster and the
infra-env in the service, the ISO and the kubeconfig. `scripts/deploy-sno.sh` runs Steps 8 to 17 in
one command.

---

## 6. Day 2: after the installation

The installer stops once OpenShift runs. What the cluster needs next (an image registry, networks,
operators) is called day 2. `scripts/day2.sh` does Steps 16 and 17 for the profile of the cluster, after an update to the latest
recommended version.

### Step 16. Check that the installation is over

```bash
oc get clusterversion
oc get co | awk 'NR==1 || $3!="True" || $4!="False" || $5!="False"'
```

Expected: the cluster version `AVAILABLE True`, `PROGRESSING False`, and only the header line for the
cluster operators. If not, wait a few minutes and check again.

> [!NOTE]
> `installed` in the Assisted Installer comes a few minutes before the end of the rollout. If the
> installation crossed midnight UTC, a failed image pruner job keeps `image-registry` `Degraded` for 24
> hours: delete the job ([troubleshooting](docs/troubleshooting.md)). On a single node, a change of the
> cluster configuration restarts the only API server, and `oc` gets `connection refused` for a minute.

Then, once the deployment is over, update the cluster to the latest recommended version of its channel:
the Assisted Installer installs the release of its configmap, often a few z-streams behind. This is a
separate operation (`DAY2_UPDATE=latest` makes `day2.sh` run it first):

```bash
scripts/update-cluster.sh sno-hub
```

```text
14:06:58 hub-cluster: version 5.0.1, channel stable-5.0, target 5.0.4
14:06:58 Update 5.0.1 -> 5.0.4 started (SNO: the API is down while the node reboots)
15:02:29 OK: update to 5.0.4 completed (ClusterVersion history)
```

About an hour on a single node ([docs/07-day2.md](docs/07-day2.md#0-update-to-the-latest-recommended-version)).

### Step 17. Enable the internal image registry

```bash
scripts/registry-setup.sh
```

Expected: `OK: image registry deployed` and the route of the registry. The manual commands are in
[docs/07-day2.md, step 3](docs/07-day2.md#3-internal-image-registry-with-persistent-storage).

On bare metal the image registry has no storage and is disabled, so builds and image pushes do not
work. The script creates a 20 GiB volume on LVM Storage, makes `lvms-vg1` the default storage class if
there is none, enables the registry with one replica (the volume can be mounted by only one pod) and
exposes it with a route.

### Step 18. Add a VLAN network on the bond

```bash
oc apply -f - <<EOF
apiVersion: nmstate.io/v1
kind: NodeNetworkConfigurationPolicy
metadata:
  name: bond2-vlan21
spec:
  desiredState:
    interfaces:
      - name: bond2.21
        type: vlan
        state: up
        vlan: {base-iface: bond2, id: 21}
        ipv4:
          enabled: true
          dhcp: false
          address: [{ip: 10.21.0.10, prefix-length: 24}]
EOF
oc get nncp bond2-vlan21
ping -c3 10.21.0.10
```
```
NAME           STATUS      REASON
bond2-vlan21   Available   SuccessfullyConfigured
64 bytes from 10.21.0.10: icmp_seq=1 ttl=64 time=0.624 ms
64 bytes from 10.21.0.10: icmp_seq=2 ttl=64 time=0.226 ms
64 bytes from 10.21.0.10: icmp_seq=3 ttl=64 time=0.190 ms
```

The NMState operator, installed with the cluster, creates the interface `bond2.21` on the node. Its
frames leave tagged with VLAN 21, cross the Open vSwitch trunk, and reach the host port of that VLAN,
`10.21.0.1`. [docs/10-ovs-vlans.md](docs/10-ovs-vlans.md) shows the path, and how to use these VLANs
for pods and virtual machines.

### Going further after day 2

| Topic | Guide |
| --- | --- |
| Install operators with the cluster, as manifests, or on a running cluster | [docs/04-operators.md](docs/04-operators.md) |
| OpenShift AI on SNO, S3 object storage | [docs/05-openshift-ai-s3.md](docs/05-openshift-ai-s3.md) |
| Every day-2 step by profile, with its manual commands | [docs/07-day2.md](docs/07-day2.md) |

### How it works: automating it all

The scripts make the calls of Steps 8 to 17. Each topology has a file in [`config/`](config/), and its
name is the argument of the scripts:

| Topology | Deploy script | What you get |
| --- | --- | --- |
| `sno` | `deploy-sno.sh` | This guide: SNO with LVM Storage and NMState |
| `sno-ai` | `deploy-sno-ai.sh` | SNO with OpenShift AI and S3 storage |
| `compact` | `deploy-compact.sh` | Three nodes with virtual IPs and bonded NICs |
| `compact-ai` | `deploy-compact-ai.sh` | Three nodes with ODF, OpenShift AI and S3 storage |
| `sno-okd` | `deploy-sno-okd.sh` | SNO with OKD, the community distribution ([docs/11](docs/11-okd-sno.md)) |
| `sno-okd-ai` | `deploy-sno-okd-ai.sh` | SNO with OKD, LVM Storage (upstream) and Open Data Hub |
| `sno-okd-hub` | `deploy-sno-okd-hub.sh` | OKD 5.0 SNO as the hub of a GitOps ZTP lab with OKD only ([ztp/README.md part 18](ztp/README.md#18-the-same-lab-with-okd)) |
| `sno-hub` | `deploy-sno-hub.sh` | SNO on OpenShift 5.0 sized as a management hub for GitOps ZTP ([docs/12](docs/12-sno-hub.md)) |

```bash
scripts/preflight.sh sno && scripts/deploy-sno.sh && scripts/status.sh sno
OCP_VERSION=4.22 OLM_OPERATORS=lvm,nmstate,metallb scripts/deploy-sno.sh     # any variable can be overridden
```

An AI agent that supports skills can run these scripts for you and report, or walk you through the
calls: [`skills/assisted-installer-lab`](skills/assisted-installer-lab/README.md).

---

## 7. Further reading

In the order of this guide:

| Guide | Content |
| --- | --- |
| [00-lab-setup](docs/00-lab-setup.md) | The host in detail: networks, Open vSwitch, DNS, NTP, the Assisted Installer pod |
| [10-ovs-vlans](docs/10-ovs-vlans.md) | The Open vSwitch trunk and the simulated VLANs |
| [09-openshift-versions](docs/09-openshift-versions.md) | Choosing the OpenShift version, updating the Assisted Installer |
| [01-api-basics](docs/01-api-basics.md) | More API calls: events, logs, generated install-config, every state |
| [02-sno](docs/02-sno.md) | Steps 8 to 15 with every option |
| [03-compact](docs/03-compact.md) | Three nodes: virtual IPs, bonds, several hosts matched by MAC address |
| [04-operators](docs/04-operators.md) | Operators |
| [05-openshift-ai-s3](docs/05-openshift-ai-s3.md), [08-compact-odf-ai](docs/08-compact-odf-ai.md) | OpenShift AI on SNO and on three nodes, S3 storage |
| [07-day2](docs/07-day2.md) | Day 2 by profile |
| [06-destroy](docs/06-destroy.md) | Deleting a cluster with the API |
| [11-okd-sno](docs/11-okd-sno.md) | OKD, the community distribution: release, SCOS boot image, operators that replace the Red Hat ones |
| [12-sno-hub](docs/12-sno-hub.md) | A smaller SNO used as the hub that installs other clusters with GitOps ZTP |
| [13-lab-subnet](docs/13-lab-subnet.md) | Another lab subnet, or lab-net bridged on the LAN: VMs with LAN addresses, clusters spread over several hosts |
| [14-disconnected](docs/14-disconnected.md) | A disconnected lab: mirror registry, RHCOS image server, Git mirror, the VMs kept on the LAN, the hub installed from the mirror |
| [15-web-consoles](docs/15-web-consoles.md) | The web consoles of the lab: every address and login (hub, Fleet management, Argo CD, spokes, OpenShift AI, Quay, Gitea), with screenshots |
| [16-gpu-passthrough](docs/16-gpu-passthrough.md) | A GPU for the SNO: PCI passthrough of an OCuLink GeForce RTX 3070 (vfio-pci, PCIe ASPM), NVIDIA GPU Operator on OpenShift 5.0 |
| [19-card-swap](docs/19-card-swap.md) | Change the graphics card of a node of `hci-cluster`, NVIDIA or AMD: network, node, driver, operator, test |
| [20-one-model-two-cards](docs/20-one-model-two-cards.md) | One model on two different cards of `hci-cluster` with llm-d: settings of the scheduler, measures, failures |
| [21-host-with-ansible](docs/21-host-with-ansible.md) | A fresh Ubuntu Server becomes a host of `hci-cluster` again with `ansible/hci-host.yml`: parts, order, traps |
| [18-compact-three-hosts](docs/18-compact-three-hosts.md) | Plan of `hci-cluster`: one node per host, without ZTP; the Assisted Installer always up to date |
| [17-hermes](docs/17-hermes.md) | Run the lab with an AI agent, Hermes, and a model on your own GPU: skills, block list, long tasks turn by turn |
| [troubleshooting](docs/troubleshooting.md) | Problems met and their fixes |

Repository layout:

| Path | Content |
| --- | --- |
| `assisted-installer/` | The podman pod and its configuration |
| `airgap/` | Services of a disconnected lab (CA, mirror registry, image server, Gitea), image sets and mirror, boundary of the VMs ([docs/14](docs/14-disconnected.md)) |
| `config/` | Lab and topology variables, DNS and NTP snippets for the host |
| `nmstate/` | Network configuration of each node |
| `terraform/` | `network`: libvirt networks, pools, Open vSwitch. `sno`, `compact`: the VMs |
| `manifests/` | Extra installation manifests, day-2 manifests, OKD operators (`okd/`), GPU Operator (`gpu/`) |
| `scripts/` | Deploy, day 2, destroy, preflight, status, operators, registry, S3, versions, host setup for GPU passthrough |
| `docs/` | The guides above |
| `examples/` | Variants: SNO with a single NIC |
| `skills/` | Agent skills: hub (`assisted-installer-lab`), spokes (`ztp-lab`), local registry (`local-registry`), three nodes on three hosts (`hci-cluster`) |
| `legacy-2021/` | The 2021 version (OpenShift 4.8, API v1), which also shows how to add workers to an installed cluster |

References:

- [assisted-service](https://github.com/openshift/assisted-service) and its [API definition](https://github.com/openshift/assisted-service/blob/master/swagger.yaml)
- [Running the Assisted Installer with podman](https://github.com/openshift/assisted-service/tree/master/deploy/podman)
- [nmstate](https://nmstate.io/), [Open vSwitch](https://www.openvswitch.org/), [libvirt Terraform provider](https://registry.terraform.io/providers/dmacvicar/libvirt/latest/docs)
- [Installing OpenShift with the Assisted Installer](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/html/installing_on-premise_with_assisted_installer/)
