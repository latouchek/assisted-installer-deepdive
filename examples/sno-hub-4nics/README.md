# SNO with 4 NICs

The SNO of the reference lab: `ens3` on `lab-net` (10.17.3.10, default route), `ens4` + `ens5` in an
active-backup bond without IP (`bond2`, for an OVS trunk), `ens6` on an isolated network (192.168.122.10).

Requires the libvirt networks `osp-trunk-network` and `rhoso-ctlplane` (not created by `terraform/network`).

```bash
NMSTATE_DIR=$PWD/examples/sno-hub-4nics TF_VAR_FILE=$PWD/examples/sno-hub-4nics/terraform.tfvars scripts/deploy-sno-ai.sh
NMSTATE_DIR=$PWD/examples/sno-hub-4nics TF_VAR_FILE=$PWD/examples/sno-hub-4nics/terraform.tfvars scripts/destroy-cluster.sh sno
```
