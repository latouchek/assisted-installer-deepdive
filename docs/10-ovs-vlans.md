# 10. Open vSwitch trunk and simulated VLANs

A real data center gives a server several NICs, and switches carry several VLANs on the same cable
(a trunk). OpenShift features such as secondary networks, OVN-Kubernetes localnet, User Defined
Networks, or OpenStack (RHOSO) isolated networks expect that. A single KVM host has no switch, so
Open vSwitch plays it: one bridge, a trunk carrying VLANs 20 to 25, and an IP for the host on each
VLAN so that it acts as their gateway.

```
                               host
   ┌──────────────────────────────────────────────────────────────────────────┐
   │  Open vSwitch bridge ovsbr0                                              │
   │   ├── vlan20 (tag 20) 10.20.0.1/24  ...  vlan25 (tag 25) 10.25.0.1/24   │  host ports, one per VLAN
   │   ├── external0 (no tag) 10.0.0.1/24                                     │  flat network
   │   ├── trunk0 (trunks 20-25)                                              │  internal trunk port
   │   └── vnetX, vnetY  ◄── libvirt network osp-trunk-network, port group vlan-all
   └─────────────────────┬────────────────────────────────────────────────────┘
                         │ VLANs 20-25 tagged, untagged traffic native
                 ┌───────┴───────┐
                 │ sno-hub       │  ens4 + ens5 = bond2 (active-backup, no IP)
                 │               │  bond2.21 = 10.21.0.10/24, added after the installation
                 └───────────────┘
```

## Build the bridge and the VLANs

`terraform/network/setup-ovs.sh` does this (it is the lab script `set-ovs.sh`, made idempotent).
By hand, as root, with the `openvswitch` service running:

```bash
# The bridge: a virtual switch
ovs-vsctl add-br ovsbr0

# A trunk port carrying VLANs 20-25
ovs-vsctl add-port ovsbr0 trunk0 -- set interface trunk0 type=internal
ovs-vsctl set port trunk0 trunks=20,21,22,23,24,25
ip link set trunk0 up

# One port per VLAN for the host. An internal port is a network interface of the host; tag=21 makes
# it an access port of VLAN 21. With an IP, the host becomes the gateway of that VLAN.
ovs-vsctl add-port ovsbr0 vlan21 -- set interface vlan21 type=internal
ovs-vsctl set port vlan21 tag=21
ip addr add 10.21.0.1/24 dev vlan21
ip link set vlan21 up
# ... the same for 20, 22, 23, 24, 25

# A flat network: a port without tag carries the untagged traffic
ovs-vsctl add-port ovsbr0 external0 -- set interface external0 type=internal
ip addr add 10.0.0.1/24 dev external0
ip link set external0 up

# Let the host route between these networks
sysctl -w net.ipv4.ip_forward=1
```

Check:

```bash
ovs-vsctl show                       # ovsbr0 with trunk0, external0, vlan20..vlan25 and their tags
ip -br addr | grep -E 'vlan2|external0'
```

