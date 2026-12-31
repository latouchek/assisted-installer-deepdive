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

## A card was changed: the graph

```mermaid
flowchart TD
  C[Card changed, host on] --> D[scripts/lab-hosts.py discover: maker, address, IOMMU group] --> K{Given to a VM?}
  K -->|no: the line of the card says why| X[Stop: report that line]
  K -->|yes| P[scripts/lab-hosts.py prepare]
  P -->|KO: PCI_PASSTHROUGH of local.env is the former address| L[Put the new functions in config/local.env of that host] --> P
  P -->|TODO: reserve the GPU| G[Ask once: prepare --apply --gpu, stop of the VM, reboot] --> P
  P -->|0 KO, 0 to do| V{host-pci-passthrough.sh status: the VM has the new functions?}
  V -->|the former ones too| H[Take the former hostdev out, VM off] --> V
  V -->|yes| O[scripts/hub-gpu.sh: NVIDIA or AMD, found by itself]
  O -->|every card offered| M[The model for this maker and this memory]
  O -->|KO, 2nd time| S[Stop: pods and events of the operator]
```

On hci-cluster this graph is replaced by the one of [19](19-card-swap.md).

**AMD** (run on 2026-12-29 with a Radeon RX 6900 XT, OpenShift 5.0.6):
- The address changes even in the same slot: an AMD card holds a PCIe switch, its GPU is at `0000:03:00.0` for example. ASPM and the speed cap go
  to the port of the host, above that switch. The devices after it move too: network ports known by their name are lost (`hci-swap.sh before`).
