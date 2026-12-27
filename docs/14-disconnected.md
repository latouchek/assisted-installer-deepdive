# A disconnected lab

So far every node of the lab pulls its images from `quay.io` and `registry.redhat.io`, its discovery ISO from
`mirror.openshift.com`, and Argo CD reads GitHub. In a disconnected (air-gapped) installation the clusters reach
none of them: everything they need is copied first into the lab, and the nodes only talk to the lab.

This page builds that, on the two-host lab of [docs/13](13-lab-subnet.md) (hub host `192.168.8.80`, spokes host
`192.168.8.83`, VMs on the LAN):

1. services on the hub host: a mirror registry, a web server for the RHCOS ISOs, a Git server;
2. the mirror: the OpenShift releases, the operators and a few more images, copied with `oc-mirror`;
3. a boundary: the VMs reach the LAN and nothing else;
4. the hub installed from the mirror by the Assisted Installer, itself run from the mirror;
5. the spokes installed by GitOps ZTP from the mirror ([ztp/README.md](../ztp/README.md), part 17).

The connected path of the guide does not change: the disconnected one is switched on by a few variables of
`config/local.env`.

| | Connected | Disconnected |
| --- | --- | --- |
| Images of the nodes | `quay.io`, `registry.redhat.io` | `registry.lab.test:8443/mirror` (Quay on the hub host) |
| Discovery ISO | `mirror.openshift.com` | `http://images.lab.test` (nginx on the hub host) |
| Operator catalog | `redhat-operators` of OperatorHub | the mirrored catalog, under the same name |
| Git of Argo CD | GitHub | `http://git.lab.test:3000` (Gitea, a mirror of GitHub) |
| Updates | `api.openshift.com` | the release images mirrored (graph image for an OpenShift Update Service) |
| The VMs reach | the Internet | the LAN only |

## How it fits together

```mermaid
graph LR
  subgraph NET [Internet]
    RH[quay.io<br/>registry.redhat.io<br/>mirror.openshift.com]
    GH[GitHub]
  end
  subgraph INTEL [Hub host 192.168.8.80]
    OM[oc-mirror] --> Q[(Quay<br/>registry.lab.test:8443)]
    NG[nginx<br/>images.lab.test]
    GT[Gitea<br/>git.lab.test:3000]
    AI[Assisted Installer pod]
    HUB[hub VM .41<br/>ACM, Argo CD, TALM]
  end
  subgraph MINI [Spokes host 192.168.8.83]
    SU[sushy-tools<br/>Redfish]
    SP[spoke03 VM .42]
  end
  RH -- mirror --> OM
  RH -- RHCOS ISOs --> NG
  GH -- pull mirror --> GT
  Q --> AI
  Q --> HUB
  Q --> SP
  NG --> AI
  NG --> HUB
  GT --> HUB
  HUB -- Redfish --> SU
  SU -- virtual media --> SP
  HUB -- install, policies --> SP
  HUB -. blocked .-x RH
  SP -. blocked .-x RH

  classDef internet fill:#eeeeee,stroke:#999999,stroke-dasharray: 4 3,color:#555555
  classDef service fill:#fde2c4,stroke:#d9822b,color:#4a2a00
  classDef hub fill:#cfe2ff,stroke:#2b6cb0,color:#0b2545
  classDef spoke fill:#d1e7dd,stroke:#2f855a,color:#0b3d20
  class RH,GH internet
  class OM,Q,NG,GT,AI,SU service
  class HUB hub
  class SP spoke
  linkStyle 13,14 stroke:#c53030,stroke-width:2px
```

Orange: the services of the lab, on the hosts, which keep the Internet. Blue and green: the VMs of the clusters,
which only reach the LAN (red: the boundary of step 3).

