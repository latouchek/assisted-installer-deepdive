# Node 1 of the hyperconverged cluster hci01 (siteconfig/hci01, README part 19): control plane, worker, Ceph and
# virtual machines on the same three nodes. One terraform workspace per node:
#   terraform -chdir=lab/terraform/spoke workspace select -or-create hci01-node1
#   terraform -chdir=lab/terraform/spoke apply -var-file=hci01-node1.tfvars
#   ens3   lab-net                        machine network, 192.168.8.32 (LAN), default route
#   ens4   osp-trunk-network, vlan-all    Open vSwitch trunk (VLANs 20-25): the networks of the virtual machines
#   ens5   rhoso-ctlplane                 secondary network, 192.168.122.32
# 12 vCPU / 40 GiB: the minimum per node for ODF on a cluster without workers (docs/08-compact-odf-ai.md#sizing);
# 16 vCPU since part 20 (48 vCPU on the 32 threads of the host: CPU requests are reservations, the nodes are mostly idle).
# Three of them take 120 GiB of a 128 GiB host: no other spoke at the same time.
name          = "hci01-node1"
vcpu          = 16 # 12 in part 19: with OpenShift AI (part 20) the CPU requests of ODF + OpenShift AI filled 12 cores
memory_mib    = 40960
data_disk_gib = 100 # vdb: the Ceph OSD of the node (Local Storage, then ODF)
mac           = "ba:bb:cc:11:96:21"
extra_nics = [
  { mac = "ba:bb:cc:11:97:21", network = "osp-trunk-network", port_group = "vlan-all" }, # ens4, trunk
  { mac = "ba:bb:cc:11:98:21", network = "rhoso-ctlplane" },                             # ens5
]
