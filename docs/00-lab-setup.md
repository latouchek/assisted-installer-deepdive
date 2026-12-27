# 0. Lab setup: KVM host, network, DNS, NTP, Assisted Installer

Every node of the lab is a KVM virtual machine created by Terraform. The Assisted Installer runs
locally in a podman pod. Nothing here needs console.redhat.com, except to download the pull secret.

```
                         host 10.17.3.1 (gateway, dnsmasq, chronyd)
   ┌──────────────────────────────────────────────────────────────────────────┐
   │  podman pod "assisted-installer"                                          │
   │    UI :8080   assisted-service API :8090   image-service :8888   db      │
   │                                                                          │
   │  lab-net (NAT, 10.17.3.0/24, no DHCP)                                    │
   │    ├── sno-hub ens3        10.17.3.10                 (SNO)              │
   │    └── compact-master0..2  10.17.3.22-24, VIPs .20/.21 (compact)         │
   │  osp-trunk-network (Open vSwitch ovsbr0, VLANs 20-25 + untagged)         │
   │    └── sno-hub ens4 + ens5 = bond2, trunk                                │
   │  rhoso-ctlplane (NAT, 192.168.122.0/24)                                  │
   │    └── sno-hub ens6        192.168.122.10                                │
   └──────────────────────────────────────────────────────────────────────────┘
```

## The short way: discovered and prepared by a script

```bash
scripts/lab-hosts.py discover              # reads this host and those it trusts by SSH; who can do what, with which GPU
scripts/lab-hosts.py prepare               # what is missing on each one; changes nothing
scripts/lab-hosts.py prepare --apply       # does it: packages, KVM, libvirt, pool, Open vSwitch, time, DNS, firewall
scripts/lab-hosts.py prepare --apply --network    # the LAN card into a bridge (a few seconds without network, rolls back by itself)
scripts/lab-hosts.py prepare --apply --gpu        # the GPU to vfio-pci; then reboot that host and run prepare again
```

One address, `<host>` after `prepare`, limits it to that host. The result is in `config/lab-hosts.json` and `config/lab-hosts.env`, not in
Git. Tested on blank Fedora 44 and Ubuntu 26.04 machines. By hand, or to understand each step: the rest of this page.

## Host requirements

