# 0. Lab setup: KVM host, network, DNS, NTP, Assisted Installer

Every node of the lab is a KVM virtual machine created by Terraform. The Assisted Installer runs
locally in a podman pod. Nothing here needs console.redhat.com, except to download the pull secret.

```
                         host 10.17.3.1 (gateway, dnsmasq, chronyd)
   ┌──────────────────────────────────────────────────────────────────────┐
   │  podman pod "assisted-installer"                                      │
   │    UI :8080   assisted-service API :8090   image-service :8888   db  │
   │                                                                      │
   │  libvirt network lab-net (NAT, 10.17.3.0/24, no DHCP)                │
   │    ├── sno-hub          10.17.3.10                (SNO)              │
   │    └── compact-master0..2  10.17.3.22-24, VIPs .20/.21 (compact)     │
   └──────────────────────────────────────────────────────────────────────┘
```

## Host requirements

| Item | Value used in this repo |
| --- | --- |
| OS | Any recent Linux with KVM (written on Fedora 44), run as root |
| CPU / RAM | SNO VM: 24 vCPU, ~94 GiB. Compact: 3 × 8 vCPU, 3 × 24 GiB. Compact with ODF + OpenShift AI: 3 × 12 vCPU, 3 × 36 GiB (Terraform variables) |
| Disk | ~400 GiB free in `/var/lib/libvirt/images` (qcow2 grow on demand) |
| Packages | `libvirt qemu-kvm podman terraform jq curl openssl python3-pyyaml bind-utils coreos-installer` + `oc` |
| Secrets | `pull-secret.json` at the repo root ([download](https://console.redhat.com/openshift/install/pull-secret)), an SSH key `~/.ssh/id_ed25519.pub` |

`scripts/preflight.sh <sno|sno-ai|compact|compact-ai>` checks all of this, including the free RAM (`HOST_RAM_GIB`)
and the free space of the pool (`POOL_MIN_FREE_GIB`) the profile needs.

## 1. Network and storage pool

```bash
terraform -chdir=terraform/network init
terraform -chdir=terraform/network apply
```
Creates `lab-net` (NAT, `10.17.3.0/24`, **no DHCP**: every node gets a static IP through nmstate)
and the `images` pool. Skip it if you already have an equivalent network: set `LAB_NETWORK` and
`LIBVIRT_POOL` in `config/lab.env`.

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