- The driver of the host must not touch the card: it put it to sleep and could not wake it (`SMU: No response`). `setup` reserves it and forbids the sleep (`disable_idle_d3=1`).
- `manifests/gpu/amd-deviceconfig.yaml` uses the `amdgpu` driver of RHCOS. AMD documents OpenShift up to 4.22, not 5.0, and no support for the Radeon RX.
- The models of the lab run on vLLM CUDA. The ROCm image of Red Hat is built for `gfx90a`, `gfx942`, `gfx950`: it does not compute on this card. llama.cpp does (`scripts/amd-card-test.sh`).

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
PCI_PASSTHROUGH_LINK_SPEED=8          # optional: cap the link at 8 GT/s ([section 4](#4-q35-and-the-link-speed))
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
| `gpu-vm-start.service` | starts the VM (`PCI_PASSTHROUGH_VM`, default `sno-hub`) after libvirt: with the GPU when it is there and answers, without it otherwise ([below](#without-the-gpu-dock-powered-off-cable-unplugged)); the autostart of libvirt for that VM is disabled |
| `gpu-aspm-off.service` | with `PCI_PASSTHROUGH_LINK_SPEED`, also sets the Target Link Speed of the upstream port (`setpci ... CAP_EXP+30.w=0003:000f` for 8 GT/s); clears ASPM L0s/L1 (`setpci ... CAP_EXP+10.w=0000:0003`) on the devices and their upstream port before libvirt starts the VMs |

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

### The host seems stuck at boot, on a line of vfio

```mermaid
flowchart TD
  F[The picture stops during the boot] --> S{ssh root@host answers?}
  S -->|yes| O[Not stuck: the card is the only display and vfio-pci took it] --> W{A picture is needed?}
  W -->|no| N[Work by ssh. Do not press the power button: the host stops, with its VMs]
  W -->|yes| E[Restart, choose Ubuntu WITH A SCREEN in the menu, 10 s.<br/>That boot, the VM of the lab starts without its GPU]
  S -->|no, 3 min after the start| R[A real failure: that same entry, then journalctl -b -1 -p err]
```

Seen on 2026-12-29 on `metal-ubuntu-music` (Ryzen 3900X, no graphics in the processor): frozen after about 7 s, complete in 50 s, stopped twice by its power button for nothing.
`setup` adds that entry when the card is the only display (Ubuntu); on a host that is already set up: `scripts/host-pci-passthrough.sh screen-entry`. The default entry does not change.

### Without the GPU: dock powered off, cable unplugged

Nothing of the host depends on the GPU, and the VM starts without it:

| At boot, without the GPU | What happens |
| --- | --- |
| Kernel, initramfs | `vfio-pci.ids=...` binds nothing, `pcie_aspm=off` changes nothing |
| LAN | the NIC takes its old name (`enp46s0` instead of `enp47s0`, one PCIe bus less); the port of `br0` matches it by MAC address ([troubleshooting](troubleshooting.md)) |
| `gpu-aspm-off.service` | finds no device: `no passthrough device found: nothing to do`, exit 0 (it always exits 0, 60 s at most) |
| `gpu-vm-start.service` | `0000:01:00.0 absent (dock off or unplugged?)`, takes the two hostdevs out of the definition of `sno-hub`, starts it without them, exit 0 |
| The hub | starts as usual; no `nvidia.com/gpu` on the node (NFD removes the label, the GPU Operator stops its pods), the model of README part 24 stays `Pending`; ACM, GitOps and the rest are not affected |

libvirt cannot start a domain whose PCI hostdev is missing, or whose device is there but dead (a failed link reads
`ffff`): with the autostart of libvirt, the hub stayed down. So `gpu-vm-start.service` starts the VM instead. A device
counts when it is present, owned by `vfio-pci` and its config space answers (`setpci -s <dev> VENDOR_ID` is not
`ffff`); then the hostdevs go back into the definition and the VM starts with them. If that start fails anyway, it
starts again without them. It never fails the boot and nothing depends on it. `GPU_VM_START_DRY=1
/usr/local/sbin/gpu-vm-start.sh` prints the decisions without acting. `status` shows its last decisions:

```
gpu-vm-start.service: enabled, active; autostart of sno-hub by libvirt: disable
   gpu-vm-start: devices usable: sno-hub starts with them
```

**The GPU comes back** at the next boot with the dock on (OCuLink here is not hot-pluggable: `SltCap: HotPlug-` on the
root port). Without rebooting the host: `virsh shutdown sno-hub`, wait for `shut off`, `systemctl restart
gpu-vm-start` (only if the device shows in `lspci` again, which needs a reboot of the host after a dock powered off).

**Not tested, avoid:** unplugging the cable or powering the dock off while the VM runs. The device disappears under
the NVIDIA driver of the guest (`Xid` errors, the GPU Operator and the model fail) and the host gets PCIe errors on a
port without hot plug. Shut the hub down first, or at least stop the model (`oc -n gpu-models delete inferenceservice
qwen3-4b`, after asking).

Tested on the lab hub (2026-12-26) on a throwaway VM, the hub untouched: a hostdev of an absent address in its
definition (the dock off) -> taken out, the VM started without it; the real GPU, held by `sno-hub` (a device that
cannot be used at start) -> hostdevs added, `PCI device 0000:01:00.0 is in use by driver QEMU, domain sno-hub`, the
VM started again without them. A boot of the hub host with the dock really off was not done.

## 2. The VM

**At deployment.** With `PCI_PASSTHROUGH` set, `scripts/deploy-cluster.sh` passes it to Terraform
(`TF_VAR_pci_passthrough`) and `terraform/sno` adds one `hostdev` (`managed = true`) per address; preflight
checks that each device is on `vfio-pci` and that its whole IOMMU group is listed. Without it, `hostdevs` stays
null: the plan has no `hostdevs` at all, as before the variable.

**On a running VM**, without restarting it (what was done on the lab hub): hot plug, kept in the definition. Keep the
machine type of the VM: the GPU works with `pc` (i440fx) as with `q35`, at the same speed. Changing it stops the VM and
renames its network cards: never as a part of this step, only when the user asks for it (section 4).

```bash
for f in 0 1; do cat > /root/gpu-fn$f.xml <<EOF
<hostdev mode="subsystem" type="pci" managed="yes">
  <source><address domain="0x0000" bus="0x01" slot="0x00" function="0x$f"/></source>
</hostdev>
EOF
virsh attach-device sno-hub /root/gpu-fn$f.xml --live --config; done
oc debug node/sno-hub -- chroot /host lspci -nn | grep -i nvidia     # 00:0c.0 GA104 [GeForce RTX 3070]
```

With machine type `pc` (i440fx, the default of `terraform/sno`) the guest sees a plain PCI device: the NVIDIA
driver and CUDA work, with `NVRM: Failed to read PCI extended capability header at offset 0x100` at load
(harmless). With `q35` the GPU sits behind a PCIe root port and the guest sees its link capabilities. The lab hub
ran q35 on 2026-12-26 ([section 4](#4-q35-and-the-link-speed)); installed again on 2026-12-27, it is on `pc`. Neither raises the link above gen 1 by itself:
the cap of section 4 does.

**Memory.** VFIO pins all the memory of the VM on the host (48 GiB for the hub): no ballooning, no KSM on it.
The hub host (93 GiB) had 39 GiB available afterwards.

## 3. The cluster

`scripts/hub-gpu.sh` does all this section and waits for the GPU (~10 min: `scripts/detached.sh /var/log/hub-gpu.log $PWD/scripts/hub-gpu.sh`). By hand:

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

## 4. q35 and the link speed

**Measured** (2026-12-26, pinned memory, 256 MiB copies for 10 s, a `cuda:12.9.1-devel-ubi9` pod):

| Machine type | host -> device | device -> host | Link (host `lspci`, under load) | Replays |
| --- | --- | --- | --- | --- |
| `pc` (i440fx) | 0.82 GB/s | 0.84 GB/s | 2.5 GT/s x4 | 0 |
| `q35` | 0.79 GB/s | 0.84 GB/s | 2.5 GT/s x4 | 0 |
| `q35`, root port capped at 8 GT/s | **3.24 GB/s** | **3.34 GB/s** | **8 GT/s x4** | 0 |

Gen 1 x4 is real, not a reporting artefact of i440fx: about 10 s to load 8 GB of weights, against ~2.5 s at
8 GT/s. Compute on what is already in VRAM is not affected. q35 does not change it: both ends target 16 GT/s
(`LnkCtl2`) and have completed equalization, the link trained at 8 GT/s at host boot, then stays at 2.5 GT/s once
the GPU is in the VM. No thermal zone of the host throttles it (`/sys/class/thermal/cooling_device0` =
`PCIe_Port_Link_Speed_0000:00:06.0`, the PCIe bandwidth controller of the kernel, bound to no zone).

**The cap at 8 GT/s.** That cooling device also sets the speed of the link: `echo 1 > cur_state` asks the kernel for
8 GT/s (0 = 16 GT/s, 3 = 2.5 GT/s). With the GPU idle (P8) it failed, `write error: Resource temporarily unavailable`:
the kernel retrained the link, which came back at 2.5 GT/s. But it left the **Target Link Speed of the root port at
8 GT/s**, and since then the GPU raises the link by itself under load and lowers it when idle: 2.5 GT/s in P8,
**8 GT/s** under load, **3.24 GB/s** host -> device and **3.34 GB/s** device -> host, four times the bandwidth, 0
replays, no `Xid` in the guest, no PCIe error on the host. Assumption, not verified: with a target of 16 GT/s the GPU
asks for gen 4 when it speeds up, the OCuLink cable or dock cannot hold it, and the link falls back to gen 1; capped
at 8 GT/s, the speed-up succeeds (the BIOS too trains this link at 8 GT/s, not 16).

The BIOS sets the target back to 16 GT/s at each boot. `PCI_PASSTHROUGH_LINK_SPEED=8` in `config/local.env` makes
`scripts/host-pci-passthrough.sh setup` write it into the helper of `gpu-aspm-off.service`, which runs before libvirt
starts the VM: `setpci -s <upstream port> CAP_EXP+30.w=0003:000f` (Link Control 2, Target Link Speed 3 = 8 GT/s;
1 = 2.5, 2 = 5, 4 = 16, 5 = 32). Writing the target does not retrain the link: nothing happens to a running GPU, the
next speed-up uses it. Checked on the lab hub without a reboot (2026-12-26): target put back to 16 GT/s as the BIOS
does, `systemctl restart gpu-aspm-off`, target 8 GT/s again, then 900 tokens generated by the model of the hub with
the link at 8 GT/s; `status` shows the target:

```
   upstream port 0000:00:06.0: ASPM Disabled, Target Link Speed: 8GT/s (PCI_PASSTHROUGH_LINK_SPEED=8)
```

**q35 and the NICs.** The old bug (q35 + RHCOS 9.6: virtio NICs in D3cold) is gone: two transient q35 VMs booted
the live ISOs of RHCOS 9.8 (`5.14.0-687.66.1.el9_8`, the discovery ISO of OpenShift 5.0) and RHCOS 10.2
(`6.12.0-211.74.1.el10_2`, the installed hub), and both NICs of each got a DHCP lease. The NICs are named
`enp1s0`, `enp2s0`... instead of `ens3`, `ens4`...

**Switching an installed SNO** (done on the lab hub: ~3 min to shut down, API ready 41 s after the start).
The NetworkManager profiles written by the installation match the NICs by MAC address (`ens3.nmconnection`:
`mac-address=`), so the renamed NICs keep their configuration: `ens3` -> `enp1s0` (under `br-ex`), `ens4`/`ens5`
-> `enp2s0`/`enp3s0` (`bond2`), `ens6` -> `enp4s0`. `/var/lib/containers` is mounted by partition label and LVM
Storage finds its disk itself. On the VM host, with `sno-hub-to-q35.py` holding the Python below:

```bash
virsh dumpxml --inactive sno-hub > /root/sno-hub-i440fx.xml        # the rollback: virsh define it
python3 sno-hub-to-q35.py /root/sno-hub-i440fx.xml /root/sno-hub-q35.xml
virt-xml-validate /root/sno-hub-q35.xml domain && virsh domxml-to-native qemu-argv /root/sno-hub-q35.xml >/dev/null
virsh shutdown sno-hub                                               # wait for "shut off" (~3 min)
virsh define /root/sno-hub-q35.xml && virsh start sno-hub
oc debug node/sno-hub -- chroot /host ip -br link                    # enp1s0..enp4s0, bond2, br-ex
```

```python
# sno-hub-to-q35.py <i440fx.xml> <q35.xml>
import sys, xml.etree.ElementTree as ET
t = ET.parse(sys.argv[1]); r = t.getroot(); dev = r.find("devices")
r.find("os/type").set("machine", "q35")
for parent in r.iter():                       # drop the PCI addresses of i440fx; keep the hostdev sources
    for a in list(parent):
        if a.tag == "address" and a.get("type") == "pci":
            parent.remove(a)
for c in list(dev.findall("controller")):
    if (c.get("type"), c.get("model")) in (("pci", "pci-root"), ("usb", "piix3-uhci")):
        dev.remove(c)
dev.append(ET.Element("controller", {"type": "pci", "index": "0", "model": "pcie-root"}))
for _ in range(2):                            # spare root ports: hot plug needs a free one on q35
    dev.append(ET.Element("controller", {"type": "pci", "model": "pcie-root-port"}))
ET.indent(t); t.write(sys.argv[2])
```

The GPU Operator then reloads the driver by itself (`ready` 92 s after the API). For a new deployment,
`machine_type = "q35"` exists in `terraform/sno` but is not validated: the nmstate files of the repository name
`ens3`..`ens6`.

## 5. Storage of the hub

The hub's `/var/lib/containers` (vdc) reached 84% of 130 GiB: 412 images, 253 of them unused, among them the
images of the previous release (5.0.1) and 85 catalog index images (~1.3 GiB each; a catalog pulls a new one
when its content changes). The kubelet has no image GC settings, so its defaults apply: image GC starts at 85%
used, which is also the hard eviction line (`imagefs.available<15%`). Three driver images pulled at once crossed
it: DiskPressure, and pods of ACM, MCE, GitOps and NFD were Evicted (all recreated by their controllers).

```bash
# Prune the unused images (a pruned image is pulled again when a pod needs it; connected lab)
oc debug node/sno-hub -- chroot /host crictl --timeout 120s rmi --prune      # 84% -> 39%, 412 -> 160 images
# Grow vdc online (no restart): the qcow2 on the VM host, then the partition and XFS in the node
virsh blockresize sno-hub vdc 250G
oc debug node/sno-hub -- chroot /host sh -c 'growpart /dev/vdc 1 && xfs_growfs /var/lib/containers'
```

The first `crictl rmi --prune` hit `DeadlineExceeded` on many images (default timeout); the removals finished in
the background, `--timeout 120s` avoids the errors. New hubs get vdc at 250 GiB (`containers_disk_gib` in
`terraform/sno/hub.tfvars`). Not done: lower thresholds with a `KubeletConfig`
(`imageGCHighThresholdPercent`, `imageGCLowThresholdPercent`; a node reboot on SNO), turning off the unused
`community-operators` catalog.

## Checks

| Check | Command | Expected |
| --- | --- | --- |
| Host | `scripts/host-pci-passthrough.sh status` | `vfio-pci`, upstream port ASPM Disabled, 0 PCIe errors |
| VM | `virsh dumpxml sno-hub \| grep -A3 '<hostdev'` | `01:00.0` and `01:00.1` |
| Node | `oc get node sno-hub -L nvidia.com/gpu.product -L nvidia.com/gpu.memory` | `NVIDIA-GeForce-RTX-3070`, `8192` |
| Operator | `oc get clusterpolicy gpu-cluster-policy -o jsonpath='{.status.state}'` | `ready` |
| GPU | `oc exec -n nvidia-gpu-operator ds/nvidia-driver-daemonset-<rhcos> -c nvidia-driver-ctr -- nvidia-smi` | the RTX 3070, driver 615.71.10 |
