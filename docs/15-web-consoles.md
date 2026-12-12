# 15. The web consoles of the lab

Every cluster and service of the lab has a web interface. This page lists their addresses, how to log in, and
what each one looks like. The screenshots come from the OKD lab of
[ztp/README.md part 18](../ztp/README.md#18-the-same-lab-with-okd), disconnected, on 2026-12-12: hub OKD 5.0,
spoke03 OKD 4.22. The OpenShift lab has the same addresses, a Red Hat logo, and OpenShift AI instead of Open
Data Hub.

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
| Assisted Installer (podman, installs the hub) | `http://192.168.8.80:8080` (API `http://192.168.8.80:8090`) | none |
| **Spoke** console | `https://console-openshift-console.apps.<spoke>.lab.test` | `kubeadmin` of the spoke |
| OpenShift AI (OpenShift lab) | `https://rh-ai.apps.<spoke>.lab.test` | OpenShift login of the spoke |
| Open Data Hub (OKD lab) | `https://odh-dashboard-opendatahub.apps.<spoke>.lab.test` | OpenShift login of the spoke |
| S3 endpoint (MCG or NooBaa) | `https://s3-openshift-storage.apps.<spoke>.lab.test` | keys of an ObjectBucketClaim (API, no web page) |
| Workloads of the OpenShift lab | `https://rag-chat-rag-demo.apps.spoke03.lab.test`, `https://mnist-rhoai-demo.apps.spoke03.lab.test` | none ([ztp/README.md parts 10, 11](../ztp/README.md)) |
| **Mirror registry** Quay (disconnected lab) | `https://registry.lab.test:8443` | `admin` |
| Git mirror Gitea (disconnected lab) | `http://git.lab.test:3000/lab/assisted-installer-deepdive` | none to browse |
| Image server (disconnected lab) | `http://images.lab.test` | none; files only, no directory listing |
| BMC of the spokes (sushy-tools) | `http://192.168.8.83:8100/redfish/v1/Systems` | `admin`, `/etc/sushy/bmc-password` (Redfish API, no web page) |

`<spoke>` is the name of the spoke: `spoke03` today. The single-node clusters of this repository (`scripts/deploy-*.sh`)
use the same pattern, `https://console-openshift-console.apps.<cluster>.lab.test`.

## The hub

### OpenShift console

The console of the hub. Its perspective switcher (top left) holds the Fleet management perspective, the one ACM
adds. The blue banner reminds you that `kubeadmin` is a temporary account: fine for a lab.

![Overview of the hub](images/web-consoles/hub-console-overview.png)

### Fleet management

**Home > Overview**: every cluster the hub manages, their versions, their policies. Here, the hub itself
(`local-cluster`, OKD 5.0) and spoke03 (OKD 4.22), 11 policies without violation.

![Fleet management overview](images/web-consoles/fleet-overview.png)

**Infrastructure > Clusters**: the list of the clusters. spoke03 was installed by ZTP: its infrastructure is the host
inventory (Assisted Installer), and it carries the `ztp-done` label set by TALM.

![List of the clusters](images/web-consoles/fleet-clusters.png)

Click a cluster for its installation: start and end, the URL of its console, `kubeadmin` (the password is hidden,
the button copies it), its kubeconfig and the installation logs. It's the quickest way to reach a new spoke.

![Installation of spoke03](images/web-consoles/fleet-spoke03.png)

**Governance > Policies**: the policies of [ztp/README.md part 6](../ztp/README.md), one line each, with the
number of clusters that violate them. *Managed externally* = created by Argo CD from Git, not by hand.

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

Two Applications: `clusters` (the ClusterInstances, from `ztp/siteconfig*`) and `policies` (`ztp/policies*`), with
the Git repository, branch and folder each one follows.

![Applications](images/web-consoles/argocd-applications.png)

The tree of an Application: everything it created from Git, and the commit it is synced to. Here the
ClusterInstance of spoke03, its namespace, its two ClusterImageSets and the ConfigMap of its install manifests.

![Tree of the clusters Application](images/web-consoles/argocd-clusters-tree.png)

### Assisted Installer

The Assisted Installer in podman that installed the hub ([docs/00-lab-setup.md](00-lab-setup.md)). It shows the clusters it
installed itself, not the spokes: those are installed by the Assisted Installer inside the hub, and show in Fleet
management.

![Assisted Installer](images/web-consoles/assisted-installer-ui.png)

## A spoke

### OpenShift console

The console of spoke03, with its own `kubeadmin` (`credentials/pwd-spoke03`). Same console as the hub, without
Fleet management: a spoke manages nobody.

![Overview of spoke03](images/web-consoles/spoke-console-overview.png)

### Open Data Hub, OpenShift AI

The dashboard of Open Data Hub on the OKD spoke: data science projects, workbenches, pipelines, models. On the
OpenShift spoke, OpenShift AI has the same dashboard with a Red Hat banner, at `https://rh-ai.apps.spoke03.lab.test`.
Log in with **Log in with OpenShift**, then the `kubeadmin` of the spoke.

![Open Data Hub](images/web-consoles/odh-dashboard.png)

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
