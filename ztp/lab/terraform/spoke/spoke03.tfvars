# Third spoke (siteconfig/spoke03): the network of the hub, four NICs.
#   ens3          lab-net                       machine network, 192.168.8.42 (LAN), default route
#   ens4 + ens5   osp-trunk-network, vlan-all   Open vSwitch trunk (VLANs 20-25): the legs of bond2
#   ens6          rhoso-ctlplane                secondary network, 192.168.122.32
#   terraform -chdir=lab/terraform/spoke workspace select -or-create spoke03
#   terraform -chdir=lab/terraform/spoke apply -var-file=spoke03.tfvars
# The MACs must match the nodeNetwork interfaces of the ClusterInstance.
name = "spoke03-node0"
# Bigger than the other spokes, to build AI applications on it while the hub is off (2026-12-08):
# 28 vCPU / 96 GiB leave ~27 GiB to a 128 GiB host. With the hub running too, go back to 16 / 48.
# 32 vCPU since 2026-12-22 (README part 23): every thread of the host (16 cores / 32 threads), for the CPU *requests*
# of OpenShift AI, the model registry and catalog, and three models; the real use stays low (load ~8). Changed in
# place with virsh setvcpus --config and a restart: the state of Terraform still says 28 until the next apply.
vcpu       = 32
memory_mib = 98304
mac        = "ba:bb:cc:11:92:20"
extra_nics = [
  { mac = "ba:bb:cc:11:93:20", network = "osp-trunk-network", port_group = "vlan-all" }, # ens4, bond2 leg
  { mac = "ba:bb:cc:11:94:20", network = "osp-trunk-network", port_group = "vlan-all" }, # ens5, bond2 leg
  { mac = "ba:bb:cc:11:95:20", network = "rhoso-ctlplane" },                             # ens6
]
