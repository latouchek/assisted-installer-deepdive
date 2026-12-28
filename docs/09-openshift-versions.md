# 9. OpenShift versions and Assisted Installer updates

## Choose the OpenShift version of a cluster

The version comes from `OCP_VERSION` in `config/lab.env` (default `5.0`). Set it there, or for one
run on the command line:

```bash
OCP_VERSION=5.0 scripts/deploy-sno.sh
OCP_VERSION=4.22 scripts/deploy-compact.sh
```

Give a minor version (`4.22`): the Assisted Installer installs the release it lists for that minor.
A full version (`4.22.22`) works only if it is exactly the one listed. The deploy scripts stop
before creating anything if the version is not offered.

What the running Assisted Installer offers, `*` marking the default:

```bash
source config/lab.env
curl -s $API/openshift-versions | jq -r 'to_entries[] | "\(.key)\(if .value.default then " *" else "" end)  \(.value.support_level)"'
```

Check that the features and operators you need are supported on that version before deploying:

```bash
curl -s "$API/support-levels/features?openshift_version=5.0&cpu_architecture=x86_64" | jq .features
```

## Where the list comes from

The Assisted Installer reads two lists from `assisted-installer/configmap.yml`:

| Key | One entry per minor version | Used for |
| --- | --- | --- |
| `RELEASE_IMAGES` | release image (`quay.io/openshift-release-dev/ocp-release:<x.y.z>-x86_64`), one entry with `"default": true` | what gets installed |
| `OS_IMAGES` | RHCOS live ISO on mirror.openshift.com and its build id | the discovery ISO |

Both lists must cover the same minor versions. At startup the image-service downloads every ISO of
`OS_IMAGES`, and a single failed download stops it (the pod has `restartPolicy: Never`): keep the
list short, and only list URLs that answer.

## Update the versions

`scripts/update-ai-versions.sh` rebuilds both lists from the mirror: for each minor version, the
latest release of a channel (`stable` by default) and the latest RHCOS ISO, after checking that the
ISO can be downloaded. It only rewrites those two lines of the ConfigMap.

```bash
scripts/update-ai-versions.sh -n                       # show what would change
scripts/update-ai-versions.sh                          # latest z-streams of the minors already listed
scripts/update-ai-versions.sh -d 4.22 4.22 5.0         # choose the minors and the default
scripts/update-ai-versions.sh -c fast 5.0              # another channel
```

The running Assisted Installer keeps its old lists until the pod restarts. The pod has no persistent
volume, so a restart forgets every cluster and infra-env it holds (the VMs keep running). Restart
when no cluster is in progress:

```bash
scripts/update-ai-versions.sh --restart                # refused while the Assisted Installer holds a cluster
```

The RHCOS ISO of a minor can be newer than its release (for example ISO 5.0.3 with release 5.0.1).
That is expected: the ISO only boots the discovery agent, the release image decides what is installed.

## OpenShift 5.0 on this lab

Tested on 2026-12-06 with `OCP_VERSION=5.0 scripts/deploy-sno.sh` (profile `sno`: `lvm,nmstate`):

| | Result |
| --- | --- |
| Release | 5.0.1, support level `production` in the Assisted Installer |
| Discovery | RHCOS 9.8 live ISO (`OS_IMAGES` 5.0 entry at the time), static network applied, host registered ~1.5 min after boot |
| Installed node | RHCOS 10.2 (RHEL 10, kernel 6.12), Kubernetes 1.36.5, CRI-O 1.36.7 |
| VM | Unchanged: machine type `pc`, virtio disks and NICs |
| Duration | 31 min from the install call to `installed`, 39 min for the whole script (post-install included) |
| Scripts | No change needed |

The discovery ISO and the installed OS are not the same: the node runs the RHEL 9 based ISO only
for discovery, then writes the RHCOS 10 image of the 5.0 release to its disk.

Not tested on 5.0 yet: the `sno-ai` and `compact-ai` profiles (OpenShift AI, ODF).

## OKD

OKD releases need their own ConfigMap, `assisted-installer/configmap-okd.yml`: the Assisted Installer indexes
releases and ISOs by minor version, so OpenShift 5.0 and OKD 5.0 cannot be offered together.
`update-ai-versions.sh` only handles OpenShift. See [11-okd-sno.md](11-okd-sno.md).

## Keep the Assisted Installer up to date

The pod uses the `:latest` images of `quay.io/edge-infrastructure` (assisted-service, image-service,
UI), built from the upstream main branch, with `imagePullPolicy: Always` in `pod.yml`: every
`podman play kube` pulls the newest build. `scripts/ai-pod.sh up` compares the images and the releases at each start and
replaces a pod that is behind, once the new images are downloaded; it keeps one that holds a cluster not installed yet. `scripts/ai-pod.sh check`
only compares, and `scripts/preflight.sh` says KO when the pod is behind. Only 4.22 and later and 5.x are offered (graph: [18](18-compact-three-hosts.md)).

Which build is running:

```bash
podman ps --filter pod=assisted-installer --format '{{.Names}}  {{.Image}}'
podman image inspect quay.io/edge-infrastructure/assisted-service:latest --format '{{.Digest}}  built {{.Created}}'
curl -s $API/component-versions | jq .    # images the service hands to the hosts (agent, installer, controller)
```

`:latest` follows upstream closely, which is the point of this lab, and a new build can bring a
regression. To stay on a build that works, replace `:latest` in `pod.yml` with its digest
(`image: quay.io/edge-infrastructure/assisted-service@sha256:...`) until the next update.
