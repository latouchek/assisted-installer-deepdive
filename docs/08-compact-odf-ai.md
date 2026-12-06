# 8. Compact cluster for OpenShift AI: full ODF (block, file, S3), no CNV

```bash
scripts/preflight.sh compact-ai          # RAM ~108 GiB available, pool ~250 GiB free, the SNO stopped
scripts/deploy-compact-ai.sh             # Assisted Installer: odf (+ lso); then day 2
scripts/status.sh compact-ai
scripts/destroy-cluster.sh compact-ai    # same VMs as 'compact': either name destroys them
```

Validated on 2026-12-06, OpenShift 4.21.42, run by an agent (Hermes) with the skill of this repository:

| Phase | Duration |
| --- | --- |
| Cluster, infra-env, ISO, VMs, host discovery | 3 min |
| Installation (one preparation retried after an image pull failure on a node) | 51 min |
| Day 2: ODF Ready (22 min), lean profile (4 min), registry, OpenShift AI (DSC Ready in 2 min), S3 | 38 min |
| **Total** | **92 min** |

Result: 3 nodes Ready, all ClusterOperators available, StorageCluster Ready with the `lean` profile,
Ceph `HEALTH_OK`, `ocs-storagecluster-ceph-rbd` default, registry with 2 replicas on CephFS,
rhods-operator 2.25.13, DataScienceCluster Ready with KServe RawDeployment, S3 PUT/GET/DELETE OK.
On the host: available memory went down to 4 GiB (no swap used) and the VM disks used about 100 GiB.

The 3 nodes of [03-compact.md](03-compact.md) (same names, IPs, VIPs, bonds, DNS records, cluster
`compact.lab.test`), bigger, with **OpenShift Data Foundation in internal mode**: Ceph on one disk of
each node, replicated 3 times. It gives the three kinds of storage OpenShift AI uses:

| Need | ODF StorageClass |
| --- | --- |
| Workbench, pipeline and model registry volumes (RWO) | `ocs-storagecluster-ceph-rbd` (made default by day 2 if there is none) |
| Shared volumes (RWX), internal image registry | `ocs-storagecluster-cephfs` |
| S3 buckets: data connections, pipeline artifacts, models | `openshift-storage.noobaa.io` (Multicloud Object Gateway), via an ObjectBucketClaim |

No CNV, no GPU.

## Why OpenShift AI is installed on day 2

Asked with a cluster definition of this shape (`odf` + `openshift-ai`, 3 masters, no worker), the
Assisted Installer answers (`GET /v2/clusters/{id}`, `validations_info`, 2026-12-05):

```
success lso-requirements-satisfied
failure openshift-ai-requirements-satisfied: OpenShift AI requires at least 2 worker nodes, but the cluster has 0.
success openshift-ai-gpu-requirements-satisfied: No GPU vendor selected - OpenShift AI will be installed without GPU support
```

The SNO is the only exception it makes. Two workers of 8 cores / 32 GiB (its worker requirement) next
to 3 ODF nodes of 40 GiB need ~180 GiB: more than the host. So the Assisted Installer installs ODF only,
and `scripts/day2.sh` installs OpenShift AI with the choices the Assisted Installer makes on SNO
([05-openshift-ai-s3.md](05-openshift-ai-s3.md)): no Service Mesh, no Serverless, KServe in
**RawDeployment**, channel `stable` (RHOAI 2.25, like the Assisted Installer).

The `openshift-ai` **bundle** is not used either: it adds Serverless, Service Mesh, Authorino and Pipelines.

## Sizing

What the Assisted Installer requires per node for `odf` on a cluster without workers:

| | CPU cores | RAM | Other |
| --- | --- | --- | --- |
| OpenShift control plane | 4 | 16 GiB | 100 GB install disk |
| `odf` (master-only cluster) | +6 | +19 GiB | at least 1 non-boot disk on 3 hosts |
| `odf`, per data disk | +2 | +5 GiB | |
| **Minimum per node, one data disk** | **12** | **40 GiB** | |
| VMs of this profile (`terraform/compact/odf-ai.tfvars`) | 12 vCPU | 40 GiB | `vda` 120 GiB (RHCOS) + `vdb` 100 GiB (Ceph OSD) |

`GET /v2/clusters/{id}/preflight-requirements` lists the per-disk cost only for workers, but the host
validation applies it to control plane nodes too. With 36 GiB VMs, the hosts stayed `insufficient`
(2026-12-06):

```
has-memory-for-role: Require at least 40.00 GiB RAM for role master, found only 36.00 GiB
```

On the host (Ryzen AI Max+ 395, 16 cores / 32 threads, 128 GiB, ~123 GiB usable):

- **RAM**: 3 × 40 = 120 GiB, for ~118 GiB available once the SNO is destroyed: the VMs overcommit the
  memory. It works because KVM gives a VM memory only when the guest uses it, and the cluster uses less
  than it reserves; if the guests do use it all, the host swaps or kills a process. During the run:
  stop the other VMs, and anything that can load a large model in memory (a local LLM server such as
  Ollama shares the RAM with the integrated GPU); watch `free -g` and `vmstat 5`.
  `DAY2_ODF_PROFILE=lean` (default) lowers what Ceph and NooBaa reserve.