| Service | Where | Address | Script |
| --- | --- | --- | --- |
| Lab CA (signs the registry certificate) | hub host | `/opt/airgap/ca/lab-ca.pem` | [airgap/lab-ca.sh](../airgap/lab-ca.sh) |
| Mirror registry (all-in-one Quay) | hub host | `https://registry.lab.test:8443`, organization `mirror` | [airgap/setup-registry.sh](../airgap/setup-registry.sh) |
| RHCOS ISOs (nginx) | hub host | `http://images.lab.test/pub/openshift-v4/...` | [airgap/setup-images.sh](../airgap/setup-images.sh) |
| Git (Gitea, pull mirror of GitHub) | hub host | `http://git.lab.test:3000/lab/assisted-installer-deepdive.git` | [airgap/setup-gitea.sh](../airgap/setup-gitea.sh) |
| Boundary (nftables) | both hosts | VMs `ba:bb:cc:11:*` -> LAN only | [airgap/airgap-boundary.sh](../airgap/airgap-boundary.sh) |

All the settings are in [airgap/airgap.env](../airgap/airgap.env); `config/local.env` overrides them.

## Step 1. Services on the hub host

Prerequisites: podman, the Red Hat pull secret in `pull-secret.json`, and two downloads in `/opt/airgap/tools`:
the mirror registry for Red Hat OpenShift (`mirror-registry-amd64.tar.gz`, console.redhat.com, Downloads; 2.0.x
here) and `oc-mirror` (`https://mirror.openshift.com/pub/openshift-v4/x86_64/clients/ocp/stable-4.22/oc-mirror.tar.gz`,
checked against `sha256sum.txt`).

DNS first, on every host that answers DNS for the lab (dnsmasq of both hosts here):

```bash
cp airgap/dnsmasq-airgap.conf /etc/dnsmasq.d/airgap.conf && systemctl restart dnsmasq
```

Then, on the hub host:

```bash
airgap/setup-registry.sh     # CA, Quay, admin user, /opt/airgap/auth.json
airgap/setup-images.sh       # nginx + RHCOS 4.22.24 and 5.0.3 live ISOs (RHCOS_ISOS)
airgap/setup-gitea.sh        # Gitea + organization lab + pull mirror of this repository
```

Expected: `Registry: https://registry.lab.test:8443`, `Image server: http://images.lab.test (200)`,
`Git: http://git.lab.test:3000/lab/`. Each script can be run again: what exists is kept.

What the scripts do that the products do not:

- **The certificate.** The CA that mirror-registry generates has no `subjectKeyIdentifier` and its server
  certificate no `authorityKeyIdentifier`. Python 3.14 (strict X.509 by default) refuses it: `invalid CA
  certificate`. `lab-ca.sh` creates a proper CA and certificate, `setup-registry.sh` makes Quay serve them. This CA
  goes everywhere: the hosts, the Assisted Installer, the nodes.
- **The admin user.** On Fedora 45, the installer of mirror-registry 2.0.13 checked the health of Quay before it
  answered, failed, and did not create the user. `setup-registry.sh` creates it with `POST /api/v1/user/initialize`.
- **Organizations.** The Quay API refuses a password for creating an organization (`CSRF token was invalid or
  missing`): `FEATURE_CREATE_NAMESPACE_ON_PUSH` lets the first push create `mirror`.
- **Credentials.** `/opt/airgap/auth.json` is the pull secret plus the registry: oc-mirror, podman and the clusters
  use it. Copy it to the other host too (ZTP: the pull secret of the spokes).

Copy the CA to the other host, it pulls nothing but its tools check it:

```bash
scp root@192.168.8.80:/opt/airgap/ca/lab-ca.pem /etc/pki/ca-trust/source/anchors/lab-airgap-ca.pem && update-ca-trust
```

## Step 2. The mirror

