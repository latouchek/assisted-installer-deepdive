---
name: local-registry
description: "Local (mirror) registry of the OpenShift lab: state, images of a new OpenShift version, operator or model server, disk, Quay, image server, Git mirror, network boundary, and what an offline installation needs. Use when asked to fill, update, check, repair or clean the local registry, to add images to it, or when a disconnected cluster cannot pull an image."
version: 1.1.0
author: assisted-installer-deepdive
platforms: [linux]
prerequisites:
  commands: [podman, skopeo, jq, curl, openssl, ssh]
metadata:
  hermes:
    tags: [OpenShift, Quay, MirrorRegistry, ocMirror, Disconnected, AirGap, ImageSet, IDMS, CatalogSource]
    category: devops
    related_skills: [hci-cluster, assisted-installer-lab, ztp-lab]
---

# Local registry of the lab

Quay (`https://registry.lab.test:8443`), an image server for the live ISOs and a Git mirror, on one host (`AIRGAP_HOST_IP` of
`airgap/airgap.env`), data in `/opt/airgap`. Guide: `docs/14-disconnected.md`. Installing from the registry is the job of two other
skills: the hub `assisted-installer-lab` (procedure 8), a spoke `ztp-lab` (procedure 1b).

**Today there is no local registry**: its host (192.168.8.80) was installed again on 2026-12-30 and the images are gone. hci-cluster pulls from the Internet and
keeps its own images in the registry of the cluster. Kept: certificates, passwords, settings (`/root/backup-host80` on the control host, secret: never print).

Run everything from the root of the repository. `airgap/registry-status.sh` works from any host of the lab; every other script runs
**on the host of the registry**.

## Hard rules
1. **Git**: never commit on `main`, never push `main`, never merge: a branch and a pull request that the user merges.
2. **Never print** `/opt/airgap/auth.json`, `/opt/airgap/quay/admin-password`, `/opt/airgap/gitea-admin-password`: say where they are.
3. **Ask the user first** for: a mirror (hours, hundreds of GB), any deletion (image, set, `/opt/airgap`), the boundary `on` or `off`,
   a restart of Quay, a line in `/etc/hosts`.
4. **One mirror at a time**, never with less than 200 GB free: the VMs of the host may share the disk, and a full disk stops them.
   `airgap/mirror.sh` enforces both; never get round it by starting `oc-mirror` by hand.
5. **Never claim that an image is there without `--images`**: a set can end "complete" and lack what the registry refused.
6. A cluster that cannot pull an image: a missing image or setting to repair here. Never open the boundary to get past it.

## Start here

```mermaid
flowchart TD
  A[Task] --> H{Is it for hci-cluster?}
  H -->|yes| HC[It pulls from the Internet: read the event of the pod<br/>own image: registry of the cluster, skill hci-cluster]
  H -->|no| S[airgap/registry-status.sh]
  S -->|nothing answers: not installed| B[Loop 7: install it again] --> S
  S -->|KO| R[Loop 1: repair] --> S
  S -->|a mirror is running| W[Loop 3: wait]
  S -->|0 KO| Q{What is asked?}
  Q -->|is it there?| I[registry-status.sh --images set]
  Q -->|new version, operator, image| M[Loop 2: mirror] --> I
  Q -->|a cluster cannot pull| P[Loop 4: missing image]
  Q -->|offline installation| O[Loop 5: point the clusters at it]
  Q -->|free disk| D[Show sizes and sets, the user chooses]
  P -->|not in a list| M
  P -->|in the registry| O
  I -->|KO| M
  I -->|0 KO| Z[Report: numbers, refused images, what was not tested]
```

| You are about to | Use |
| --- | --- |
| check Quay, the disk, the sets, the versions one by one | `airgap/registry-status.sh` |
| look for images one by one with skopeo | `airgap/registry-status.sh --images <set>` (needs the list of a `--dry-run`) |
| know if an operator exists for an OpenShift version, and its channels | `ztp/scripts/catalog-channels.sh <5.0> [operator]` |
| run oc-mirror, write a retry loop, watch the disk | `airgap/mirror.sh <set>`: it retries, resumes, stops before the disk is full |
| count the images before a mirror | `airgap/mirror.sh <set> --dry-run` |
| copy the bundle that oc-mirror left out | nothing: `airgap/mirror.sh` does it |
| install or repair Quay, its certificate, its user | `airgap/setup-registry.sh`; certificate: `airgap/lab-ca.sh` |
| download a live ISO | `RHCOS_ISOS="5.0/<release>" airgap/setup-images.sh` |
| mirror this repository for Argo CD | `airgap/setup-gitea.sh` |
| cut or give back the Internet to the VMs | `airgap/airgap-boundary.sh status`, then `on`, `confirm` or `off` |
| mirror OKD | `airgap/mirror-okd.sh` (`docs/14-disconnected.md`, With OKD) |

The image sets are the files `airgap/imageset-<set>.yaml`: `hub`, `spoke` (4.22), `spoke-5.0`, `okd`. **One set per OpenShift version.**

## The loops (each one has an end)

**The same check failing twice after the same fix, or three rounds in all: stop, report what was tried and seen, ask.** A try of
`mirror.sh` is not a round: it retries by itself.

1. **Repair**: `airgap/registry-status.sh` → the first `KO` and the command it names → agreement of the user (rule 3) → fix → again,
   until 0 KO.
