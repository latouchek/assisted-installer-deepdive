# 15. The web consoles of the lab

Every cluster and service of the lab has a web interface. This page lists their addresses, how to log in, and
what each one looks like. The screenshots come from the OpenShift lab of [ztp/README.md](../ztp/README.md) on
2026-12-12: hub OpenShift 5.0.1 with ACM, spoke03 OpenShift 4.22.22 with OpenShift AI 3.6 and the workloads of
parts 10 and 11. The OKD lab of part 18 has the same addresses; its screenshots are at the end of the page.

## Before you start: names, certificates, passwords

**Names.** The consoles need the names of the lab, not IP addresses: when you log in, OpenShift redirects the
browser to `oauth-openshift.apps.<cluster>.lab.test`. From a laptop, set up the DNS of
[ztp/README.md step 38](../ztp/README.md#step-38-dns-for-the-two-hosts-and-the-laptop)
(`lab/two-hosts/dnsmasq-laptop.conf`), then check:

```bash
dig +short console-openshift-console.apps.hub-cluster.lab.test     # 192.168.8.41
dig +short console-openshift-console.apps.spoke03.lab.test         # 192.168.8.42
dig +short registry.lab.test                                       # 192.168.8.80 (disconnected lab)
```

**Certificates.** The clusters sign their routes with their own CA, and the services of the disconnected lab with
the CA of the lab (`/opt/airgap/ca/lab-ca.pem`). The browser warns once per name: accept it, or import the CAs
into the browser.

**Passwords.** None is written in Git or on this page; each one is in a file:

| Account | File | Host |
| --- | --- | --- |
| `admin`, the same login on every cluster, chosen once with `ztp/scripts/lab-admin.sh set` | your choice; `credentials/lab-admin`, kept by a wipe | spokes host |
| `kubeadmin` of the hub | `credentials/pwd-hub-cluster` of this repository | spokes host and hub host |
| `kubeadmin` of a spoke | `credentials/pwd-<spoke>`, written by `ztp/scripts/spoke-credentials.sh <spoke>` | spokes host |
| `admin` of Quay | `/opt/airgap/quay/admin-password` | hub host |
| `gitadmin` of Gitea | `/opt/airgap/gitea-admin-password` (not needed to browse) | hub host |

```bash
cat /opt/assisted-installer-deepdive/credentials/pwd-hub-cluster
```

## All the addresses

| Platform | Address | Log in with |
| --- | --- | --- |
| **Hub** console | `https://console-openshift-console.apps.hub-cluster.lab.test` | `kubeadmin` |
| Fleet management (ACM, or stolostron on OKD) | the hub console, perspective switcher at the top left: **Fleet management** | `kubeadmin` |
| Argo CD | `https://openshift-gitops-server-openshift-gitops.apps.hub-cluster.lab.test` | **LOG IN VIA OPENSHIFT**, then `kubeadmin` |
| OpenShift AI of the hub (since ztp part 24) | `https://rh-ai.apps.hub-cluster.lab.test` | **Log in with OpenShift**, then `kubeadmin` of the hub |
| Hub troubleshooter, on spoke03 (ztp Step 84) | `https://hub-troubleshooter-hub-troubleshooter.apps.spoke03.lab.test` | OpenShift login of spoke03 (`kubeadmin` or an admin or editor of the namespace `hub-troubleshooter`; it can act on the clusters, on approval: Step 87) |
| Assisted Installer (podman, installs the hub) | `http://192.168.8.80:8080` (API `http://192.168.8.80:8090`) | none |
| **Spoke** console | `https://console-openshift-console.apps.<spoke>.lab.test` | `kubeadmin` of the spoke |
| OpenShift AI (OpenShift lab) | `https://rh-ai.apps.<spoke>.lab.test` | OpenShift login of the spoke |
| A user workspace (Workspace as a Service, part 22) | the same dashboard, **Log in with OpenShift**, provider **lab-users** | `alice`, `bob`, `carol`: `credentials/users-spoke03` |
| Open Data Hub (OKD lab) | `https://odh-dashboard-opendatahub.apps.<spoke>.lab.test` | OpenShift login of the spoke |
| S3 endpoint (MCG or NooBaa) | `https://s3-openshift-storage.apps.<spoke>.lab.test` | keys of an ObjectBucketClaim (API, no web page) |
| **Hyperconverged cluster** hci01 console | `https://console-openshift-console.apps.hci01.lab.test` (API VIP `192.168.8.30`, Ingress VIP `192.168.8.34`) | `kubeadmin` of hci01, `credentials/pwd-hci01` |
| OpenShift AI on hci01 (since part 20) | `https://rh-ai.apps.hci01.lab.test` | OpenShift login of hci01 |
| Virtual machines (OpenShift Virtualization, part 19 only) | the hci01 console, **Virtualization > VirtualMachines** | same |
| Ceph (OpenShift Data Foundation) | the hci01 console, **Storage > Data Foundation** (`/odf/overview`) | same |
| Workloads of the OpenShift lab | `https://rag-chat-rag-demo.apps.spoke03.lab.test`, `https://mnist-rhoai-demo.apps.spoke03.lab.test` | none ([ztp/README.md parts 10, 11](../ztp/README.md)) |
| **Mirror registry** Quay (disconnected lab) | `https://registry.lab.test:8443` | `admin` |
| Git mirror Gitea (disconnected lab) | `http://git.lab.test:3000/lab/assisted-installer-deepdive` | none to browse |
| Image server (disconnected lab) | `http://images.lab.test` | none; files only, no directory listing |
| BMC of the spokes (sushy-tools) | `http://192.168.8.83:8100/redfish/v1/Systems` | `admin`, `/etc/sushy/bmc-password` (Redfish API, no web page) |

`<spoke>` is the name of the spoke: `spoke03` today. The single-node clusters of this repository (`scripts/deploy-*.sh`)
use the same pattern, `https://console-openshift-console.apps.<cluster>.lab.test`.

## The hub

### OpenShift console

The console of the hub. Its perspective switcher (top left) holds the Fleet management perspective that ACM
adds. The blue banner reminds you that `kubeadmin` is a temporary account: fine for a lab.

**One login for every cluster**: `ztp/scripts/lab-admin.sh set`, in a terminal of the spokes host, asks for a password once. On the login page
of a cluster, choose **lab-admin**, then `admin` and that password. The hub gets it from the script (`prepare-hub.sh` applies it to a new hub),
the spokes from the policy `lab-admin`. To change it: the same command. To test it: `ztp/scripts/lab-admin.sh --check`.

![Overview of the hub](images/web-consoles/hub-console-overview.png)

### Fleet management (ACM)

**Home > Overview**: every cluster the hub manages, their versions, their policies.

![Fleet management overview](images/web-consoles/fleet-overview.png)

**Infrastructure > Clusters**: the hub itself (`local-cluster`, OpenShift 5.0.1, an update available) and spoke03
(OpenShift 4.22.22), both `Ready`. spoke03 was installed by ZTP: its infrastructure is the host inventory, and it
carries the `ztp-done` label TALM sets once its policies are applied.

![List of the clusters](images/web-consoles/fleet-clusters.png)

Click a cluster for its installation: start and end, the URL of its console, `kubeadmin` (the password is hidden,
the button copies it), its kubeconfig and the installation logs. It's the quickest way to reach a new spoke.

![Installation of spoke03](images/web-consoles/fleet-spoke03.png)

**Governance > Policies**: the policies of [ztp/README.md part 6](../ztp/README.md), one line each, with the number
of clusters that violate them. *Managed externally* = created by Argo CD from Git, not by hand. The `sno-odh-*`
policies have no cluster: no spoke carries that profile today.

![Policies](images/web-consoles/fleet-governance.png)

**Infrastructure > Host inventory**: the infrastructure environments of the Assisted Installer, one per spoke
(SiteConfig creates them), and their hosts: the VM `spoke03-node0` booted on the discovery ISO.

![Host inventory](images/web-consoles/fleet-host-inventory.png)

### Argo CD

Argo CD has its own login page. **LOG IN VIA OPENSHIFT** sends you to the OpenShift login of the hub; the
members of `system:cluster-admins` (`kubeadmin`) are Argo CD administrators. The form below it is the local
`admin` account (password in the Secret `openshift-gitops-cluster` of `openshift-gitops`), useful when the
OpenShift login fails.

![Login page of Argo CD](images/web-consoles/argocd-login.png)

Four Applications: `clusters` (the ClusterInstances, `ztp/siteconfig`), `policies` (`ztp/policies`), and one per
workload and spoke, created by the ApplicationSet of part 10 (`rag-demo-spoke03`, `rhoai-demo-spoke03`, destination
spoke03). `policies` shows *Degraded* while a policy is not compliant: here the update policy of spoke03, a day-2
operation (part 13).

![Applications](images/web-consoles/argocd-applications.png)

The tree of an Application: everything it created from Git, and the commit it is synced to. `clusters` holds the
ClusterInstance of spoke03, its namespace and the ClusterImageSets.

![Tree of the clusters Application](images/web-consoles/argocd-clusters-tree.png)

The tree of `rag-demo-spoke03`: the RAG application of part 11 (ConfigMaps, database, pipeline server...), deployed
on spoke03 by the hub.

![Tree of the rag-demo Application](images/web-consoles/argocd-rag-demo-tree.png)

### Assisted Installer

The Assisted Installer in podman that installed the hub ([docs/00-lab-setup.md](00-lab-setup.md)). It shows the
clusters it installed itself, not the spokes: those are installed by the Assisted Installer inside the hub, and show
in Fleet management.

![Assisted Installer](images/web-consoles/assisted-installer-ui.png)

## A spoke

### OpenShift console

The console of spoke03, with its own `kubeadmin` (`credentials/pwd-spoke03`). The grey banner at the top says that
the hub manages this cluster and links to its console.

![Overview of spoke03](images/web-consoles/spoke-console-overview.png)

### OpenShift AI

`https://rh-ai.apps.spoke03.lab.test`, **Log in with OpenShift**, then the `kubeadmin` of the spoke. The home page
lists the data science projects: `rhoai-demo` and `rag-demo` deployed from Git by Argo CD (part 10, part 11),
`demo-ai` created through the Kubernetes API (`ztp/scripts/rhoai-project.sh`, part 10).

![OpenShift AI](images/web-consoles/rhoai-dashboard.png)

`rhoai-demo`: a workbench, and the model `mnist` served by KServe, `Ready`
(`https://mnist-rhoai-demo.apps.spoke03.lab.test`).

![Project rhoai-demo](images/web-consoles/rhoai-project-rhoai-demo.png)

`rag-demo`: a workbench, the ingestion pipeline `rag-ingest` and its runs, and the two embedding models of the RAG
application.

![Project rag-demo](images/web-consoles/rhoai-project-rag-demo.png)

`demo-ai`: what `rhoai-project.sh` creates through the API, the way the dashboard would: a workbench, an S3
connection, a pipeline server.

![Project demo-ai](images/web-consoles/rhoai-project-demo-ai.png)

### Workbenches in action

Videos of the dashboard, JupyterLab and code-server at work (create a workbench, write and run code, a pipeline
from a notebook): [ztp/README.md part 21](../ztp/README.md#21-openshift-ai-workbenches-in-action).

### The RAG application

`https://rag-chat-rag-demo.apps.spoke03.lab.test`, no login: questions on the guides of this lab, answered by the
external model with the documents found by OpenShift AI (OGX, `file_search`), the sources at the end. The
knowledge base comes from the pipelines `rag-ingest` and `rag-ingest-ogx` (`ztp/scripts/rag-ingest.sh`, part 11).

![RAG application](images/web-consoles/rag-chat.png)

## The services of the disconnected lab

### Quay, the mirror registry

Every image of the lab, under the organization `mirror` (`airgap/mirror.sh`, `airgap/mirror-okd.sh`): OpenShift
and OKD releases, operators, extra images. 484 repositories once both labs are mirrored.

![Repositories of the mirror](images/web-consoles/quay-mirror.png)

A repository and its tags: here the operator catalog of the OKD lab (`ztp/scripts/build-okd-catalog.sh`).

![Catalog of the OKD lab](images/web-consoles/quay-okd-catalog.png)

### Gitea, the Git mirror

The copy of this repository that Argo CD reads in the disconnected lab, refreshed from GitHub every 10 minutes
(*synced 6 minutes ago*, under the name).

![Gitea](images/web-consoles/gitea-repository.png)

## The hyperconverged cluster

hci01 ([ztp/README.md part 19](../ztp/README.md#19-a-hyperconverged-cluster)): three nodes, Ceph and OpenShift
Virtualization, installed by the hub. Screenshots of 2026-12-14, before part 20 replaced OpenShift Virtualization
with OpenShift AI (end of this section).

In Fleet management, hci01 is a cluster of three nodes, all control plane and workers.

![Nodes of hci01 in Fleet management](images/web-consoles/hci-fleet-nodes.png)

Its policies, one line per wave: storage operators, local disks, Ceph, OpenShift Virtualization, default storage,
NMState and the trunk bridge.

![Policies of hci01](images/web-consoles/hci-fleet-governance.png)

The workload `vm-demo` in Argo CD: the namespace, the network of VLAN 22, the virtual machine, and what KubeVirt
created from it (DataVolume, PVC, VirtualMachineInstance).

![Application vm-demo](images/web-consoles/hci-argocd-vm-demo.png)

The console of hci01: in its status, Storage (ODF) and OpenShift Virtualization next to the cluster; in its menu,
the entries they add (Virtualization, Migration, Storage > Data Foundation).

![Overview of hci01](images/web-consoles/hci-console-overview.png)

**Virtualization > VirtualMachines**: the VM `fedora-vlan22`, its state, its node, its operating system read by the
guest agent, its VNC console.

![Virtual machine fedora-vlan22](images/web-consoles/hci-vm-overview.png)

**Configuration > Network**: its two interfaces, `default` (pod network, masquerade) and `vlan22` (bridge on the
NetworkAttachmentDefinition of topology localnet), with the MAC addresses that cloud-init matches.

![Network of the VM](images/web-consoles/hci-vm-network.png)

**Storage > Data Foundation > Storage cluster**: Ceph in internal mode, raw capacity of the three OSDs (3 x 100 GiB).

![Storage cluster](images/web-consoles/hci-odf-storage-cluster.png)

**Networking > Node network configuration**: the network of each node as NMState sees it. On each one, `br-ex` on
`ens3` (the machine network) and `br-trunk` on `ens4` (the trunk of the virtual machines).

![Node network configuration](images/web-consoles/hci-node-network.png)

### hci01 with OpenShift AI (part 20)

The same cluster after its change of profile: OpenShift Virtualization and its VM gone, OpenShift AI 3.6 on Ceph.
`https://rh-ai.apps.hci01.lab.test`, **Log in with OpenShift**, then the `kubeadmin` of hci01.

![OpenShift AI on hci01](images/web-consoles/hci-rhoai-dashboard.png)

The project `demo-ai` that `ztp/scripts/rhoai-project.sh hci01` creates: a workbench (its storage on Ceph RBD), an S3
connection on the Multicloud Object Gateway of ODF, a pipeline server.

![Project demo-ai on hci01](images/web-consoles/hci-rhoai-demo-ai.png)

## The OKD lab

The same pages on the OKD lab of part 18 (disconnected, 2026-12-12): OKD logo, OKD versions, and Open Data Hub
instead of OpenShift AI.

| | |
| --- | --- |
| ![Fleet management, OKD](images/web-consoles/okd/fleet-clusters.png) Fleet management: hub OKD 5.0, spoke03 OKD 4.22 | ![Policies, OKD](images/web-consoles/okd/fleet-governance.png) The `okd-*` policies |
| ![Installation of spoke03, OKD](images/web-consoles/okd/fleet-spoke03.png) spoke03 installed by ZTP | ![Argo CD, OKD](images/web-consoles/okd/argocd-clusters-tree.png) Argo CD on Gitea, `siteconfig-okd-disconnected` |
| ![Console of spoke03, OKD](images/web-consoles/okd/spoke-console-overview.png) Console of the OKD spoke | ![Open Data Hub](images/web-consoles/okd/odh-dashboard.png) Open Data Hub: `https://odh-dashboard-opendatahub.apps.spoke03.lab.test` |