```mermaid
graph LR
  subgraph SRC [Red Hat]
    R1[release images<br/>quay.io/openshift-release-dev]
    R2[operator catalogs<br/>redhat-operator-index v5.0, v4.22]
    R3[other images<br/>Assisted Installer, workloads]
  end
  IS1[imageset-hub.yaml<br/>5.0 + hub operators] --> OM[oc-mirror v2<br/>mirror to mirror]
  IS2[imageset-spoke.yaml<br/>4.22 + spoke operators] --> OM
  R1 --> OM
  R2 --> OM
  R3 --> OM
  OM --> Q[(Quay<br/>registry.lab.test:8443/mirror)]
  OM --> CR[cluster-resources/hub, /spoke<br/>IDMS, ITMS, CatalogSource,<br/>signatures, UpdateService]
  CR --> D[deploy-cluster.sh<br/>prepare-hub.sh<br/>siteconfig-disconnected]

  classDef src fill:#eeeeee,stroke:#999999,color:#555555
  classDef cfg fill:#fff3bf,stroke:#b7950b,color:#4a3b00
  classDef tool fill:#fde2c4,stroke:#d9822b,color:#4a2a00
  class R1,R2,R3 src
  class IS1,IS2,CR cfg
  class OM,Q,D tool
```

Two image sets, one per OpenShift version: [airgap/imageset-hub.yaml](../airgap/imageset-hub.yaml) (5.0 from
5.0.1, ACM, MCE, TALM, OpenShift GitOps, LVM Storage, OpenShift Update Service, the Assisted Installer pod) and
[airgap/imageset-spoke.yaml](../airgap/imageset-spoke.yaml) (4.22 from 4.22.22, LVM Storage, NMState, OpenShift
AI, ODF and its dependencies, the images of `rhoai-demo`). The minimum versions are the ones the lab installs:
oc-mirror adds every newer release of each channel.

```bash
airgap/mirror.sh hub --dry-run       # the list of images: hub 726, spoke 810 (4.22), spoke-5.0 484
systemd-run --unit airgap-mirror --setenv HOME=/root $PWD/airgap/mirror.sh all
journalctl -fu airgap-mirror         # one line per try
```

[airgap/imageset-spoke-5.0.yaml](../airgap/imageset-spoke-5.0.yaml) (`airgap/mirror.sh spoke-5.0`) holds what the OpenShift 5.0 spokes need. Its
catalog has its own name, `redhat/redhat-operator-index-spoke:v5.0`: the hub set mirrors the same catalog with other packages. The
folders `siteconfig-disconnected/` and `policies-disconnected/` still name the 4.22 release and catalog: change them before a
disconnected installation of a 5.0 spoke, and add the Service Mesh images of the ingress operator of 5.0 (digests to read on a 5.0 spoke).

State of the registry at any time, from any host: `airgap/registry-status.sh`; every image of a set: `airgap/registry-status.sh --images spoke-5.0`
(after a `--dry-run`). `mirror.sh` keeps the set it mirrored: unchanged, it is skipped; changed, only what is new is copied. It stops before the
disk has less than 200 GB free (`MIN_FREE_GB`): the VMs of the host may share it. For an agent: [skills/local-registry](../skills/local-registry/README.md).

About 475 GB and several hours for `hub` and the former `spoke` (4.22); `spoke-5.0` alone took about 360 GB in 2 h 20 (2026-12-27). When a set is complete, its cluster resources are copied to
`/opt/airgap/cluster-resources/<set>`:

| File | What | Used by |
| --- | --- | --- |
| `idms-oc-mirror.yaml` | ImageDigestMirrorSet: where each image is, by digest | install-config `imageDigestSources`, discovery `registries.conf` |
| `itms-oc-mirror.yaml` | ImageTagMirrorSet: same, for images pulled by tag | day-1 manifest |
| `cs-redhat-operator-index-*.yaml` | CatalogSource of the mirrored catalog | day-1 manifest, renamed `redhat-operators` |
| `signature-configmap.yaml` | Signatures of the release images | day-1 manifest (verified updates) |
| `updateService.yaml` | UpdateService of the OpenShift Update Service | updates (not used yet) |

Points that cost time in the lab:

- **Two image sets.** With both platform channels in one set, oc-mirror looks for an upgrade path 4.22 -> 5.0
  through `stable-4.23`, which does not exist: `NoVersionsFound`.
- **defaultChannel.** v2 refuses a package whose default channel is not mirrored (`the default channel "latest"
  was filtered out`): every package of the image sets sets `defaultChannel`.
