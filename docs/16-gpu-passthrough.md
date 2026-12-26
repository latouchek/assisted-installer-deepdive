# 16. A GPU for the SNO: PCI passthrough and the NVIDIA GPU Operator

The SNO VM (`sno-hub`, every SNO profile: `terraform/sno`) can get a GPU of its host by PCI passthrough (VFIO).
The lab does it with a **GeForce RTX 3070** (GA104, 8 GB) in an **OCuLink dock** plugged into the hub host
(192.168.8.80, the host with the OCuLink port), validated on 2026-12-26 with OpenShift 5.0.4 (RHCOS 10.2) on
the hub: `nvidia.com/gpu: 1` on the node, CUDA `vectorAdd` passed in a pod.

Three layers, in order:

| Layer | What | Tool |
| --- | --- | --- |
| Host | IOMMU on, the GPU owned by `vfio-pci` from boot, PCIe ASPM off on its link | `scripts/host-pci-passthrough.sh` |
| VM | the GPU and its audio function as `hostdev` of the VM | `PCI_PASSTHROUGH` → `terraform/sno` (`pci_passthrough`), or `virsh attach-device` on a running VM |
| Cluster | Node Feature Discovery, NVIDIA GPU Operator, `ClusterPolicy` with a RHEL 10 driver image | `scripts/install-operator.sh`, `manifests/gpu/` |

## 1. The host

### Find the device and its IOMMU group

```bash
lspci -D -nn | grep -i nvidia
# 0000:01:00.0 VGA compatible controller [0300]: NVIDIA Corporation GA104 [GeForce RTX 3070] [10de:2484]
# 0000:01:00.1 Audio device [0403]: NVIDIA Corporation GA104 High Definition Audio Controller [10de:228b]
ls /sys/bus/pci/devices/0000:01:00.0/iommu_group/devices     # every device of the group goes to the VM
ls /sys/kernel/iommu_groups | wc -l                          # 0 = IOMMU off: turn VT-d on in the BIOS
```

The group must hold only the GPU and its audio function (group 16 here). Give both to the VM: a group is
usable by VFIO only when every device in it belongs to `vfio-pci`.

Put the addresses in `config/local.env` of that host (host-specific, never committed):

```bash
PCI_PASSTHROUGH="0000:01:00.0 0000:01:00.1"
```

### Boot settings

```bash
scripts/host-pci-passthrough.sh setup --dry-run     # show the files and commands
scripts/host-pci-passthrough.sh setup               # as root
virsh shutdown sno-hub                              # the host has no libvirt-guests: a reboot would kill the VM
systemctl reboot
scripts/host-pci-passthrough.sh status
```

`setup` writes:

| File | Why |
| --- | --- |
| `/etc/modprobe.d/vfio-gpu.conf` | `options vfio-pci ids=10de:2484,10de:228b` and `softdep nvidia/nvidia_drm/snd_hda_intel pre: vfio-pci`: `vfio-pci` takes the devices before the host drivers |
| `/etc/dracut.conf.d/vfio-gpu.conf` | `vfio-pci` in the initramfs: the `nvidia.ko` of `akmod-nvidia` is in it too and would win otherwise |
| kernel arguments | `pcie_aspm=off vfio-pci.ids=... rd.driver.pre=vfio-pci`, on every boot entry (grubby), in `/etc/default/grub` and `/etc/kernel/cmdline` for the next kernels (backups `*.bak-<date>`) |
| `gpu-aspm-off.service` | clears ASPM L0s/L1 (`setpci ... CAP_EXP+10.w=0000:0003`) on the devices and their upstream port before libvirt starts the VMs |

Expected `status` after the reboot:

