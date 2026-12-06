# 6. Destroying a cluster

```bash
scripts/destroy-cluster.sh sno --dry-run       # show what would be removed
scripts/destroy-cluster.sh sno                 # asks for confirmation; -y to skip it
scripts/destroy-cluster.sh compact -y
```

By hand:

```bash
source config/lab.env && source config/sno.env

# 1. VMs and their disks
terraform -chdir=$TF_DIR destroy -var iso_path=$ISO_PATH

# 2. Cluster first (it releases its hosts), then the infra-env
CLUSTER_ID=$(curl -s $API/clusters | jq -r --arg n "$CLUSTER_NAME" '.[] | select(.name == $n) | .id')
INFRAENV_ID=$(curl -s $API/infra-envs | jq -r --arg n "${CLUSTER_NAME}_infra-env" '.[] | select(.name == $n) | .id')
curl -s -o /dev/null -w '%{http_code}\n' -X DELETE $API/clusters/$CLUSTER_ID        # 204
curl -s -o /dev/null -w '%{http_code}\n' -X DELETE $API/infra-envs/$INFRAENV_ID     # 204

# 3. Local files
rm -f $ISO_PATH kube/config-$CLUSTER_NAME credentials/pwd-$CLUSTER_NAME
virsh pool-refresh images        # otherwise the pool still lists the deleted ISO
```

Other useful actions on a cluster that is not installed yet:

```bash
curl -s -X POST $API/clusters/$CLUSTER_ID/actions/cancel   # stop a running installation
curl -s -X POST $API/clusters/$CLUSTER_ID/actions/reset    # back to "insufficient": hosts must reboot on the ISO
```

The Assisted Installer itself: `podman play kube --down assisted-installer/pod.yml`. Its database
is not persistent: everything it knew is gone.
