# Another lab subnet, or a second lab host

The guide uses `10.17.3.0/24` for `lab-net`. Every address of the lab follows from its first three
bytes, `LAB_SUBNET_PREFIX`, so a host can use another /24 with one setting: a second host whose lab must
be reachable from the first one (a GitOps ZTP hub on one machine, its spokes on another), or a host
where `10.17.3.0/24` is already taken.

| Step | What | Where |
| --- | --- | --- |
| 1 | Choose the prefix | `config/local.env` |
| 2 | Create `lab-net` on that subnet | `terraform/network` |
| 3 | Serve DNS and NTP on the new gateway | `/etc/dnsmasq.d/`, `/etc/chrony.conf` |
| 4 | Start the Assisted Installer | `scripts/ai-pod.sh up` |
| 5 | Deploy | `scripts/deploy-*.sh` as usual |

## Step 1. Choose the prefix

```bash
echo 'LAB_SUBNET_PREFIX=10.17.4' > config/local.env
source config/lab.env && source config/sno.env && echo "$AI_URL $MACHINE_CIDR $GATEWAY ${NODE_IPS[*]}"
```

Expected: `http://10.17.4.1:8090 10.17.4.0/24 10.17.4.1 10.17.4.10`.

`config/local.env` is ignored by git. `config/lab.env` reads it first, so it can also set any other
variable of the lab for this host only.

## Step 2. Create lab-net on that subnet

```bash
cd terraform/network
terraform init
terraform apply -var lab_subnet_prefix=10.17.4                          # NAT, as on the first host
terraform apply -var lab_subnet_prefix=10.17.4 -var lab_forward_mode=open   # reachable from other hosts
```

With `nat`, the default, libvirt adds firewall rules that reject any connection opened from outside the
host: the nodes reach the Internet, nothing reaches the nodes. With `open`, libvirt adds no rule at all.
The host then provides the rest itself: a masquerade rule for the Internet and routes between the lab
subnets of the hosts. The ZTP guide does it for its two hosts with one script
([lab/two-hosts](https://github.com/latouchek/ztp-blog/tree/main/lab/two-hosts)).

## Step 3. DNS and NTP

Copy [config/dnsmasq-ocp.conf](../config/dnsmasq-ocp.conf) and [config/chrony-lab.conf](../config/chrony-lab.conf)
as in [docs/00-lab-setup.md](00-lab-setup.md), with the new prefix:

```bash
sed 's/10\.17\.3\./10.17.4./g' config/dnsmasq-ocp.conf > /etc/dnsmasq.d/ocp.conf
sed 's/10\.17\.3\./10.17.4./g' config/chrony-lab.conf   # lines to add to /etc/chrony.conf
systemctl restart dnsmasq chronyd
dig +short api.hub-cluster.lab.test @10.17.4.1          # 10.17.4.10
```

## Step 4. Start the Assisted Installer

```bash
scripts/ai-pod.sh up
```

The discovery agent of each node calls the Assisted Installer back at `SERVICE_BASE_URL`. The script
starts the pod of [assisted-installer/](../assisted-installer) with that value taken from `AI_URL`
(`http://10.17.4.1:8090`), without editing `configmap.yml`.

## How it works

| Setting | Derived from the prefix | File |
| --- | --- | --- |
| Machine network, gateway, DNS, NTP source | `<prefix>.0/24`, `<prefix>.1` | [config/lab.env](../config/lab.env) |
| Assisted Installer URL | `http://<prefix>.1:8090` | [config/lab.env](../config/lab.env), [scripts/ai-pod.sh](../scripts/ai-pod.sh) |
| Node IPs, VIPs | `<prefix>.10` (SNO), `<prefix>.20` to `.24` (compact) | [config/sno.env](../config/sno.env), [config/compact.env](../config/compact.env) |
| Static network of each node | every `10.17.3.x` of the nmstate file becomes `<prefix>.x` | `render_nmstate` in [scripts/lib/common.sh](../scripts/lib/common.sh) |
| Bridge address of lab-net | `<prefix>.1` | [terraform/network](../terraform/network/main.tf) (`lab_subnet_prefix`) |

The nmstate files stay written for `10.17.3.0/24`, so they read the same as in the rest of the guide.
`scripts/deploy-cluster.sh` sends the rendered version in the infra-env (`static_network_config`). Only
the lab subnet changes: the VLAN networks (`10.20.0.0/24` to `10.25.0.0/24`) and `rhoso-ctlplane`
(`192.168.122.0/24`) stay local to each host.
