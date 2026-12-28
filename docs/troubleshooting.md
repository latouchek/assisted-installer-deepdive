# Troubleshooting

Problems met on this lab, as **symptom → cause → fix**.

A disconnected lab (mirror registry, oc-mirror, catalog, discovery ISO from the mirror) has its own table at the
end of [docs/14-disconnected.md](14-disconnected.md#troubleshooting).

First reflexes:

```bash
source config/lab.env && source config/sno.env     # or compact.env
scripts/status.sh sno
CLUSTER_ID=$(curl -s $API/clusters | jq -r --arg n "$CLUSTER_NAME" '.[] | select(.name == $n) | .id')
INFRAENV_ID=$(curl -s $API/infra-envs | jq -r --arg n "${CLUSTER_NAME}_infra-env" '.[] | select(.name == $n) | .id')
curl -s $API/infra-envs/$INFRAENV_ID/hosts | jq -r '.[] | .requested_hostname as $h | .validations_info | fromjson
  | to_entries[] | .value[] | select(.status != "success") | "\($h) \(.status) \(.id): \(.message)"'
curl -s "$API/events?cluster_id=$CLUSTER_ID" | jq -r '.[-15:][] | "\(.event_time) \(.severity) \(.message)"'
```

## Assisted Installer pod

### image-service exits at startup: `Failed to populate image store ... tls: bad record MAC`
- **Cause**: `OS_IMAGES` listed dozens of ISOs (several versions × 4 architectures), all downloaded
  at startup. One network error is fatal and the pod is `restartPolicy: Never`.
- **Fix**: keep only what you use in `OS_IMAGES` **and** `RELEASE_IMAGES` (one `"default": true`),
  then `podman play kube --down pod.yml && podman play kube --configmap configmap.yml pod.yml`.

## Virtual machines (libvirt provider v0.9.x)

### `Apply complete` but the VM stays `shut off`
- **Cause**: with provider v0.9.x a domain is only started if `running = true`.
- **Fix**: `running = true` in `libvirt_domain` (done in `terraform/`). Unblock: `virsh start <vm>`.

### No network in the guest (only `lo`), nmstate applies nothing
- **Cause**: machine type `q35` + RHCOS 9.6 kernel: the virtio NICs stay in D3cold and never initialise.
- **Fix**: `machine_type = "pc"` (i440fx, the default). Not reproduced with RHCOS 9.8 and 10.2 (2026-12-26):
  q35 works there, the NICs are named `enp1s0`... ([16-gpu-passthrough](16-gpu-passthrough.md#4-q35-and-the-link-speed)).

### With machine type `pc`: 1 CPU and disks of 195 KiB in the guest (`Minimum CPU cores: found only 1`)
- **Cause**: `pc` does not enable ACPI implicitly (q35 does). Without ACPI: no MADT (one CPU) and
  virtio-blk in legacy mode.
- **Fix**: `features = { acpi = true, apic = {} }` in the domain (done in `terraform/`).

### `virsh console <vm>` shows nothing
- The domain needs both `serials` and `consoles`, and the ISO needs `console=ttyS0,115200n8`
  (added with `coreos-installer iso kargs modify` **after** the download).
- Console login on the discovery ISO: `core` / `coreos` (`DISCOVERY_PASSWORD`). SSH: `ssh core@<node-ip>`.

### After a PCIe device was added to the host: the VMs are off the LAN, `no route to host`
Seen on 2026-12-26 when an OCuLink GPU dock was plugged into the hub host: the new PCIe bus shifted the bus
numbers and the LAN NIC was renamed (`enp46s0` -> `enp47s0`, `journalctl -b | grep renamed`). The bridge port
`br0-port-enp46s0` was bound to the old name: `br0` stayed `activating` without uplink, NetworkManager put the
host address on the NIC directly, and `vnet0` of the VM had no bridge (`bridge link`).
- **Fix**: bind the port by MAC address, then bring it up and put the VM NIC back on the bridge:
  `nmcli con mod br0-port-<old> 802-3-ethernet.mac-address <mac> connection.interface-name ""`,
  `nmcli con up br0-port-<old>`, `ip link set vnet0 master br0` (or restart the VM). Turn off the profile that
  took the address (`nmcli con mod "Wired connection N" connection.autoconnect no`).
  `terraform/network/lan-bridge.sh` now creates the port by MAC address.

## Host validations

### `ntp-synced: Host couldn't synchronize with any NTP server`
- **Normal for about a minute** after the host registers. Wait.
- **If it lasts**: the host chronyd does not serve the lab. `config/chrony-lab.conf` →
  `/etc/chrony.conf`, `systemctl restart chronyd`; `chronyc -n clients` must list the nodes.

### `hostname-unique` / `hostname-valid` fail, hosts called `localhost`
- No reverse DNS for the static IPs. Add `host-record=` lines (config/dnsmasq-ocp.conf), or set
  the names with `PATCH /v2/infra-envs/{id}/hosts/{host_id}` `{"host_name": ...}` (the scripts do).

### `api-vips-valid` / `ingress-vips-valid` (compact)
- The VIPs must be in `machine_networks`, unused, and resolved by DNS (`api` → API VIP, `*.apps` → Ingress VIP).

### `dns-wildcard-not-configured`, API name not resolved
- `dig +short @10.17.3.1 api.<cluster>.lab.test` and `test.apps.<cluster>.lab.test` must answer.

## Installation

### Plateau at 80% `finalizing` for up to 25 min (seen 2 times out of 2 with OpenShift AI on SNO)
- **What happens**: after the reboot, the node runs `bootstrap-kube-apiserver`. The first
  kube-apiserver `installer-N` pods fail with `Get https://172.31.0.1:443/... context deadline exceeded`
  (the pod network cannot reach the `kubernetes` service yet), and the operator retries with a
  ~10 min backoff. Meanwhile the console reports `AuthStatusHandlerDegraded`, aggregated APIs
  answer 401, CSVs may show `Failed`.
- **It recovers on its own**: the next installer succeeds, the real kube-apiserver replaces the
  bootstrap one, every ClusterOperator comes back within ~3 min. Do not destroy too early.
- **Follow it** (kubeconfig available before the end):
  ```bash
  curl -s "$API/clusters/$CLUSTER_ID/downloads/credentials?file_name=kubeconfig-noingress" -o /tmp/kc
  oc --kubeconfig /tmp/kc get kubeapiserver cluster -o jsonpath='{.status.nodeStatuses[0]}'   # currentRevision 0 -> N
  oc --kubeconfig /tmp/kc get pods -n openshift-kube-apiserver                                  # installer-* Error, then Completed
  ```
- Possible speed-up, **not tested**: force a new revision instead of waiting for the backoff:
  `oc patch kubeapiserver cluster --type merge -p '{"spec":{"forceRedeploymentReason":"retry-'$(date +%s)'"}}'`.

### `installing-pending-user-action`: "Expected the host to boot from disk, but it booted the installation image"
- **Cause** (seen on the compact cluster): RHCOS was written to `vdb`, the smallest eligible disk, chosen by
  default; the VM boots from `vda` (empty), then from the ISO.
- **Fix**: select the installation disk before installing: `PATCH /v2/infra-envs/{id}/hosts/{host_id}` with
  `{"disks_selected_config": [{"id": "<disk id>", "role": "install"}]}` (`INSTALL_DISK`, done by the scripts).
  A cluster already stuck there: destroy and redeploy.

### Preparation fails, cluster back to `ready` ("Cluster failed to prepare for installation")
- **Cause** (seen once): one host failed to pre-pull a release image (`New image status ... result: failure`
  in the events), a transient network error.
- **Fix**: `POST /v2/clusters/{id}/actions/install` again. `deploy-cluster.sh` retries up to 3 times.

### `installed` but ClusterVersion `Available=False`: `image-registry` Degraded, `ImagePrunerJobFailed`
- **Cause**: the image-pruner CronJob (daily, 00:00 UTC) ran during the installation, while the API did not
  answer (`the server was unable to return a response in the time allotted`). The failed job keeps the operator
  Degraded until the next run, 24 h later. Seen on SNO, installation finished around 00:15 UTC.
- **Fix**: `oc delete job -n openshift-image-registry image-pruner-<n>`. Done by `scripts/day2.sh` ([07-day2.md](07-day2.md)).
- **Side effect reported (not verified)**: while ClusterVersion is not Available its history entry stays
  `Partial`, and an agent reported `odf-operator` crash-looping because no version was `Completed`. `day2.sh`
  cleans the pruner job before installing ODF. **Do not** patch the ClusterVersion status to mark the version
  `Completed`: fix the Degraded operator.

### `ImagePullBackOff` with `DeadlineExceeded` / `reading signatures ... access.redhat.com ... i/o timeout`

Seen once (2026-12-05, `openshift-storage/ux-backend-server`, its `oauth-proxy` image). The image layers come
from `registry.redhat.io`, but CRI-O also fetches the image **signature** from `access.redhat.com`, an
Akamai CDN name: some of its edge IPs did not answer, from the node and from the host
(`curl -m 20 https://access.redhat.com/...` -> timeout on 2.16.170.138 and 23.43.161.163), while another
one answered in 0.1 s. The cluster has nothing wrong. Check and retry:
```bash
oc get events -n <ns> --field-selector involvedObject.name=<pod> | tail -3      # the URL and the IP
oc debug node/<node> -q -- chroot /host crictl pull <image>                       # retry by hand
oc delete pod -n <ns> <pod>                                                       # recreated, pulls again
```
Kubelet retries by itself too (back-off up to 5 min); `scripts/day2.sh <topology>` again for a clean final check.

### SNO: API refused a minute after the post-install step

Seen on 2026-12-06 (OpenShift 5.0.1): `day2.sh` configures the image registry, which changes the
cluster image configuration; a minute later kube-apiserver rolls out a new revision. On SNO the
only kube-apiserver restarts, so `oc` gets `connection refused` for a short while, and
openshift-apiserver is unavailable a bit longer. It recovers alone:
```bash
oc get --raw /readyz                                           # retry until "ok"
oc get kubeapiserver cluster -o jsonpath='{.status.nodeStatuses[*].currentRevision} -> {.status.nodeStatuses[*].targetRevision}{"\n"}'
oc get co kube-apiserver openshift-apiserver
```
`day2.sh` used to report "all ClusterOperators settled" during that window, because a failed `oc get co`
printed nothing. It now requires an answer from the API and the same result twice, 60 s apart.
ClusterVersion can also keep `Failing=True` ("cluster operator console is degraded") for about 4 minutes
after the operators are fine again; `day2.sh` waits for `Failing=False` before its verdict.

### No default StorageClass with LVM Storage, and the annotation set by hand disappears

Seen on 2026-12-06 (OpenShift 5.0.1, operators `lvm,nmstate`): `lvms-vg1` is not the default
StorageClass (with the `openshift-ai` operator, the Assisted Installer makes it the default). Annotating
the class by hand does not last: the LVM Storage operator owns it and removes the annotation. Set it on
the LVMCluster device class instead; `scripts/registry-setup.sh` does it when the cluster has no default:
```bash
oc patch lvmcluster lvmcluster-sample -n openshift-storage --type json \
  -p '[{"op":"add","path":"/spec/storage/deviceClasses/0/default","value":true}]'
oc get sc                                     # lvms-vg1 (default)
```

### `installed` but some operators are not ready yet
- The Assisted Installer reports `installed` before ClusterVersion is `Available` and sometimes
  before every CSV is `Succeeded`. `deploy-cluster.sh` waits for the end of the rollout and `day2.sh` checks
  ClusterVersion `Available`; otherwise check `oc get co` and `oc get csv -A`.

## OpenShift AI

### `odh-model-controller` in CrashLoopBackOff, DataScienceCluster NotReady (`modelcontroller`)
- **Cause**: KServe `Removed` (SNO template) while RHOAI 2.25 always needs the `LLMInferenceService` CRD.
- **Fix**: KServe in RawDeployment, see [05-openshift-ai-s3.md](05-openshift-ai-s3.md). Done by `scripts/day2.sh`.

## S3 / MCG

### `TooManyOperatorGroups` in openshift-storage
- LVM Storage already created `openshift-storage-operatorgroup`. Reuse it (the scripts do); never create a second one.

### `SignatureDoesNotMatch` with `curl --aws-sigv4`
- Old curl (UBI 9: 7.76) does not send `x-amz-content-sha256`. Use a recent curl, `aws` CLI or boto3.

### S3 keys in clear text in `last-applied-configuration`
- A client-side `oc apply` of a Secret copies it there. Use `oc apply --server-side`, or
  `oc annotate secret <s> kubectl.kubernetes.io/last-applied-configuration-`.

OKD-specific problems (SCOS boot images, Red Hat images, operators) are in
[11-okd-sno.md](11-okd-sno.md#troubleshooting).

## Scripts and agents

### Under an agent: `python3 yaml module missing`, deployment fails at the infra-env

Seen on 2026-12-06 with Hermes: its terminal tool puts its own Python first in the `PATH`
(`~/.hermes/tools/python-3.14.../bin/python3`), without PyYAML. The scripts read the nmstate files and the
ConfigMap with PyYAML, so preflight reported a missing module and a deployment would have failed while
building the infra-env. The scripts now pick a `python3` that has PyYAML (`find_python` in
`scripts/lib/common.sh`: `$PYTHON`, then `python3`, `/usr/bin/python3`, `/usr/local/bin/python3`);
preflight prints the one chosen.

Again on 2026-12-28 in `ztp/`: `spoke-preflight.py` started with `env python3`, so `build-next.sh` showed `<spoke>: preflight` as the next
step without any `KO`, and the agent edited `build-next.sh` itself. The programs that read YAML now start with `#!/usr/bin/python3`;
`skills/check-skills.sh` checks it.

### An agent starts the deployment twice

Seen twice on 2026-12-06 with Hermes: it starts the deploy script detached, then again in the foreground,
both writing the same log; the second run deleted or truncated the log of the first. `deploy-cluster.sh`
now takes a lock per cluster (`.deploy-<cluster>.lock`): a second run stops at once with
`a deployment of <cluster> is already running`.

### Killing a run with `pkill -f <pattern>` also kills your own shell
- If the shell's command line contains the pattern, it matches too. Find PIDs with
  `pgrep -af 'deploy-cluster|mcg-s3-install|terraform apply'` and kill them by PID.
- An interrupted deployment leaves a partial cluster and running VMs: `scripts/destroy-cluster.sh <topology> -y`.

### `install-operator.sh` on an ACM hub: the CSV is `Succeeded` but the script waits 15 min and fails
On a cluster with Red Hat Advanced Cluster Management, `oc get subscription` means the ACM
`subscriptions.apps.open-cluster-management.io`, not the OLM one: `.status.installedCSV` was always empty.
`install-operator.sh` and `mcg-s3-install.sh` now name `subscriptions.operators.coreos.com`.

## metal3-ironic in CrashLoopBackOff on a hub: "Kernel command line did not parse"

The SSH key file of the cluster held two keys. The Assisted Installer keeps it as one string (install-config
`sshKey`), and the cluster-baremetal-operator writes it into `IRONIC_RAMDISK_SSH_KEY` and the kernel command
line of the Ironic ramdisk: the newline breaks it, Ironic never starts, the BareMetalHosts of the spokes stay
without state (`provisioner is not ready: cannot reach ironic endpoint`). `scripts/preflight.sh` now refuses
such a file. On a cluster already installed, keep one key in both places, then restart the operator:

```bash
oc patch mc 99-master-ssh --type=json -p '[{"op":"replace","path":"/spec/config/passwd/users/0/sshAuthorizedKeys","value":["ssh-ed25519 AAAA... user@host"]}]'
oc -n kube-system edit cm cluster-config-v1          # install-config: sshKey, one line
oc -n openshift-machine-api delete pod -l k8s-app=cluster-baremetal-operator
```

## GPU passthrough ([16-gpu-passthrough](16-gpu-passthrough.md))

### Host: `NVRM: GPU 0000:01:00.0: PCIe link reported as permanently failed; GPU remains inaccessible`
OCuLink GPU dock on the hub host: the link trains at 8 GT/s x4, then AER `CmpltTO` / `UnxCmplt` errors as soon
as a driver starts the GPU, and the link falls to 2.5 GT/s; `nvidia-smi`: `No devices were found`. Reseating the
cable did not help. ASPM L0s/L1 was on at both ends, set by the BIOS, which keeps PCIe control (`_OSC`), so
`pcie_aspm=off` alone changes nothing (`lspci -vv -s 00:06.0 | grep LnkCtl:` still `ASPM L0s L1 Enabled`).
- **Fix**: `scripts/host-pci-passthrough.sh setup` (kernel arguments, `vfio-pci` at boot, `gpu-aspm-off.service`
  that clears ASPM with `setpci` before libvirt), then reboot. Or turn ASPM off in the BIOS.

### NVIDIA driver pod in CrashLoopBackOff: `modprobe: WARNING: Module i2c_core not found in directory /lib/modules/...el10_2...`
GPU Operator v26.7.3 on OpenShift 5.0 (RHCOS 10.2): the driver images of its CSV are RHEL 9.8 (kmod 28).
- **Fix**: a RHEL 10 driver image: `spec.driver` `repository: nvcr.io/nvidia`, `image: driver`,
  `version: 615.71.10` (`manifests/gpu/clusterpolicy.yaml`). `595.91.07` gives `driver:595.91.07-rhel10`, which
  stops at `cp: cannot stat '/usr/bin/unzboot'`.

### `nvidia-cuda-validator` Evicted (`DiskPressure`), ClusterPolicy stays `notReady`
The driver images filled `/var/lib/containers` of the hub (84%); the operator validator waits on the Failed pod
forever (`pod nvidia-cuda-validator-<id> is curently in Failed phase`).
- **Fix**: `oc delete pod -n nvidia-gpu-operator nvidia-cuda-validator-<id>`: it comes back and passes.

### SNO hub: pods Evicted, `The node was low on resource: ephemeral-storage`
`/var/lib/containers` full of unused images (84% of 130 GiB): the default image GC starts at 85% used, the hard
eviction line too. Prune (`crictl --timeout 120s rmi --prune`), grow vdc online, or lower the GC thresholds
([16-gpu-passthrough](16-gpu-passthrough.md#5-storage-of-the-hub)).

### GPU in the VM: the link stays at 2.5 GT/s under load (~0.8 GB/s)
OCuLink GPU of the hub host: the BIOS trains the link at 8 GT/s, then in the VM it stays at 2.5 GT/s, with i440fx or
q35; 0 replays, so not a bad link. Both ends targeted 16 GT/s.
- **Fix**: cap the Target Link Speed of the root port at 8 GT/s: `PCI_PASSTHROUGH_LINK_SPEED=8` in `config/local.env`,
  then `scripts/host-pci-passthrough.sh setup` (written into `gpu-aspm-off.service`, at each boot). At once, without
  a reboot: `setpci -s <root port> CAP_EXP+30.w=0003:000f`. Then 8 GT/s under load, ~3.3 GB/s
  ([16-gpu-passthrough](16-gpu-passthrough.md#4-q35-and-the-link-speed)).

### Hub host booted with the GPU dock off: `sno-hub` stays `shut off`
libvirt cannot start a domain whose PCI hostdev is missing or dead (exact message not recorded: this boot was not
reproduced on the lab).
- **Fix**: `gpu-vm-start.service` (`scripts/host-pci-passthrough.sh setup`) starts the VM instead of the autostart
  of libvirt, without the GPU when it is not there; it comes back at the next boot with the dock on. By hand:
  `virsh detach-device sno-hub <hostdev.xml> --config` for each function, then `virsh start sno-hub`
  ([16-gpu-passthrough](16-gpu-passthrough.md#without-the-gpu-dock-powered-off-cable-unplugged)).
