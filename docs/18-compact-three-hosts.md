# Plan: `hci-cluster`, one OpenShift cluster on the three hosts, without ZTP

**Status: first plan, 2026-12-27. Nothing here was tested.** Goal: a compact cluster (3 control-plane nodes that also run the
applications), one node VM per host, with the features the hub and the spokes give today.

## Shape

```mermaid
flowchart TB
  AI[Assisted Installer on .80] --> N0 & N1 & N2
  subgraph H80 [.80, 93 GiB]
    N0[node 0<br/>RTX 3070]
  end
  subgraph H82 [.82, 60 GiB]
    N1[node 1<br/>RTX 5080]
  end
  subgraph H83 [.83, 123 GiB]
    N2[node 2<br/>the largest]
  end
  N0 <-->|etcd, Ceph on the LAN| N1 <--> N2 <--> N0
  GIT[This repository] --> CD[Argo CD in the cluster] --> F[Operators, OpenShift AI, S3, workspaces, models]
```

| Host | RAM | Node (proposal) | GPU | LAN |
| --- | --- | --- | --- | --- |
| .80 | 93 GiB | 12 vCPU, 72 GiB | RTX 3070 | 2.5 Gb/s |
| .82 | 60 GiB | 20 vCPU, 50 GiB | RTX 5080 | 2.5 Gb/s |
| .83 | 123 GiB | 28 vCPU, 100 GiB | none | 10 Gb/s |

About 222 GiB for the cluster. It **cannot run next to the hub and the spokes**: the same RAM and the same GPUs.

## Why it can work
- The minimum with ODF is 12 cores and 40 GiB per node (`docs/08-compact-odf-ai.md`): each host has it. The 2 nodes that stay keep the quorum when one host stops.
- All hosts have their VMs on the LAN (`br0`), under 1 ms from .83 (ping, 2026-12-27).
- `ztp/lab/terraform/spoke` already creates a VM on another host (`libvirt_uri`), with a GPU (`pci_passthrough`), one workspace per node.

## The features: what replaces ZTP

| Today | On this cluster |
| --- | --- |
| SiteConfig, TALM, hub | Assisted Installer and its API, as `docs/03-compact.md` |
| Policies of ACM | The same `ztp/policies/source-crs`, applied by Argo CD inside the cluster, in waves. To redo: what the policies read on the hub with templates (CA, login) |
| LVM Storage, shared S3 of spoke03 | ODF: Ceph on the 3 nodes and its S3. No more CA of another cluster to copy |
| GPU of the hub, GPU of spoke04 | Both in one cluster: GPU Operator, each model placed on its card by the label of the node |
| OpenShift AI on three clusters | One, on day 2: the Assisted Installer refuses it without 2 workers |
| Workspaces, users, RAG, model serving, `lab-admin` | The same manifests, on the cluster itself |
| Hub troubleshooter | To adapt: one cluster instead of three |
| ZTP, several clusters | Lost by choice. ACM can stay out |

## Risks, by order
1. **RAM of .82**: control plane, Ceph and the model on 50 GiB. Test first.
2. **etcd** needs a fast disk on each host: measure with `fio` before the installation. Ceph writes three times over 2.5 Gb/s.
3. **A host that stops**: the cluster stays, but its GPU model is lost, and the other nodes need room for the pods.
4. **OpenShift 5.0**: the compact profile was validated on 4.21 with OpenShift AI 2.25. Check ODF and OpenShift AI on 5.0 with three nodes.
5. `terraform/compact` knows one host only.

## Steps

```mermaid
flowchart LR
  A[1 Measure: disks, RAM, network] --> B[2 VMs on three hosts] --> C[3 Cluster and ODF] --> D[4 Argo CD in the cluster: operators, login] --> E[5 GPUs and models] --> F[6 S3, OpenShift AI, workspaces] --> G[7 Applications] --> H[8 Stop one host: does it hold?] --> I[9 Skill, graph, loop, build-next]
```

## Decided (2026-12-27)
- After the Hermes test, as a **separate skill** with its own graphs and loops. No ACM.
- Name `hci-cluster`, domain `hci-cluster.lab.test`. Not to be confused with `hci01`, the three-node spoke of ZTP on one host.

| Name | Address | MAC of the VM | On the router |
| --- | --- | --- | --- |
| `api`, `api-int` | 192.168.8.60 | none (virtual address) | name |
| `*.apps` | 192.168.8.61 | none (virtual address) | name |
| `hci-cluster-node0` (.80) | 192.168.8.62 | `ba:bb:cc:11:62:20` | reservation, name |
| `hci-cluster-node1` (.82) | 192.168.8.63 | `ba:bb:cc:11:63:20` | reservation, name |
| `hci-cluster-node2` (.83) | 192.168.8.64 | `ba:bb:cc:11:64:20` | reservation, name |

They are outside the DHCP range of the router (.100 to .249), and were free that day (no reservation, no answer to ARP).
Still to do in step 2: the dnsmasq of .80 and .83 answer for `lab.test` themselves and do not know these names yet.