- **Dependencies.** v2 does not resolve the operator dependencies: ODF lists its 12 packages.
- **Two runs at a time** fail: they share the local cache of oc-mirror on port 55000.
- **`tls: bad record MAC`.** Uploads to Quay failed every few minutes from the hub host (rarer from the other
  host): HTTP/1.1 (`GODEBUG=http2client=0`) and 4 images at a time make it rare, and `mirror.sh` reruns until the
  set is complete (each rerun resumes). Quay checks the digest of every layer: nothing corrupt is stored.
- **CDN edges that do not answer.** Some Akamai addresses of `cdn01.quay.io` and `access.redhat.com` timed out
  from the LAN while others answered: a temporary line in `/etc/hosts` with an address that answers.
- **Signatures.** For hours `access.redhat.com` answered 500 instead of 404 after the last signature of many
  operator images, and oc-mirror failed each of them. `mirror.sh` copies the spoke set without its sigstore
  signatures (`REMOVE_SIGNATURES=spoke`): the release images keep theirs, OpenShift does not check the operator
  ones by default.
- **An OCI index.** `quay.io/sclorg/postgresql-16-c9s` could not be stored as is (`Manifest list must be
  converted ... Instructed to preserve digests`): the hub set takes `registry.redhat.io/rhel9/postgresql-16`.

## Step 3. The boundary

[airgap/airgap-boundary.sh](../airgap/airgap-boundary.sh), on each host that runs VMs, one host at a time:

```bash
airgap/airgap-boundary.sh on        # rules loaded, automatic rollback in 5 min
# from a node: curl https://quay.io fails, curl -k https://registry.lab.test:8443/health/instance answers 200
airgap/airgap-boundary.sh confirm   # rollback cancelled, rules loaded at boot (airgap-boundary.service)
airgap/airgap-boundary.sh status    # dropped packets
airgap/airgap-boundary.sh off       # back to connected
```

Two nftables tables:

- `bridge airgap`, on the forward path of `br0`: frames whose source MAC is a lab VM (`ba:bb:cc:11:*`, stable
  across VM restarts) may go to the LAN, broadcast and multicast, IPv6 link-local and ULA, and answer connections
  opened from outside. The rest is logged (`airgap-drop:`) and dropped.
- `inet airgap`, on the forward path of the host: the VM-side networks the host routes (`192.168.122.0/24`, the
  OVS VLANs) may not leave through `br0`, except to the LAN.

The traffic of the host itself goes through neither: the hosts and their containers keep the Internet. In the drop
log of the lab: Argo CD polling GitHub, telemetry, and the spokes asking public NTP servers.

## Step 4. The hub

The settings, in `config/local.env` of the hub host:

```bash
MIRROR_RESOURCES_DIR=/opt/airgap/cluster-resources/hub
MIRROR_REGISTRY=registry.lab.test:8443/mirror
MIRROR_CA_FILE=/opt/airgap/ca/lab-ca.pem
MIRROR_HOST_IP=192.168.8.80
IMAGES_URL=http://images.lab.test
PULL_SECRET_FILE=/opt/airgap/auth.json
ZTP_MIRROR_RESOURCES_DIRS=/opt/airgap/cluster-resources/hub:/opt/airgap/cluster-resources/spoke
```

The Assisted Installer from the mirror, then the hub as usual:

```bash
scripts/ai-pod.sh restart configmap-disconnected.yml
curl -s http://192.168.8.80:8090/api/assisted-install/v2/openshift-versions | jq -c keys   # ["4.22.22","5.0.1"]
scripts/deploy-sno-hub.sh
```

`ai-pod.sh render configmap-disconnected.yml` writes the files it would use to `assisted-installer/rendered/`,
to read them first.

