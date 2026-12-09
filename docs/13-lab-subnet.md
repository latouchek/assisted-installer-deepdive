# Another lab subnet, or the lab on the LAN

The guide puts the nodes on `lab-net`, a NAT network of the host: `10.17.3.0/24`, the host `10.17.3.1`
being their gateway, DNS, NTP and Assisted Installer. Two other layouts take a few settings, without
editing the scripts or the nmstate files:

| Layout | When | lab-net | The nodes reach | You reach the consoles from |
| --- | --- | --- | --- | --- |
| Reference | One host, nothing else needed | NAT, `10.17.3.0/24` | the host, the Internet through it | the host |
| Another subnet | `10.17.3.0/24` is taken | NAT, another /24 | the host, the Internet through it | the host |
| On the LAN | Clusters spread over several hosts, consoles opened from a laptop | bridged on the LAN | the LAN, the router, the other hosts and their VMs | any machine of the LAN |

The settings, in `config/local.env` (ignored by git, read first by [config/lab.env](../config/lab.env)):

| Variable | Default | Meaning |
| --- | --- | --- |
| `LAB_SUBNET_PREFIX` | `10.17.3` | First three bytes of lab-net (/24): machine network, node addresses |
| `LAB_HOST_IP` | `<prefix>.1` | This host on lab-net: Assisted Installer (`AI_URL`), DNS (`DNS_SERVER`), NTP (`NTP_SOURCE`) |
| `GATEWAY` | `<prefix>.1` | Default route of the nodes: the host (NAT), or the router (LAN) |
| `SNO_IP` | `<prefix>.10` | Address of the SNO node |

## Another subnet

```bash
echo 'LAB_SUBNET_PREFIX=10.17.4' > config/local.env
terraform -chdir=terraform/network apply -var lab_subnet_prefix=10.17.4
sed 's/10\.17\.3\./10.17.4./g' config/dnsmasq-ocp.conf > /etc/dnsmasq.d/ocp.conf    # then as in docs/00
```

Everything else follows: the host is `10.17.4.1`, the SNO `10.17.4.10`.

## The lab on the LAN

The reference run of this layout: two hosts on a LAN `192.168.8.0/24` whose router (`192.168.8.1`)
gives the addresses by DHCP. The hub host is `192.168.8.80`; its SNO takes `192.168.8.51`, an address
outside the DHCP pool of the router.

| Step | What | Where |
| --- | --- | --- |
| 1 | Put the LAN interface of the host in a bridge | `terraform/network/lan-bridge.sh` |
| 2 | Plug lab-net into the bridge | `terraform/network` |
| 3 | Settings of the host | `config/local.env` |
| 4 | DNS and NTP for the LAN | `/etc/dnsmasq.d/`, `/etc/chrony.conf` |
| 5 | Start the Assisted Installer, deploy | `scripts/ai-pod.sh up`, `scripts/deploy-*.sh` |

### Step 1. Put the LAN interface of the host in a bridge

```bash
terraform/network/lan-bridge.sh enp46s0          # name of the LAN interface: ip -br link
# from a new SSH session, once the host answers:
terraform/network/lan-bridge.sh --confirm enp46s0
```

Expected:

```text
11:34:03 profiles br0 and br0-port-enp46s0 created (former profile: 'Wired connection 1', 192.168.8.80 via 192.168.8.1)
11:34:03 switch started (journalctl -u lan-bridge-switch-br0). Rollback in 300 s unless: .../lan-bridge.sh --confirm enp46s0 br0
...
11:34:08 switch: OK, br0 has 192.168.8.80 and reaches 192.168.8.1
11:34:20 br0 kept: automatic rollback cancelled
```

The host keeps its address: the bridge `br0` takes the MAC address of the interface, so the DHCP server
gives it the same lease. The switch cuts the network for a few seconds, which is why it runs in a
transient systemd unit and rolls back by itself in two cases: the bridge does not get the former address
and the gateway within 90 s, or nobody runs `--confirm` within 5 minutes (`DEADMAN=<seconds>`). Back by
hand: `lan-bridge.sh --rollback enp46s0`.

### Step 2. Plug lab-net into the bridge

```bash
cd terraform/network
terraform apply -var lab_forward_mode=bridge             # lab_bridge=br0 by default
virsh net-dumpxml lab-net | grep -E 'forward|bridge'     # <forward mode='bridge'/> <bridge name='br0'/>
```