| Item | Value used in this repo |
| --- | --- |
| OS | Any recent Linux with KVM (written on Fedora 44), run as root |
| CPU / RAM | SNO VM: 24 vCPU, ~94 GiB. Compact: 3 × 8 vCPU, 3 × 24 GiB. Compact with ODF + OpenShift AI: 3 × 12 vCPU, 3 × 40 GiB (Terraform variables) |
| Disk | ~400 GiB free in `/var/lib/libvirt/images` (qcow2 grow on demand) |
| Packages | `libvirt qemu-kvm openvswitch podman terraform jq curl openssl python3-pyyaml bind-utils coreos-installer` + `oc` |
| Secrets | `pull-secret.json` at the repo root ([download](https://console.redhat.com/openshift/install/pull-secret)), an SSH key `~/.ssh/id_ed25519.pub` |

`scripts/preflight.sh <sno|sno-ai|compact|compact-ai>` checks all of this, including the free RAM (`HOST_RAM_GIB`)
and the free space of the pool (`POOL_MIN_FREE_GIB`) the profile needs.

## 1. Networks and storage pools

`terraform/network` creates what the VMs plug into, once per host:

| Resource | Type | Used by |
| --- | --- | --- |
| `lab-net` | NAT, `10.17.3.0/24`, no DHCP | Machine network of every cluster: node IPs, API, Ingress. Static IPs set by nmstate |
| `osp-trunk-network` | Open vSwitch bridge `ovsbr0`, port groups `vlan-native` (untagged) and `vlan-all` (trunk of VLANs 20-25) | The SNO bond `bond2` (`ens4` + `ens5`): VLAN networks after the installation ([10-ovs-vlans.md](10-ovs-vlans.md)) |
| `rhoso-ctlplane` | NAT, `192.168.122.0/24`, DHCP from `.100` | Secondary NIC of the SNO (`ens6`, static `192.168.122.10`) |
| pool `images` | directory `/var/lib/libvirt/images` | VM disks, discovery ISOs |
| pool `default` | directory `/var/lib/libvirt/default` | |

A stock libvirt installation already has a network `default` on `192.168.122.0/24` (bridge `virbr0`)
and often a pool `default` on `/var/lib/libvirt/images`: they conflict with `rhoso-ctlplane` and the
`images` pool. Check, and remove them if no VM uses them (undefining a pool does not delete its files):

```bash
virsh net-list --all; virsh pool-list --all --details
virsh net-destroy default; virsh net-undefine default
virsh pool-destroy default; virsh pool-undefine default
```

`osp-trunk-network` needs Open vSwitch on the host:

```bash
dnf install -y openvswitch && systemctl enable --now openvswitch
terraform -chdir=terraform/network init
terraform -chdir=terraform/network apply
```

The apply runs `terraform/network/setup-ovs.sh` first: it creates `ovsbr0`, a trunk port, one host
port per VLAN with the IP `10.<vlan>.0.1/24`, and a flat port `external0` (`10.0.0.1/24`).
[10-ovs-vlans.md](10-ovs-vlans.md) explains each command.

The OVS database keeps the bridge and its ports across reboots, but not their IPs nor their link
state: after a reboot the VLAN ports are `DOWN` without address. Run `setup-ovs.sh` again (it is
idempotent), or install the systemd unit that does it at boot:

```bash
sed "s|@REPO@|$PWD|" terraform/network/lab-ovs.service > /etc/systemd/system/lab-ovs.service
systemctl daemon-reload && systemctl enable --now lab-ovs.service
```

If the networks already exist on the host (created by hand or by another Terraform configuration),
skip `terraform/network`: `scripts/preflight.sh` only checks that the networks of the topology
(`LIBVIRT_NETWORKS` in `config/<topology>.env`) are active and that `ovsbr0` exists. Do not
`terraform import` them: the libvirt provider 0.9.7 imports only their ID, and the next apply would
recreate them. A host without Open vSwitch can use the single-NIC SNO of
[`examples/sno-1nic`](../examples/sno-1nic/), which only needs `lab-net`.

`terraform/network/cleanup-ovs.sh` removes what `setup-ovs.sh` created, after `terraform destroy`.

### Another disk for the VM disks

The qcow2 files grow with the cluster, and `/var/lib/libvirt/images` is usually on the root file
system: a full pool pauses the VMs and fills the host. With a free disk or partition, make it a pool
and point the scripts at it (they pass `-var pool=$LIBVIRT_POOL` to terraform; the discovery ISO stays
in `ISO_DIR`):

```bash
mkfs.xfs /dev/sdX1                                   # only on an empty partition: it erases it
mkdir -p /var/lib/libvirt/lab-disks
echo '/dev/sdX1 /var/lib/libvirt/lab-disks xfs defaults 0 0' >> /etc/fstab && mount -a
virsh pool-define-as lab-disks dir --target /var/lib/libvirt/lab-disks
virsh pool-start lab-disks && virsh pool-autostart lab-disks
LIBVIRT_POOL=lab-disks scripts/preflight.sh compact-ai
LIBVIRT_POOL=lab-disks scripts/deploy-compact-ai.sh  # and the same LIBVIRT_POOL for destroy-cluster.sh
```
Or set `LIBVIRT_POOL` in `config/lab.env` once.

## 2. DNS

OpenShift needs `api`, `api-int` and `*.apps` records; the static-IP nodes also need a name.
`config/dnsmasq-ocp.conf` holds the records of both clusters:

```bash
cp config/dnsmasq-ocp.conf /etc/dnsmasq.d/ocp.conf
systemctl restart dnsmasq
dig +short @10.17.3.1 api.hub-cluster.lab.test        # 10.17.3.10
dig +short @10.17.3.1 test.apps.compact.lab.test      # 10.17.3.21
```

| Topology | `api` / `api-int` | `*.apps` |
| --- | --- | --- |
| SNO (`platform: none`) | node IP | node IP |
| Compact (`platform: baremetal`) | API VIP | Ingress VIP |

The nodes ask `10.17.3.1`, where the libvirt dnsmasq of `lab-net` answers and forwards what it does
not know to the host resolver. On the reference host, that resolver (systemd-resolved, global DNS
`127.0.0.1`) asks a host dnsmasq that reads `/etc/dnsmasq.d/ocp.conf`. Any chain that makes
`10.17.3.1` answer these names works.

## 3. NTP

The clusters declare the host as NTP source (`additional_ntp_source`). Without it, the host
validation `ntp-synced` keeps the nodes `insufficient`:

```bash
cat config/chrony-lab.conf >> /etc/chrony.conf     # allow 10.17.3.0/24 + local stratum 10
systemctl restart chronyd
```

## 4. Assisted Installer in podman

```bash
cd assisted-installer
podman play kube --configmap configmap.yml pod.yml
curl -s -o /dev/null -w '%{http_code}\n' http://10.17.3.1:8090/ready     # 200
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8888/health   # 200 once the ISOs are downloaded (~30 s)
curl -s http://10.17.3.1:8090/api/assisted-install/v2/openshift-versions | jq 'keys'
```

Four containers: PostgreSQL, the UI (`http://10.17.3.1:8080`), `assisted-service` (REST API) and
`assisted-image-service` (builds the discovery ISOs).

`scripts/ai-pod.sh up|down|restart` runs the same commands, with `SERVICE_BASE_URL` taken from the lab
subnet of the host ([docs/13-lab-subnet.md](13-lab-subnet.md)).

What to know about `configmap.yml`:

- **No persistent volume, on purpose.** The images are `:latest` and move fast: every
  `podman play kube` starts from an empty database. Stop with `podman play kube --down pod.yml`.
- **`OS_IMAGES`**: the image-service downloads *every* ISO listed there at startup, and a single
  download error is fatal (the pod is `restartPolicy: Never`). Keep the list short (here: x86_64,
  4.21, 4.22, 5.0).
- **`RELEASE_IMAGES`** must match `OS_IMAGES`, with exactly one `"default": true`.
- `SERVICE_BASE_URL` must be reachable from the VMs (`http://10.17.3.1:8090`).
- `AUTH_TYPE: none`: no token needed for the API.

To change versions or take the latest z-streams: `scripts/update-ai-versions.sh`, then restart the pod
([09-openshift-versions.md](09-openshift-versions.md)). Every start pulls the newest Assisted Installer images
(`imagePullPolicy: Always`).

Next: [01-api-basics.md](01-api-basics.md).