```mermaid
graph TB
  CR[cluster-resources/hub<br/>+ lab CA] --> MP[scripts/lib/mirror.py]
  MP --> POD[AI pod<br/>pod-disconnected.yml]
  MP --> DC[deploy-cluster.sh]
  POD --> P1[images from Quay, hostAliases,<br/>registries.conf + CA in the service,<br/>RELEASE_IMAGES on the mirror, OS_IMAGES on nginx]
  DC --> C1[install-config:<br/>imageDigestSources, additionalTrustBundle]
  DC --> C2[manifests: OperatorHub without default sources,<br/>CatalogSource redhat-operators, ITMS, signatures]
  DC --> C3[discovery ISO:<br/>registries.conf + CA]
  DC --> C4[finalizing: CatalogSource again<br/>if the bootstrap lost it]

  classDef src fill:#fff3bf,stroke:#b7950b,color:#4a3b00
  classDef tool fill:#fde2c4,stroke:#d9822b,color:#4a2a00
  classDef out fill:#cfe2ff,stroke:#2b6cb0,color:#0b2545
  class CR src
  class MP,POD,DC tool
  class P1,C1,C2,C3,C4 out
```

What `deploy-cluster.sh` adds when `MIRROR_RESOURCES_DIR` is set ([scripts/lib/mirror.py](../scripts/lib/mirror.py)
turns the oc-mirror files into each format):

| Where | What | Why |
| --- | --- | --- |
| install-config | `imageDigestSources`, `additionalTrustBundle` (policy `Always`) | the nodes pull the release from the mirror and trust it |
| discovery ISO | `/etc/containers/registries.conf`, the CA | the discovery agent pulls its images from the mirror |
| manifests | OperatorHub `disableAllDefaultSources`, CatalogSource `redhat-operators` on the mirrored catalog, ITMS, release signatures | operators from the mirror, under the source name the Assisted Installer uses for LVM Storage |
| finalizing | the CatalogSource again, if missing | see below |

Expected: the same steps as a connected installation, and every pod image of the hub from
`registry.lab.test:8443` or from the release (`oc get pods -A -o jsonpath='{..image}'`).

Two surprises of the first run:

- **The catalog was missing after the installation.** On a single node, the bootstrap can end before OLM has
  created the `CatalogSource` kind: the manifest is dropped, LVM Storage waits for its catalog and the cluster
  stays in `finalizing`. `deploy-cluster.sh` now applies it again during `finalizing`.
- **The default catalog cannot serve a mirrored catalog.** Keeping the default `redhat-operators` source with a
  tag mirror looks simpler, but its pod (`extract-content`, cache integrity check) refuses the catalog oc-mirror v2
  rebuilt: `integrity check failed: cache requires rebuild`. A CatalogSource of our own (no `extract-content`)
  builds its cache at start; named `redhat-operators`, it is not removed by the marketplace operator.

Then the ZTP hub, same as connected (`ztp/scripts/prepare-hub.sh`): with `MIRROR_REGISTRY` set it gives the
mirrors and the CA to the spokes and takes the ISOs from nginx (part 17 of the ZTP guide).

### How long

| Step | Connected (2026-12-09) | Disconnected (2026-12-11) |
| --- | --- | --- |
| Host discovered | 1 min 40 | 1 min 41 |
| Installation to 80% | 10 min 30 | 10 min 30 |
| Finalizing | 24 min 30 | 29 min (20 min waiting for the lost catalog) |
| Day 2 | 11 min 30 | 8 min |
| Total | 49 min | 50 min |

The mirror does not make the installation faster: on a single node the time goes to the operators starting one
after the other, not to the downloads. It makes it independent of the Internet.

## With OKD