2. **Mirror** (graph below): edit the set → `--dry-run` → agreement → mirror → `--images` → PR.
3. **Wait**: `systemctl is-active lab-mirror` and the last line of `/opt/airgap/oc-mirror/mirror.log`, not more often than every 20 min, until the unit has
   ended. End of the unit: `journalctl -u lab-mirror -n 20`. `complete` → `--images`. Exit 3 → disk, ask. Exit 1 → the table of errors.
4. **Missing image**: read the exact name in the event of the pod → is it in the registry (`skopeo inspect --authfile
   /opt/airgap/auth.json docker://registry.lab.test:8443/mirror/<path>`)? Yes → a setting of the cluster (IDMS, ITMS, catalog, pull
   secret, CA): loop 5. No → add it to the set: loop 2. → the pod pulls it.
5. **Point the clusters at it** (table below): change every place → `ztp/scripts/render-policies.sh --check` → `airgap/registry-status.sh` lists the
   version as `OK` for `ztp/siteconfig-disconnected` → PR → installation with the other skill.
6. **Keep the lesson**: a problem not in the table of `docs/14-disconnected.md` → a check in a script if a machine can see it, else a line
   there → the graph, loop and table that changed → `skills/check-skills.sh` → same PR.
7. **Install it again** (graph below): only if the user wants an offline lab. Hours, and hundreds of GB.

### Loop 7: install the registry again

```mermaid
flowchart LR
  A[Ask: which host, which sets, 400 GB, hours] --> D{200 GB free after it?}
  D -->|no| X[Stop: another disk]
  D -->|yes| C[lab-ca.sh, or the CA of the copy] --> R[setup-registry.sh] --> I[setup-images.sh] --> G[setup-gitea.sh]
  G --> S[registry-status.sh] -->|KO, 3 rounds at most| R
  S -->|services OK, sets empty| M[Loop 2: mirror, one set at a time]
```

### Loop 2: mirror

```mermaid
flowchart TD
  A{Same OpenShift version as a set?} -->|yes| E[Edit the file of the set on a branch]
  A -->|no| N[Copy the closest set, new name; a catalog mirrored twice needs its own targetCatalog] --> E
  E --> C[catalog-channels.sh: channels of each operator]
  C --> D[mirror.sh set --dry-run]
  D -->|error| C
  D -->|number of images| Y{Disk and duration told, user agrees?}
  Y -->|no| STOP[Stop]
  Y -->|yes| M[systemd-run ... mirror.sh set]
  M --> W[Loop 3: wait]
  W -->|exit 3: disk| STOP
  W -->|exit 1: errors| T[Table of errors of the guide] -->|new fix| M
  T -->|same error twice| STOP
  W -->|complete| I[registry-status.sh --images set]
  I -->|KO| M
  I -->|0 KO, WARN = refused images| P[PR: numbers, size, refused images]
```

```bash
airgap/mirror.sh <set> --dry-run
systemd-run --unit lab-mirror --setenv HOME=/root $PWD/airgap/mirror.sh <set>
airgap/registry-status.sh --images <set>        # about 10 s; the list is the one of the last --dry-run
```

- A new set also goes in the list of names of `airgap/mirror.sh` (`case "$SETS"`), and in `REMOVE_SIGNATURES` if it is a set of spokes.
- oc-mirror does not follow the dependencies of an operator: list each package, each with its `defaultChannel`.
- Sizes seen: `spoke-5.0`, 484 images, about 360 GB, 2 h 20 (2026-12-27); model servers and GPU drivers are the heaviest.
- `mirror.sh` keeps the set it mirrored in `/opt/airgap/oc-mirror/.done-<set>`: unchanged → skipped, changed → only what is new is copied.
- An image refused for its format (`manifest invalid`) stays out: name it in the report, with what will not work without it.
- **Quay deletes an image without a tag** after a while: a copy by hand always has a tag (`sha256-<digest>` for oc-mirror).

### Loop 5: every place that names a version

| Place | What |
| --- | --- |
| `ztp/siteconfig-disconnected/clusterimagesets.yaml` | the release image on the registry |
| `ztp/siteconfig-disconnected/kustomization.yaml` | the ClusterImageSet of the spoke |
| `ztp/siteconfig-disconnected/manifests/` | the catalog, the mirrors by tag |
| `ztp/policies-disconnected/source-crs/mirror-catalog/catalogsource.yaml` | the catalog, again |
| `config/local.env` of the hub host | `MIRROR_RESOURCES_DIR`, `ZTP_MIRROR_RESOURCES_DIRS`: `/opt/airgap/cluster-resources/<set>` |
| image server | the live ISO of the minor version |

State on 2026-12-27, before the registry was lost: the lab was **connected**. These files name 4.22 for the spokes; the 5.0 images were in the registry, but **no 5.0 spoke
was ever installed from it**. Still to do for that: the catalog `redhat-operator-index-spoke:v5.0` in both CatalogSources, a second
one for the certified catalog (GPU Operator), the Service Mesh images that the ingress operator names in its code (table of `docs/14-disconnected.md`).

## Pitfalls
- "It answers" is not "it is complete": the health page of Quay says nothing about the images.
- `tls: bad record MAC`, timeouts of `cdn01.quay.io`, errors 500 of the signature server: `mirror.sh` retries, let it.
- A set mirrored for the hub and one for the spokes that use the same catalog name overwrite each other: `targetCatalog`.
- The scripts of the host of the registry come from its own copy of the repository: after a merge, `git pull --ff-only` there too.