- **CPU**: 36 vCPU on 32 threads, fine for a lab.
- **Disk**: thin qcow2. Count ~40 GiB per OS disk once OpenShift AI images are pulled, plus every byte
  stored in Ceph written 3 times (once per node). `preflight.sh` wants 250 GiB free in the pool. If the
  default pool (`/var/lib/libvirt/images`, on the root file system) does not have it, put the VMs on
  another disk: [00-lab-setup.md](00-lab-setup.md#another-disk-for-the-vm-disks).
- Usable Ceph capacity = one data disk (100 GiB with 3 replicas); `data_disk_gib` in the tfvars to change it.

## Step by step

Everything in [03-compact.md](03-compact.md) applies. The differences:

```bash
source config/lab.env && source config/compact-ai.env
scripts/preflight.sh compact-ai
```

### Cluster definition: `odf` only

In step 1 of 03-compact.md, `olm_operators: [{name: "odf"}]`. The Assisted Installer adds `lso` (Local
Storage Operator, which turns the `vdb` disks into PVs for Ceph):

```bash
curl -s $API/clusters/$CLUSTER_ID | jq -r '.monitored_operators[].name'     # console lso odf
curl -s $API/clusters/$CLUSTER_ID/preflight-requirements \
  | jq '.operators[] | select(.operator_name == "odf") | .requirements.master'
```

### VMs: bigger

```bash
terraform -chdir=terraform/compact apply -var iso_path=$ISO_PATH -var-file=$PWD/terraform/compact/odf-ai.tfvars
```

### Validations to watch before the installation

```bash
curl -s $API/clusters/$CLUSTER_ID | jq -r '.validations_info | fromjson | .operators[] | "\(.status) \(.id): \(.message)"'
curl -s $API/infra-envs/$INFRAENV_ID/hosts | jq -r '.[] | .requested_hostname as $h | .validations_info | fromjson
  | .operators[] | select(.status != "success") | "\($h) \(.id): \(.message)"'
```
`odf-requirements-satisfied` fails until the 3 hosts are there, each with 12 cores, 40 GiB and an empty
`vdb`. A disk with partitions or a file system is not eligible: the qcow2 files of terraform are new and empty.

## Day 2 (`scripts/day2.sh compact-ai`)

Each step by hand, in the order of the script ([07-day2.md](07-day2.md) for the steps every profile shares).

```bash
export KUBECONFIG=$PWD/kube/config-compact
```

### ODF: wait, lean profile, default StorageClass

`installed` in the Assisted Installer comes before ODF is done:
```bash
oc get storagecluster -n openshift-storage                    # PHASE Ready
oc get cephcluster -n openshift-storage                       # HEALTH_OK
oc patch storagecluster ocs-storagecluster -n openshift-storage --type merge -p '{"spec":{"resourceProfile":"lean"}}'
oc get pods -n openshift-storage -w                           # the Ceph daemons restart one by one
oc get sc                                                     # rbd, cephfs, noobaa (and ceph-rgw)
oc patch sc ocs-storagecluster-ceph-rbd \
  -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'   # only if no default
```

### Internal registry on CephFS

`DAY2_REGISTRY=odf`: RWX PVC of 20 GiB on `ocs-storagecluster-cephfs`, 2 replicas, rolling updates
([07-day2.md, step 3](07-day2.md#3-internal-image-registry-with-persistent-storage)).

### OpenShift AI

```bash
scripts/install-operator.sh rhods-operator -c stable -n redhat-ods-operator   # OperatorGroup AllNamespaces
oc get dscinitialization default-dsci                         # created by the operator
oc patch dscinitialization default-dsci --type merge -p '{"spec":{"serviceMesh":{"managementState":"Removed"}}}'
oc apply -f manifests/day2/datasciencecluster.yaml            # components of the Assisted Installer template, KServe RawDeployment
oc get dsc default-dsc -w                                     # PHASE Ready
oc get route rhods-dashboard -n redhat-ods-applications
```
Other channels: `DAY2_RHOAI_CHANNEL=stable-2.25` (pinned) works the same; the `stable-3.x` / `fast-3.x`
channels (RHOAI 3) change the DataScienceCluster API and the dependencies: not covered by this repo yet.

### S3 bucket and connection

`scripts/mcg-s3-install.sh demo-ai` sees a StorageCluster with storage device sets (full ODF): it
installs nothing, waits for NooBaa, then does steps 3 and 4 of
[05-openshift-ai-s3.md](05-openshift-ai-s3.md#s3-object-storage-odf-multicloud-object-gateway):
project `demo-ai`, ObjectBucketClaim on `openshift-storage.noobaa.io`, S3 connection in the dashboard,
PUT/GET/DELETE test through the `s3` route.

With a full ODF, Ceph RGW is another S3 endpoint (`ocs-storagecluster-ceph-rgw` StorageClass for the
ObjectBucketClaim). The scripts use the MCG, the same endpoint as on the SNO.

## Checks

```bash
scripts/status.sh compact-ai
oc get nodes                                                  # 3 Ready, control-plane,master,worker
oc get cephcluster -n openshift-storage                       # HEALTH_OK
oc get storagecluster -n openshift-storage -o jsonpath='{.items[0].spec.resourceProfile}'   # lean
oc get dsc default-dsc -o jsonpath='{.status.phase}'          # Ready
oc get obc -A                                                 # demo-ai-bucket Bound
oc get co | awk 'NR==1 || $3!="True" || $4!="False" || $5!="False"'   # only the header
```
