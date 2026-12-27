# A SNO hub for GitOps ZTP

```bash
scripts/preflight.sh sno-hub
scripts/deploy-sno-hub.sh                 # OpenShift 5.0, LVM Storage, 16 vCPU / 48 GiB (~56 min)
scripts/status.sh sno-hub
```

The profile `sno-hub` ([config/sno-hub.env](../config/sno-hub.env)) deploys the SNO of this guide (same
VM `sno-hub`, IP `10.17.3.10`, four NICs, cluster `hub-cluster.lab.test`) with three differences:

| | `sno` | `sno-hub` | Why |
| --- | --- | --- | --- |
| OpenShift | 4.21 (`OCP_VERSION`) | 5.0 (`HUB_OCP_VERSION`) | A hub runs the newest ACM, which manages older clusters too |
| Operators | `lvm,nmstate` | `lvm` | The hub services (assisted-service, Argo CD, ACM search) only need persistent volumes |
| VM | 24 vCPU / ~94 GiB | 16 vCPU / 48 GiB ([terraform/sno/hub.tfvars](../terraform/sno/hub.tfvars)) | A spoke cluster of 16 vCPU / 48 GiB must fit next to it on a 128 GiB host |

`lab.env` gives `OCP_VERSION` its default before the profile is read, so the hub has its own variable:
`HUB_OCP_VERSION=4.22 scripts/deploy-sno-hub.sh`.

## What comes next

This cluster is the starting point of the GitOps Zero Touch Provisioning guide,
[ztp/](../ztp/README.md) of this repository. It installs on the hub:

- Red Hat Advanced Cluster Management, with the multicluster engine (Assisted Installer service, Hive,
  SiteConfig operator) and metal3 to drive the BMCs;
- OpenShift GitOps (Argo CD) with the PolicyGenerator plugin;
- Topology Aware Lifecycle Manager (TALM), which applies the policies of a new cluster wave by wave.

Then a spoke cluster is described in Git (a `ClusterInstance`), and the hub installs it on a libvirt VM
whose BMC is emulated by sushy-tools. The Assisted Installer is the same software as in this guide: on the
hub it runs as a service of the multicluster engine, and Kubernetes objects replace the REST calls.

## Reference run (2026-12-07)

| Step | Duration |
| --- | --- |
| Discovery, then installation until `installed` | 43 min |
| ClusterVersion settled, day 2 (internal registry on LVM) | 13 min |
| Total | 56 min |

Catalog of OpenShift 5.0 at that date, for the hub operators: ACM `release-5.0` (5.0.1; ACM and the
multicluster engine now follow the OpenShift version numbers), OpenShift GitOps `gitops-1.22`, TALM
`stable` (5.0.0), LVM Storage `stable-5.0`. OpenShift AI (`rhods-operator`) was not published for 5.0 at that date; it is since (3.6.0).