The OVS database keeps the bridge and the ports after a reboot, the IPs and the link state are lost:
run `setup-ovs.sh` again, or enable `lab-ovs.service` ([00-lab-setup.md](00-lab-setup.md#1-networks-and-storage-pools)).

Masquerading is not configured: machines on the VLANs reach the host and each other, not the Internet.
If they need it, add a masquerade rule for `10.<vlan>.0.0/24` towards the host uplink (nftables or firewalld).

## The libvirt network

`terraform/network` declares `osp-trunk-network` on top of the bridge. libvirt does not create the
bridge; it only plugs the VM NICs into it, as Open vSwitch ports:

```xml
<network>
  <name>osp-trunk-network</name>
  <forward mode='bridge'/>
  <bridge name='ovsbr0'/>
  <virtualport type='openvswitch'/>
  <portgroup name='vlan-native' default='yes'>     <!-- access port, untagged only -->
    <vlan><tag id='1' nativeMode='untagged'/></vlan>
  </portgroup>
  <portgroup name='vlan-all'>                      <!-- trunk: untagged + VLANs 20-25 -->
    <vlan trunk='yes'>
      <tag id='1' nativeMode='untagged'/>
      <tag id='20'/> <tag id='21'/> <tag id='22'/> <tag id='23'/> <tag id='24'/> <tag id='25'/>
    </vlan>
  </portgroup>
</network>
```

A VM NIC uses the default port group unless it names one. With `vlan-native`, the switch drops the
tagged frames the VM sends: a NIC that must carry VLANs needs `vlan-all`. In Terraform
(`terraform/sno`, variable `extra_nics`):

```hcl
{ mac = "ba:bb:cc:11:83:20", network = "osp-trunk-network", port_group = "vlan-all" }
```

which gives, in the domain XML (`virsh dumpxml sno-hub`):

```xml
<source network='osp-trunk-network' portgroup='vlan-all'/>
<virtualport type='openvswitch'/>
```

and on the bridge, one `vnetX` port per NIC, configured by libvirt from the port group:

```bash
for p in $(ovs-vsctl list-ports ovsbr0 | grep vnet); do
  echo "$p tag=$(ovs-vsctl get port $p tag) trunks=$(ovs-vsctl get port $p trunks) vlan_mode=$(ovs-vsctl get port $p vlan_mode)"
done
```
```
vnet3 tag=1 trunks=[1, 20, 21, 22, 23, 24, 25] vlan_mode=native-untagged
vnet4 tag=1 trunks=[1, 20, 21, 22, 23, 24, 25] vlan_mode=native-untagged
```

## The SNO side

The SNO plugs `ens4` and `ens5` into `osp-trunk-network` with `vlan-all`, and its nmstate file
(`nmstate/sno/sno-hub.yaml`) bonds them, without IP:

```yaml
- name: bond2
  type: bond
  state: up
  link-aggregation:
    mode: active-backup
    options:
      miimon: "100"
    port: [ens4, ens5]
  ipv4:
    enabled: false
```

The installation does not use this bond. After it, the NMState operator (installed with the `sno`
profile) adds what you need on top of it. A VLAN interface on VLAN 21 with an IP, for example:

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
        vlan:
          base-iface: bond2
          id: 21
        ipv4:
          enabled: true
          dhcp: false
          address:
            - ip: 10.21.0.10
              prefix-length: 24
EOF
oc get nncp bond2-vlan21                 # Available, SuccessfullyConfigured
ping -c3 10.21.0.10                      # from the host, through vlan21 (10.21.0.1)
```

On the VM port of `ens4`, the frames carry the VLAN tag both ways (`tcpdump -nei vnet3 vlan 21 and icmp`):

```
0e:b2:07:f1:a5:3e > ba:bb:cc:11:83:20, ethertype 802.1Q (0x8100), length 102: vlan 21, p 0, ethertype IPv4, 10.21.0.1 > 10.21.0.10: ICMP echo request
ba:bb:cc:11:83:20 > 0e:b2:07:f1:a5:3e, ethertype 802.1Q (0x8100), length 102: vlan 21, p 0, ethertype IPv4, 10.21.0.10 > 10.21.0.1: ICMP echo reply
```

The same VLAN can instead carry pods: an OVS bridge mapping and a `localnet` NetworkAttachmentDefinition
or `ClusterUserDefinedNetwork` with `vlan` set, or a Linux bridge on `bond2.21` for VMs.

Tested on 2026-12-06 on the 4-NIC SNO (OpenShift 5.0.1): the policy is applied in a few seconds and
the host reaches `10.21.0.10` through `vlan21`.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| Host VLAN ports `DOWN`, no IP | After a reboot: `terraform/network/setup-ovs.sh` or `lab-ovs.service` |
| VM sends tagged frames, nothing arrives | The NIC uses `vlan-native`: `virsh dumpxml <vm> \| grep portgroup` must show `vlan-all` |
| Which ports see which MACs | `ovs-appctl fdb/show ovsbr0` (columns: port, VLAN, MAC) |
| Traffic on a VLAN | `tcpdump -eni vlan21`, or on the VM port `tcpdump -eni vnetX vlan 21` |
| Remove everything | `terraform destroy` in `terraform/network`, then `terraform/network/cleanup-ovs.sh` |