```
kernel arguments: pcie_aspm=off vfio-pci.ids=10de:2484,10de:228b rd.driver.pre=vfio-pci
0000:01:00.0 VGA compatible controller: NVIDIA Corporation GA104 [GeForce RTX 3070] (rev a1)
   driver vfio-pci, IOMMU group 16: 0000:01:00.0 0000:01:00.1
   link Speed 8GT/s (downgraded), Width x4, ASPM ...
   upstream port 0000:00:06.0: ASPM Disabled
PCIe errors since boot: 0
gpu-aspm-off.service: enabled, active
```

**Why ASPM.** At the first boot with the dock, the link came up at 8 GT/s x4, then, as soon as the host driver
started the GPU, AER completion timeouts and `NVRM: GPU 0000:01:00.0: PCIe link reported as permanently failed;
GPU remains inaccessible`; the link fell to 2.5 GT/s. Reseating the cable did not change it. ASPM L0s/L1 was on
at both ends. The BIOS keeps PCIe control (`OS native features: ... AER- ... LTR-`, ACPI `_OSC`), so the
kernel argument `pcie_aspm=off` alone leaves the BIOS setting in place: the service clears it. Since then: no
PCIe error, under the NVIDIA driver in the VM included. A reset of the GPU by `vfio-pci` (VM start) brings back
the ASPM bit of the GPU itself; the upstream port stays off, which is enough: a link uses ASPM only when both
ends enable it.

**The NIC rename.** Plugging the dock added a PCIe bus and shifted the bus numbers: the LAN NIC of the hub host
went from `enp46s0` to `enp47s0`. Its bridge port was bound to the old name, `br0` came up without uplink and
the hub VM was off the LAN ("no route to host"). `terraform/network/lan-bridge.sh` now binds the port by MAC
address; for a bridge made before:
`nmcli con mod br0-port-<nic> 802-3-ethernet.mac-address <mac> connection.interface-name ""`
(`docs/troubleshooting.md`).

## 2. The VM

**At deployment.** With `PCI_PASSTHROUGH` set, `scripts/deploy-cluster.sh` passes it to Terraform
(`TF_VAR_pci_passthrough`) and `terraform/sno` adds one `hostdev` (`managed = true`) per address; preflight
checks that each device is on `vfio-pci` and that its whole IOMMU group is listed. Without it, `hostdevs` stays
null: the plan has no `hostdevs` at all, as before the variable.

**On a running VM**, without restarting it (what was done on the lab hub): hot plug, kept in the definition.

```bash
for f in 0 1; do cat > /root/gpu-fn$f.xml <<EOF
<hostdev mode="subsystem" type="pci" managed="yes">
  <source><address domain="0x0000" bus="0x01" slot="0x00" function="0x$f"/></source>
</hostdev>
EOF
virsh attach-device sno-hub /root/gpu-fn$f.xml --live --config; done
oc debug node/sno-hub -- chroot /host lspci -nn | grep -i nvidia     # 00:0c.0 GA104 [GeForce RTX 3070]
```

Machine type `pc` (i440fx, kept for the virtio NICs, `terraform/sno/main.tf`): the guest sees a plain PCI
device. The NVIDIA driver and CUDA work with it, with two side effects: `NVRM: Failed to read PCI extended
capability header at offset 0x100` at load (harmless), and the link reported at gen 1 (`pcie.link.gen.current`
1, max 4) even in P0: fine for compute, slow for loading a large model into the 8 GB.

**Memory.** VFIO pins all the memory of the VM on the host (48 GiB for the hub): no ballooning, no KSM on it.
The hub host (93 GiB) had 39 GiB available afterwards.

## 3. The cluster

```bash
export KUBECONFIG=kube/config-hub-cluster
scripts/install-operator.sh nfd
scripts/install-operator.sh gpu-operator-certified -s certified-operators     # v26.7.3, channel v26.7
oc apply -f manifests/gpu/nfd-instance.yaml
oc get node sno-hub -L feature.node.kubernetes.io/pci-10de.present             # true within ~20 s
oc apply -f manifests/gpu/clusterpolicy.yaml
oc get clusterpolicy gpu-cluster-policy -o jsonpath='{.status.state}'          # ready after ~10 min
oc get node sno-hub -o jsonpath='{.status.allocatable.nvidia\.com/gpu}'        # 1
```