A host that already has a `lab-net`: `virsh net-destroy lab-net && virsh net-undefine lab-net` first,
then `terraform apply -target=libvirt_network.lab -var lab_forward_mode=bridge`.

In this mode libvirt gives lab-net no address, DHCP or DNS: the VMs are on the LAN like the host.

### Step 3. Settings of the host

```bash
cat > config/local.env <<'EOF'
LAB_SUBNET_PREFIX=192.168.8
LAB_HOST_IP=192.168.8.80
SNO_IP=192.168.8.51
EOF
source config/lab.env && source config/sno-hub.env && echo "$AI_URL gw=$GATEWAY dns=$DNS_SERVER ${NODE_IPS[*]}"
```

Expected: `http://192.168.8.80:8090 gw=192.168.8.1 dns=192.168.8.80 192.168.8.51`.

### Step 4. DNS and NTP for the LAN

dnsmasq of the host answers on its LAN address, for the names of its clusters, and asks the router for
the rest:

```bash
cat > /etc/dnsmasq.d/ocp.conf <<'EOF'
listen-address=127.0.0.1
listen-address=192.168.8.80
bind-dynamic
no-resolv
server=192.168.8.1
local=/hub-cluster.lab.test/
host-record=sno-hub.hub-cluster.lab.test,192.168.8.51
host-record=api.hub-cluster.lab.test,192.168.8.51
host-record=api-int.hub-cluster.lab.test,192.168.8.51
address=/.apps.hub-cluster.lab.test/192.168.8.51
EOF
printf 'allow 192.168.8.0/24\nlocal stratum 10\n' >> /etc/chrony.conf
systemctl restart dnsmasq chronyd
scripts/preflight.sh sno-hub                 # DNS -> 192.168.8.51, NTP served to 192.168.8.0/24
```

Fedora reads every file of `/etc/dnsmasq.d` but `.rpmnew`, `.rpmsave` and `.rpmorig`: keep the backups of
these files elsewhere, or their old records are served too.

Other machines of the LAN (a laptop, another lab host) resolve the lab when their DNS asks this dnsmasq
for `lab.test`: in the dnsmasq of a laptop, `server=/hub-cluster.lab.test/192.168.8.80`. The ZTP guide
spreads a hub and its spokes over two hosts this way
([part 16](https://github.com/latouchek/ztp-blog#16-the-hub-and-the-spokes-on-two-hosts)).

### Step 5. Start the Assisted Installer, deploy

```bash
scripts/ai-pod.sh up
scripts/deploy-sno-hub.sh
```

The discovery agent of each node calls the Assisted Installer back at `SERVICE_BASE_URL`: `ai-pod.sh`
starts the pod of [assisted-installer/](../assisted-installer) with that value taken from `AI_URL`
(`http://192.168.8.80:8090`), without editing `configmap.yml`.

## How it works

| Setting | Derived from | File |
| --- | --- | --- |
| Machine network | `<prefix>.0/24` | [config/lab.env](../config/lab.env) |
| Assisted Installer URL, DNS, NTP source | `LAB_HOST_IP` | [config/lab.env](../config/lab.env), [scripts/ai-pod.sh](../scripts/ai-pod.sh) |
| Node IPs, VIPs | `SNO_IP` or `<prefix>.10` (SNO), `<prefix>.20` to `.24` (compact) | [config/sno.env](../config/sno.env), [config/compact.env](../config/compact.env) |
| Static network of each node | rendered from the nmstate file (below) | `render_nmstate` in [scripts/lib/common.sh](../scripts/lib/common.sh) |
| lab-net | `<prefix>.1` (NAT) or the bridge `br0` | [terraform/network](../terraform/network/main.tf) |

The nmstate files stay written for `10.17.3.0/24`, so they read the same as in the rest of the guide.
`scripts/deploy-cluster.sh` sends a rendered copy in the infra-env (`static_network_config`): the
address of the node (`- ip: 10.17.3.x`) becomes its address in `NODE_IPS`, the default route
(`next-hop-address: 10.17.3.1`) `GATEWAY`, the DNS server (`- 10.17.3.1`) `DNS_SERVER`, and any other
`10.17.3.x` `<prefix>.x`. Only lab-net changes: the VLAN networks (`10.20.0.0/24` to `10.25.0.0/24`) and
`rhoso-ctlplane` (`192.168.122.0/24`) stay local to each host.
