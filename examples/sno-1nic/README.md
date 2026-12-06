# SNO with a single NIC

The default SNO has 4 NICs (`nmstate/sno/sno-hub.yaml`): `ens3` on `lab-net`, a bond on the Open vSwitch
trunk `osp-trunk-network`, and `ens6` on `rhoso-ctlplane`. This variant keeps only `ens3` on `lab-net`
(10.17.3.10, default route), for a host without Open vSwitch or without those two networks.

```bash
export NMSTATE_DIR=$PWD/examples/sno-1nic TF_VAR_FILE=$PWD/examples/sno-1nic/terraform.tfvars LIBVIRT_NETWORKS=lab-net
scripts/preflight.sh sno
scripts/deploy-sno.sh            # or deploy-sno-ai.sh
scripts/destroy-cluster.sh sno
```