The same services carry an OKD lab (hub OKD 5.0, spoke OKD 4.22): `airgap/mirror-okd.sh` mirrors the OKD releases,
the operator catalog of the lab and `airgap/imageset-okd.yaml` into `cluster-resources/okd`, and
`configmap-okd-disconnected.yml` starts the Assisted Installer. Steps, timings and the issues found:
[ztp/README.md part 18](../ztp/README.md#step-52-the-disconnected-okd-lab).

## Back to connected

```bash
airgap/airgap-boundary.sh off          # on each host
# config/local.env: remove the MIRROR_* lines and PULL_SECRET_FILE, then
scripts/ai-pod.sh restart
```

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| `oc-mirror`: `NoVersionsFound ... "stable-4.23"` | Two platform channels in one image set | One image set per OpenShift version |
| `oc-mirror`: `the default channel "..." was filtered out` | Default channel of the package not mirrored | `defaultChannel` on the package |
| `oc-mirror`: `listen tcp 127.0.0.1:55000: address already in use` | Two runs at the same time | One run at a time |
| `oc-mirror`: `tls: bad record MAC` on a `PATCH .../blobs/uploads` | Parallel uploads to the nginx of Quay | `GODEBUG=http2client=0`, `--parallel-images 4`, rerun (`airgap/mirror.sh`) |
| `oc-mirror`: `dial tcp 23.x.x.x:443: i/o timeout` on `cdn01.quay.io` or `access.redhat.com` | An Akamai edge that does not answer from the LAN | `/etc/hosts` line with an address that answers (`curl --resolve`), removed after |
| `oc-mirror`: `reading signature ... 500 Internal Server Error` | The signature server answers 500 instead of 404 after the last signature | `--remove-signatures` for operator images (`REMOVE_SIGNATURES`) |
| `oc-mirror`: `failed to setup default cache directory: $HOME is not defined` | Run as a systemd unit | `--setenv HOME=/root` |
| `Manifest list must be converted ... Instructed to preserve digests` | An OCI image index the registry does not store as is | Another build of the image (`rhel9/postgresql-16`) |
| `oc-mirror`: `manifest invalid`, then `skipping operator bundle` | An image in a format Quay refuses; oc-mirror leaves out the bundle of its operator | Nothing to do: `airgap/mirror.sh` copies the bundle and names the refused images |
| An image copied by hand is there, then `manifest unknown` an hour later | Quay deletes the images without a tag | Copy it with a tag (`sha256-<digest>`), never only by digest |
| Python: `certificate verify failed: invalid CA certificate` | CA of mirror-registry without `subjectKeyIdentifier` | `airgap/lab-ca.sh` and `setup-registry.sh` |
| Quay API: `CSRF token was invalid or missing` | Organization creation with a password | `FEATURE_CREATE_NAMESPACE_ON_PUSH` |
| `podman`: `unauthorized` after a restart of Quay | Login lost | `podman login`, or `--authfile /opt/airgap/auth.json` |
| AI pod: `name "assisted-installer" is in use` on `ai-pod.sh restart` | `down` could not read the unfilled `pod-disconnected.yml` (fixed) | `podman pod rm -f assisted-installer` |
| AI pod cannot resolve `registry.lab.test` | podman containers ask the DNS server of the uplink (the router) | `hostAliases` of `pod-disconnected.yml` |
| Installation stuck in `finalizing`, Subscription `lvms-operator` without CSV, no CatalogSource | Catalog manifest lost at the end of the bootstrap | `deploy-cluster.sh` applies it again; by hand: `scripts/lib/mirror.py catalog-source <dir> redhat-operators \| oc apply -f -` |
| Catalog pod `CrashLoopBackOff`: `integrity check failed: cache requires rebuild` | Default marketplace source serving an oc-mirror v2 catalog | A CatalogSource of our own (above) |
| `installer-N-<node>` pods in `Error` during the installation | API timeouts while the static pods roll out on a single node | Nothing: retried by the operators |
| `istiod-openshift-gateway` in `openshift-ingress` in `ImagePullBackOff` (`registry.redhat.io/openshift-service-mesh/istio-pilot-rhel9@sha256:...`), OpenShift AI policies stay NonCompliant | The ingress operator deploys the Gateway API of OpenShift AI 3 with Service Mesh images pinned in its code: in no catalog and not in the release | Mirror them (`additionalImages` of `airgap/imageset-spoke.yaml`, digests from `oc -n openshift-ingress get cm -o yaml`), then delete the istiod pod |
| `WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED` | New node, same address | `ssh-keygen -R <address>` |
