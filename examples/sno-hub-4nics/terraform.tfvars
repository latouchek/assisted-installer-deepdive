# 3 extra NICs for the SNO: a bond for an OVS trunk (e.g. RHOSO/OpenStack networks) and an isolated
# network. The networks 'osp-trunk-network' and 'rhoso-ctlplane' are NOT created by terraform/network.
extra_nics = [
  { mac = "ba:bb:cc:11:83:20", network = "osp-trunk-network" },
  { mac = "ba:bb:cc:11:84:20", network = "osp-trunk-network" },
  { mac = "ba:bb:cc:11:85:20", network = "rhoso-ctlplane" },
]
