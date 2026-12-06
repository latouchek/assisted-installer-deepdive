# Assisted Installer on premise deep dive

This repository teaches how the OpenShift Assisted Installer works by using it, on premise, through
its REST API. One Linux host runs everything: KVM virtual machines play the bare metal servers,
the Assisted Installer runs in podman, and you drive it with `curl`. With real servers, only the way
the machines boot changes.

By the end you will have installed a Single Node OpenShift cluster call by call, understood what each
call does and how to check it, and configured the cluster after the installation. The scripts in
[`scripts/`](scripts/) then do the same in one command.

You need a Linux host with KVM, about 32 cores and 128 GiB of RAM for the lab as described (less is
possible, see [1.1](#11-requirements)), 300 GiB of free disk, and a Red Hat account for the pull secret.

1. [Prepare the host](#1-prepare-the-host)
2. [What we are going to build](#2-what-we-are-going-to-build)
3. [The Assisted Installer](#3-the-assisted-installer)
4. [Configure a cluster](#4-configure-a-cluster)
5. [Deploy the cluster](#5-deploy-the-cluster)
6. [Day 2: after the installation](#6-day-2-after-the-installation)
7. [Further reading](#7-further-reading)

## 1. Prepare the host

The host plays the data center: it provides the networks the machines plug into, the DNS and time
servers they need, and the disks of the virtual machines. Everything here is done once, as root.

### 1.1 Requirements

| Item | Required for | Check |
| --- | --- | --- |
| Packages: `libvirt qemu-kvm podman terraform jq curl openssl python3-pyyaml bind-utils coreos-installer`, and `oc` | everything | `scripts/preflight.sh` lists what is missing |
| `openvswitch`, service running | the 4-NIC SNO of this guide (not the single-NIC variant) | `systemctl is-active openvswitch` |
| Pull secret from [console.redhat.com](https://console.redhat.com/openshift/install/pull-secret), saved as `pull-secret.json` at the repo root | everything | `jq -r '.auths \| keys[]' pull-secret.json` (registry names only) |
| An SSH key `~/.ssh/id_ed25519.pub` (`ssh-keygen -t ed25519`), to log in to the nodes | everything | `ls ~/.ssh/id_ed25519.pub` |
| RAM and CPU: the SNO VM of this guide has 24 vCPU and ~94 GiB | the SNO | `free -g` |
| ~300 GiB free in `/var/lib/libvirt/images` (the VM disks grow on demand) | the VMs | `df -h /var/lib/libvirt/images` |

The installer's minimum for this SNO is 5 cores and 16 GiB (4 cores and 16 GiB for OpenShift, one more
core for LVM Storage, as reported by the API for 5.0). That leaves little room for applications: the
VM size of this guide is a lab choice, set in `terraform/sno`.

```bash
git clone https://github.com/latouchek/assisted-installer-deepdive.git
cd assisted-installer-deepdive
cp /path/to/pull-secret.txt pull-secret.json
```

### 1.2 Networks and disk pools

The VMs plug into three libvirt networks. Terraform creates them, with the storage pools:

| Network | What it is | In this guide |
| --- | --- | --- |
| `lab-net` | NAT, `10.17.3.0/24`, no DHCP | The machine network: node IP, API, Ingress |
| `osp-trunk-network` | An Open vSwitch bridge, `ovsbr0`, carrying VLANs 20 to 25 | Two bonded NICs of the SNO, for VLAN networks after the installation |
| `rhoso-ctlplane` | NAT, `192.168.122.0/24` | A secondary NIC of the SNO |

A stock libvirt installation has a network and a pool named `default` that collide with these
(same subnet as `rhoso-ctlplane`, same directory as the `images` pool).
[docs/00-lab-setup.md](docs/00-lab-setup.md#1-networks-and-storage-pools) shows how to check and remove them.

```bash
systemctl enable --now openvswitch
terraform -chdir=terraform/network init
terraform -chdir=terraform/network apply
```

The apply also runs `terraform/network/setup-ovs.sh`, which builds the Open vSwitch bridge: a trunk,
one port per VLAN for the host with the address `10.<vlan>.0.1/24`, and a flat port `10.0.0.1/24`.
These addresses are lost at each reboot: install `lab-ovs.service`
([docs/00](docs/00-lab-setup.md#1-networks-and-storage-pools)) or run the script again.
[docs/10-ovs-vlans.md](docs/10-ovs-vlans.md) explains how the simulated VLANs work.

### 1.3 DNS and time

OpenShift needs DNS names before it is installed, and every node must have the correct time. The
host provides both to the lab:

```bash
cp config/dnsmasq-ocp.conf /etc/dnsmasq.d/ocp.conf && systemctl restart dnsmasq
cat config/chrony-lab.conf >> /etc/chrony.conf && systemctl restart chronyd
```

`config/dnsmasq-ocp.conf` resolves, for the cluster `hub-cluster.lab.test`, `api` and `api-int` (the
Kubernetes API) and `*.apps` (every application route) to the node, `10.17.3.10`. Without these
records, the Assisted Installer refuses to install. `config/chrony-lab.conf` lets the lab network use
the host as its NTP server.

### 1.4 Two things to know about KVM

- The VMs use the machine type `pc` (i440fx), not `q35`: with `q35`, the RHCOS 9.6 kernel leaves the
  virtio NICs powered off and the machine never gets its network. With `pc`, ACPI must be enabled
  explicitly in Terraform: `features = { acpi = true, apic = {} }`.
- The libvirt Terraform provider 0.9.x only starts a domain that has `running = true`.

### Checkpoint

```bash
scripts/preflight.sh sno
```

Every line must be `OK`, except those about the Assisted Installer, which you start in part 3.

## 2. What we are going to build

A Single Node OpenShift (SNO): one machine that is at the same time the control plane (the API and
the cluster services) and the worker (the applications). It is the smallest OpenShift, and the
installation steps are the same as for a larger cluster.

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
| `ens4` + `ens5` | Bonded as `bond2`, active-backup, no IP, on the VLAN trunk | Not used by the installation. After it, VLAN networks are added on top of the bond, as on a real server wired to a switch |
| `ens6` | `192.168.122.10` on `rhoso-ctlplane` | A second, separate network (the name comes from an OpenStack on OpenShift use case) |
| Disks | `vda` for the system, `vdb` for LVM Storage (persistent volumes), `vdc` for `/var/lib/containers` | |

A single-NIC variant ([`examples/sno-1nic`](examples/sno-1nic/)) needs only `lab-net` and no Open
vSwitch. A three-node cluster is described in [docs/03-compact.md](docs/03-compact.md).

## 3. The Assisted Installer

### 3.1 How it works

Other OpenShift installers generate an installation and run it. The Assisted Installer first
discovers the machines. You boot each machine from a discovery ISO, and an agent on that ISO reports
what the machine has: CPUs, memory, disks, network cards, which hosts it can reach, whether DNS and
time are right. The service compares that with the cluster you described. Only when everything
matches does it install.

Three objects carry this:

- the **cluster**: what you want (name, version, topology, networks);
- the **infra-env**: how the machines boot (the discovery ISO, with your SSH key and the network
  configuration of each machine);
- the **host**: a machine that booted the ISO and registered.

The **validations** measure the gap between the cluster and its hosts: enough CPU and memory, a usable
disk, DNS names that resolve, a synchronized clock. When the gap is closed, the cluster is `ready`
and you can start the installation. Nothing is written to the disks before that: a machine can boot
the ISO, be examined and be thrown away at no cost.

Red Hat runs the Assisted Installer as a service on console.redhat.com. The same open source service
runs here in podman. The Agent-based Installer is the same service embedded in the ISO, for sites
without network access to a central installer.

### 3.2 The pieces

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

The discovery ISO is a RHCOS live system (RHCOS: Red Hat Enterprise Linux CoreOS, the operating
system of OpenShift nodes). The image-service builds one per infra-env by adding the infra-env
settings to a generic RHCOS ISO, as an ignition file (the first-boot configuration format of RHCOS).
When the installation starts, the same agent writes RHCOS to the disk and reboots the machine.

### 3.3 Run it in podman

```bash
(cd assisted-installer && podman play kube --configmap configmap.yml pod.yml)
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8888/health    # 200 when the ISOs are downloaded
curl -s -o /dev/null -w '%{http_code}\n' http://10.17.3.1:8090/ready     # 200
```

`assisted-installer/configmap.yml` configures the service. Two of its settings matter here:

- `OS_IMAGES` lists the RHCOS ISO of each OpenShift version. The image-service downloads all of them at
  startup, and one failed download stops it: keep the list short.
- `RELEASE_IMAGES` lists the OpenShift releases that can be installed, one of them the default.

The pod has no persistent volume, on purpose: the upstream images change often, and each start is a
clean install that pulls the newest images. Stopping the pod forgets every cluster it holds (the VMs
keep running). `scripts/update-ai-versions.sh` refreshes both lists to the latest releases
([docs/09-openshift-versions.md](docs/09-openshift-versions.md)).

Open the UI, `http://<host>:8080`, next to your terminal: every API call of the next parts shows up there.

### 3.4 First calls

The API is under `/api/assisted-install/v2`. Load the lab variables so that the commands can be pasted
as they are:

```bash
source config/lab.env && source config/sno.env
echo $API                          # http://10.17.3.1:8090/api/assisted-install/v2

curl -s $API/openshift-versions | jq -r 'to_entries[] | "\(.key)\(if .value.default then " (default)" else "" end)"'
```
```
4.21.42 (default)
4.22.22
5.0.1
```

`OCP_VERSION` in `config/lab.env` picks the version (default `4.21`). The outputs in this guide come
from a run with `OCP_VERSION=5.0`. What else the service offers:

```bash
curl -s $API/supported-operators | jq -c .                 # operators it can install with the cluster
curl -s "$API/support-levels/features?openshift_version=$OCP_VERSION&cpu_architecture=x86_64" | jq -c .features
```

### Checkpoint

The service answers, lists versions, and the UI shows an empty cluster list. `scripts/preflight.sh sno`
now has no `KO`.

## 4. Configure a cluster

Configuring means describing the cluster and building the ISO the machine will boot from. Nothing
runs on a machine yet.

### 4.1 The cluster definition

The minimum is a name, a domain, a version, the pull secret and the topology. The lab adds its
networks, its NTP server and two operators. The JSON is built with `jq`, which reads the pull secret
and the SSH key from their files and escapes them correctly:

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
echo $CLUSTER_ID                                 # a UUID; "null" means the POST failed: run it without jq -r .id
```

jq accepts the `#` comments inside the filter. The operators are installed with the cluster: LVM
Storage turns the disk `vdb` into persistent volumes, and NMState lets you change the node network
after the installation ([docs/04-operators.md](docs/04-operators.md)).

Four fields decide the topology. In the API, a control plane node has the role `master`:

| Topology | `high_availability_mode` | `control_plane_count` | `schedulable_masters` | `platform` |
| --- | --- | --- | --- | --- |
| Single node | `None` | 1 | `true` | `none`: DNS points at the node |
| Compact, 3 nodes | `Full` | 3 | `true` | `baremetal`, with `api_vips` and `ingress_vips` ([docs/03](docs/03-compact.md)) |
| 3 control plane nodes + workers | `Full` | 3 | `false` | `baremetal` with virtual IPs, or `none` with your own load balancer |

With `platform: baremetal`, the cluster holds two virtual IPs itself (keepalived), one for the API and
one for the applications. With `platform: none`, you provide the load balancer and DNS; for one node,
DNS pointing at it is enough.

The service evaluates the cluster at once. With no machine yet, one validation fails:

```bash
curl -s $API/clusters/$CLUSTER_ID | jq -r '"status: \(.status)", (.validations_info | fromjson
  | to_entries[] | .value[] | select(.status != "success") | "\(.status) \(.id): \(.message)")'
```
```
status: insufficient
failure sufficient-masters-count: Single-node clusters must have a single control plane node and no workers.
```

### 4.2 Extra manifests (optional)

Any Kubernetes YAML can be added to the installation. Here a MachineConfig puts
`/var/lib/containers`, where the container images live, on the disk `vdc`:

```bash
jq -n --rawfile c manifests/98-var-lib-containers.yaml \
  '{folder: "openshift", file_name: "98-var-lib-containers.yaml", content: ($c | @base64)}' \
| curl -s -X POST $API/clusters/$CLUSTER_ID/manifests -H 'Content-Type: application/json' -d @- | jq -r .file_name
```

### 4.3 The infra-env: how the machine boots

The infra-env defines the discovery ISO. Since the lab has no DHCP, the ISO must also carry the
network configuration of the machine, written for nmstate (the declarative network tool of RHCOS):
[`nmstate/sno/sno-hub.yaml`](nmstate/sno/sno-hub.yaml), shortened here:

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
document. The MAC addresses must match the VMs (`terraform/sno`) or the real cards. The bond has no MAC
address of its own and is not in the map:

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

`full-iso` contains the whole live system (about 1.2 GiB); `minimal-iso` is small and downloads the
rest at boot, which needs network access at that moment. Each change to the infra-env (`PATCH`)
rebuilds the ISO: download it after the last change. To debug a machine that never shows up, add a
console password to the ISO ([docs/02, step 4](docs/02-sno.md)).

### Checkpoint

The cluster exists and is `insufficient`, as expected: it has no host yet. The UI shows it, waiting
for its machine.

## 5. Deploy the cluster

### 5.1 Boot the machine

```bash
ISO_URL=$(curl -s $API/infra-envs/$INFRAENV_ID/downloads/image-url | jq -r .url)
curl -s "$ISO_URL" -o /var/lib/libvirt/images/discovery-hub-cluster.iso

terraform -chdir=terraform/sno init
terraform -chdir=terraform/sno apply -var iso_path=/var/lib/libvirt/images/discovery-hub-cluster.iso
```

Terraform creates the VM of [part 2](#2-what-we-are-going-to-build): three empty disks, four NICs with
the MAC addresses of the nmstate file, the ISO in the CD-ROM drive. It boots from the ISO since its
disks are empty. On real servers, this is where you attach the ISO through the BMC (virtual media).

### 5.2 Registration and validations

Within two minutes the agent applies the network configuration and registers the machine. The events
of the cluster show what happens:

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

The host went `discovering` (registered, inventory being collected), `insufficient` (a validation
fails: the clock was not synchronized yet, which is normal for a minute after boot), then `known`
(ready). The name `sno-hub.hub-cluster.lab.test` came from reverse DNS.

What the host reported:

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

The four cards and the bond are there, with the addresses of the nmstate file: the network
configuration was applied before registration. The validations are grouped by category:

| Level | Category | Examples |
| --- | --- | --- |
| host | hardware | `has-min-cpu-cores`, `has-memory-for-role`, `has-min-valid-disks`, `sufficient-installation-disk-speed` |
| host | network | `belongs-to-machine-cidr`, `api-domain-name-resolved-correctly`, `apps-domain-name-resolved-correctly`, `ntp-synced` |
| host | operators | one per operator: `lvm-requirements-satisfied`, `nmstate-requirements-satisfied`... |
| cluster | configuration, network, hosts | `pull-secret-set`, `no-cidrs-overlapping`, `sufficient-masters-count`, `all-hosts-are-ready-to-install` |

When a host or the cluster stays `insufficient`, list what fails:

```bash
curl -s $API/infra-envs/$INFRAENV_ID/hosts | jq -r '.[].validations_info | fromjson | to_entries[] | .value[]
  | select(.status != "success") | "\(.status) \(.id): \(.message)"'
```

### 5.3 Name, role and installation disk

A new host has the role `auto-assign`, and the service installs on the smallest eligible disk. This VM
has three disks of the same size and boots from `vda`, so set it, with the name and the role:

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

### 5.4 Install

```bash
curl -s -X POST $API/clusters/$CLUSTER_ID/actions/install | jq -r .status      # preparing-for-installation

while sleep 30; do
  curl -s $API/clusters/$CLUSTER_ID | jq -r '"\(now | strftime("%T")) \(.status) \(.progress.total_percentage)% \(.status_info)"'
done
```

The cluster goes through three phases:

1. **Preparation**: the host pulls the release images. A registry or pull secret problem shows up
   here, before anything is written.
2. **Installation**: on a single node there is no separate bootstrap machine. The node runs a
   temporary control plane from the live system (bootkube), writes RHCOS to `vda`, reboots on it and
   becomes the final control plane ("bootstrap in place"). On a multi-node cluster, one control plane
   node plays the bootstrap role until the two others are up, then joins them.
3. **Finalizing**: the service waits for the cluster operators and the operators requested in the
   definition. With OpenShift AI, this phase can stay at 80% for up to 25 minutes.

From the events of the 5.0.1 run:

```
09:59:15 Host's disk /dev/disk/by-path/pci-0000:00:05.0 is slower than the supported speed, and may cause degraded cluster performance (fdatasync duration: 11 ms)
09:59:49 Host: sno-hub, reached installation stage Starting installation: bootstrap
10:00:47 Host: sno-hub, reached installation stage Waiting for bootkube
10:04:02 Host: sno-hub, reached installation stage Writing image to disk
10:04:09 Host: sno-hub, reached installation stage Writing image to disk: 100%
```

The disk speed warning is common on VMs and does not block. The installation takes about 32 minutes.

### 5.5 Credentials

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

The web console is `https://console-openshift-console.apps.hub-cluster.lab.test`, user `kubeadmin`.
The node runs RHCOS 10.2: the installed system comes from the release, not from the discovery ISO
(RHCOS 9.8 for 5.0 at the time).

### 5.6 When it goes wrong

| Symptom | Usual cause | See |
| --- | --- | --- |
| The host never registers | Network configuration not applied: MAC addresses of the nmstate file differ from the VM | [troubleshooting](docs/troubleshooting.md#virtual-machines-libvirt-provider-v09x), console password ([docs/02](docs/02-sno.md)) |
| `insufficient` on `ntp-synced` for more than a few minutes | The host does not serve NTP to the lab | [1.3](#13-dns-and-time) |
| `api-domain-name-resolved-correctly` or `apps-...` fails | DNS records missing | [1.3](#13-dns-and-time) |
| The image-service container exits at startup | One ISO of `OS_IMAGES` could not be downloaded | [troubleshooting](docs/troubleshooting.md#assisted-installer-pod) |
| The machine boots the ISO again after the disk write | Boot order, or installation disk is not the boot disk | [troubleshooting](docs/troubleshooting.md#installation) |

### 5.7 Start again, or do it in one command

```bash
scripts/destroy-cluster.sh sno          # VM and disks, cluster and infra-env in the service, ISO, kubeconfig
scripts/deploy-sno.sh                   # parts 4 and 5, then part 6
```

### Checkpoint

`oc get nodes` shows one `Ready` node. `oc get clusterversion` may still show `Available=False` for a
few minutes while the last operators start: that is part 6.

## 6. Day 2: after the installation

The installer stops once OpenShift runs. What the cluster needs next, storage, an image registry,
networks, operators, is day 2. `scripts/day2.sh` does the steps below for the profile of the cluster;
here they are by hand.

### 6.1 Check that the installation is really over

```bash
oc get clusterversion          # AVAILABLE True, PROGRESSING False
oc get co | awk 'NR==1 || $3!="True" || $4!="False" || $5!="False"'     # only the header line
```

`installed` in the Assisted Installer comes a few minutes before the end of the rollout. Two things are
worth knowing ([troubleshooting](docs/troubleshooting.md)):

- If the installation crossed midnight UTC, the daily image pruner job failed and `image-registry`
  stays `Degraded` for 24 hours. Delete the failed job.
- On a single node, any change to the cluster configuration restarts the only API server: `oc` gets
  `connection refused` for a minute. Wait, then check again.

### 6.2 Internal image registry

On bare metal the image registry has no storage and is disabled, so builds and image pushes do not
work. Give it a volume on LVM Storage:

```bash
scripts/registry-setup.sh          # or by hand: docs/07-day2.md, step 3
```

The script creates a 20 GiB volume, makes `lvms-vg1` the default storage class if there is none,
enables the registry with one replica (the volume can be mounted by only one pod) and exposes it with
a route. With ODF, it uses a shared CephFS volume and two replicas.

### 6.3 A VLAN network on the bond

The bond `bond2` has been waiting since the installation. The NMState operator adds a VLAN interface
on it, on VLAN 21, where the host has the address `10.21.0.1`:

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

The frames leave the node tagged with VLAN 21, cross the Open vSwitch trunk, and reach the host port
of that VLAN. [docs/10-ovs-vlans.md](docs/10-ovs-vlans.md) explains the path and how to use these
VLANs for pods and virtual machines.

### 6.4 Operators, OpenShift AI, S3 storage

| Topic | Guide |
| --- | --- |
| Install operators with the cluster, as manifests, or on a running cluster | [docs/04-operators.md](docs/04-operators.md) |
| OpenShift AI on SNO, S3 object storage | [docs/05-openshift-ai-s3.md](docs/05-openshift-ai-s3.md) |
| Every day-2 step by profile, with its manual commands | [docs/07-day2.md](docs/07-day2.md) |

### 6.5 Automating it all

The scripts make the calls of parts 4 to 6. Each topology has a file in [`config/`](config/), and its
name is the argument of the scripts:

| Topology | Deploy script | What you get |
| --- | --- | --- |
| `sno` | `deploy-sno.sh` | This guide: SNO with LVM Storage and NMState |
| `sno-ai` | `deploy-sno-ai.sh` | SNO with OpenShift AI and S3 storage |
| `compact` | `deploy-compact.sh` | Three nodes with virtual IPs and bonded NICs |
| `compact-ai` | `deploy-compact-ai.sh` | Three nodes with ODF, OpenShift AI and S3 storage |

```bash
scripts/preflight.sh sno && scripts/deploy-sno.sh && scripts/status.sh sno
OCP_VERSION=4.22 OLM_OPERATORS=lvm,nmstate,metallb scripts/deploy-sno.sh     # any variable can be overridden
```

An AI agent that supports skills can run these scripts for you and report, or walk you through the
calls: [`skills/assisted-installer-lab`](skills/assisted-installer-lab/README.md).

## 7. Further reading

In the order of this guide:

| Guide | Content |
| --- | --- |
| [00-lab-setup](docs/00-lab-setup.md) | The host in detail: networks, Open vSwitch, DNS, NTP, the Assisted Installer pod |
| [10-ovs-vlans](docs/10-ovs-vlans.md) | The Open vSwitch trunk and the simulated VLANs |
| [09-openshift-versions](docs/09-openshift-versions.md) | Choosing the OpenShift version, updating the Assisted Installer |
| [01-api-basics](docs/01-api-basics.md) | More API calls: events, logs, generated install-config, every state |
| [02-sno](docs/02-sno.md) | Parts 4 and 5 with every option |
| [03-compact](docs/03-compact.md) | Three nodes: virtual IPs, bonds, several hosts matched by MAC address |
| [04-operators](docs/04-operators.md) | Operators |
| [05-openshift-ai-s3](docs/05-openshift-ai-s3.md), [08-compact-odf-ai](docs/08-compact-odf-ai.md) | OpenShift AI on SNO and on three nodes, S3 storage |
| [07-day2](docs/07-day2.md) | Day 2 by profile |
| [06-destroy](docs/06-destroy.md) | Deleting a cluster with the API |
| [troubleshooting](docs/troubleshooting.md) | Problems met and their fixes |

Repository layout:

| Path | Content |
| --- | --- |
| `assisted-installer/` | The podman pod and its configuration |
| `config/` | Lab and topology variables, DNS and NTP snippets for the host |
| `nmstate/` | Network configuration of each node |
| `terraform/` | `network`: libvirt networks, pools, Open vSwitch. `sno`, `compact`: the VMs |
| `manifests/` | Extra installation manifests, day-2 manifests |
| `scripts/` | Deploy, day 2, destroy, preflight, status, operators, registry, S3, versions |
| `docs/` | The guides above |
| `examples/` | Variants: SNO with a single NIC |
| `skills/` | Agent skill |
| `legacy-2021/` | The 2021 version (OpenShift 4.8, API v1), which also shows how to add workers to an installed cluster |

References:

- [assisted-service](https://github.com/openshift/assisted-service) and its [API definition](https://github.com/openshift/assisted-service/blob/master/swagger.yaml)
- [Running the Assisted Installer with podman](https://github.com/openshift/assisted-service/tree/master/deploy/podman)
- [nmstate](https://nmstate.io/), [Open vSwitch](https://www.openvswitch.org/), [libvirt Terraform provider](https://registry.terraform.io/providers/dmacvicar/libvirt/latest/docs)
- [Installing OpenShift with the Assisted Installer](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/html/installing_on-premise_with_assisted_installer/)