`manifests/gpu/clusterpolicy.yaml` is the default `ClusterPolicy` of the CSV, with **one change: the driver
image**. The CSV pins its driver images by digest, and they are RHEL 9.8 images (kmod 28). On OpenShift 5.0
(RHCOS 10.2) their load script stops at `modprobe -a i2c_core ipmi_msghandler ipmi_devintf`:
`Module i2c_core not found in directory /lib/modules/6.12.0-211.77.1.el10_2.x86_64` (it is built in, `CONFIG_I2C=y`;
probably kmod 28 cannot read the module index of RHEL 10, kmod 31). With `repository`/`image`/`version` instead of a digest, the operator adds
the OS of the node to the tag:

| `spec.driver.version` | Image | Result |
| --- | --- | --- |
| (CSV default) | `driver@sha256:e243d7...` (595.91.07, RHEL 9.8) | `Module i2c_core not found`, CrashLoopBackOff |
| `595.91.07` | `driver:595.91.07-rhel10` | `cp: cannot stat '/usr/bin/unzboot'`, CrashLoopBackOff |
| `615.71.10` | `driver:615.71.10-rhel10` | built with the Driver Toolkit, loaded, `ready` |

Tags: `skopeo list-tags docker://nvcr.io/nvidia/driver | jq -r '.Tags[]' | grep rhel10`. The 615 branch is
one of the CSV's own (`DRIVER_IMAGE-615`).

Two things seen during the first install:

- the operator's CUDA validator pod was **Evicted** (`The node had condition: [DiskPressure]`): the three driver
  images pulled while trying brought `/var/lib/containers` (vdc, 130 GiB) to 84%. The validator waits forever
  on a Failed pod: delete it (`oc delete pod -n nvidia-gpu-operator nvidia-cuda-validator-<id>`), it comes back;
- the first `vectorAdd` after the driver load spun at 100% CPU for 5 min without a GPU context; the validator
  gave up, retried, and the second one passed in seconds. Not seen again.

### Test

```bash
oc create namespace gpu-test
oc apply -n gpu-test -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: cuda-vectoradd
spec:
  restartPolicy: Never
  containers:
  - name: cuda
    image: nvcr.io/nvidia/k8s/cuda-sample:vectoradd-cuda12.5.0-ubi8
    command: ["sh", "-c", "/cuda-samples/vectorAdd && nvidia-smi -L"]
    resources:
      limits:
        nvidia.com/gpu: 1
    securityContext:
      allowPrivilegeEscalation: false
      capabilities: { drop: ["ALL"] }
      runAsNonRoot: true
      seccompProfile: { type: RuntimeDefault }
EOF
oc logs -n gpu-test cuda-vectoradd        # Test PASSED, GPU 0: NVIDIA GeForce RTX 3070 (UUID: GPU-...)
oc delete namespace gpu-test
```

## Checks

| Check | Command | Expected |
| --- | --- | --- |
| Host | `scripts/host-pci-passthrough.sh status` | `vfio-pci`, upstream port ASPM Disabled, 0 PCIe errors |
| VM | `virsh dumpxml sno-hub \| grep -A3 '<hostdev'` | `01:00.0` and `01:00.1` |
| Node | `oc get node sno-hub -L nvidia.com/gpu.product -L nvidia.com/gpu.memory` | `NVIDIA-GeForce-RTX-3070`, `8192` |
| Operator | `oc get clusterpolicy gpu-cluster-policy -o jsonpath='{.status.state}'` | `ready` |
| GPU | `oc exec -n nvidia-gpu-operator ds/nvidia-driver-daemonset-<rhcos> -c nvidia-driver-ctr -- nvidia-smi` | the RTX 3070, driver 615.71.10 |
