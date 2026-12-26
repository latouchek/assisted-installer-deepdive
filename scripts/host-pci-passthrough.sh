#!/usr/bin/env bash
# Prepares this host to give PCI devices (a GPU and its audio function) to a VM: vfio-pci owns them from boot,
# and PCIe ASPM is turned off on their link. See docs/16-gpu-passthrough.md.
#
# Usage: scripts/host-pci-passthrough.sh status                 what the host and the VM have now (read-only)
#        scripts/host-pci-passthrough.sh setup [--dry-run]      write the boot settings below, then reboot
#
# Devices: PCI_PASSTHROUGH in config/local.env, every function of the IOMMU group, as lspci -D prints them:
#   PCI_PASSTHROUGH="0000:01:00.0 0000:01:00.1"
# Optional: PCI_PASSTHROUGH_LINK_SPEED=8 (GT/s: 2.5, 5, 8, 16 or 32; empty = no cap) caps the Target Link Speed of their
# upstream port. An OCuLink GPU that the BIOS trains at 8 GT/s stayed at 2.5 GT/s in the VM with the target at 16 GT/s
# (its speed-up tried gen 4 and fell back to gen 1); capped at 8 GT/s it goes up to 8 GT/s under load by itself.
#
# setup writes (run as root; reboot the host afterwards, after shutting the VM down: virsh shutdown <vm>):
#   /etc/modprobe.d/vfio-gpu.conf      vfio-pci ids=<vendor:device>,..., loaded before nvidia and snd_hda_intel
#   /etc/dracut.conf.d/vfio-gpu.conf   vfio-pci in the initramfs (nvidia.ko of akmod-nvidia is there too)
#   kernel arguments                   pcie_aspm=off vfio-pci.ids=... rd.driver.pre=vfio-pci (grubby, every entry,
#                                      /etc/default/grub and /etc/kernel/cmdline for the next kernels)
#   gpu-aspm-off.service               clears ASPM L0s/L1 on the devices and their upstream port before libvirt:
#                                      a BIOS that keeps PCIe control (_OSC) ignores pcie_aspm=off, and with ASPM on
#                                      an OCuLink GPU link fails as soon as a driver starts the GPU (AER CmpltTO);
#                                      with PCI_PASSTHROUGH_LINK_SPEED, also the Target Link Speed of the upstream port
# then rebuilds the initramfs of the default kernel. A backup of /etc/default/grub and /etc/kernel/cmdline is kept
# next to them (*.bak-<date>).
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
[ -f "$REPO_DIR/config/local.env" ] && source "$REPO_DIR/config/local.env"

MODE=${1:-status}
DRY=0; [ "${2:-}" = --dry-run ] && DRY=1
DEVS=(${PCI_PASSTHROUGH:-})
[ ${#DEVS[@]} -gt 0 ] || die "PCI_PASSTHROUGH is empty: set it in config/local.env (lspci -D -nn | grep -i nvidia)"
for d in "${DEVS[@]}"; do [ -e "/sys/bus/pci/devices/$d" ] || die "no PCI device $d (lspci -D)"; done

ids() {  # vendor:device of every device, unique, in the order of PCI_PASSTHROUGH, comma separated
  for d in "${DEVS[@]}"; do
    printf '%s:%s\n' "$(sed 's/^0x//' "/sys/bus/pci/devices/$d/vendor")" "$(sed 's/^0x//' "/sys/bus/pci/devices/$d/device")"
  done | awk '!seen[$0]++' | paste -sd,
}
IDS=$(ids)
ARGS="pcie_aspm=off vfio-pci.ids=$IDS rd.driver.pre=vfio-pci"
SPEED=${PCI_PASSTHROUGH_LINK_SPEED:-}
case "$SPEED" in   # Target Link Speed field of the Link Control 2 register (bits 3:0)
  "") LNK= ;; 2.5) LNK=1 ;; 5) LNK=2 ;; 8) LNK=3 ;; 16) LNK=4 ;; 32) LNK=5 ;;
  *) die "PCI_PASSTHROUGH_LINK_SPEED: 2.5, 5, 8, 16 or 32 (GT/s), or empty" ;;
esac

status() {
  echo "kernel arguments: $(grep -oE 'pcie_aspm=[^ ]*|vfio-pci.ids=[^ ]*|rd.driver.pre=[^ ]*|intel_iommu=[^ ]*|amd_iommu=[^ ]*' /proc/cmdline | paste -sd' ')"
  echo "IOMMU groups: $(find /sys/kernel/iommu_groups -mindepth 1 -maxdepth 1 | wc -l) (0 = IOMMU off: VT-d/AMD-Vi in the BIOS)"
  local d port
  for d in "${DEVS[@]}"; do
    port=$(basename "$(dirname "$(readlink -f "/sys/bus/pci/devices/$d")")")
    echo "$d $(lspci -s "$d" | cut -d' ' -f2-)"
    echo "   driver $(basename "$(readlink "/sys/bus/pci/devices/$d/driver" 2>/dev/null)" 2>/dev/null || echo none)," \
         "IOMMU group $(basename "$(readlink "/sys/bus/pci/devices/$d/iommu_group")"): $(ls "/sys/bus/pci/devices/$d/iommu_group/devices" | paste -sd' ')"
    echo "   link $(lspci -vv -s "$d" | grep -oE 'LnkSta:[^,]*,[^,(]*' | sed 's/LnkSta:\s*//; s/ *$//'), ASPM $(lspci -vv -s "$d" | grep -oE 'ASPM (Disabled|L0s L1 Enabled|L1 Enabled|L0s Enabled)' | head -1 | cut -d' ' -f2-)"
    echo "   upstream port $port: ASPM $(lspci -vv -s "$port" | grep -oE 'ASPM (Disabled|L0s L1 Enabled|L1 Enabled|L0s Enabled)' | head -1 | cut -d' ' -f2-), $(lspci -vv -s "$port" | grep -oE 'Target Link Speed: [0-9.]+GT/s' | head -1) (PCI_PASSTHROUGH_LINK_SPEED=${SPEED:-none})"
  done
  echo "PCIe errors since boot: $(dmesg 2>/dev/null | grep -cE 'PCIe Bus Error|CmpltTO|link reported as permanently failed')"
  echo "gpu-aspm-off.service: $(systemctl is-enabled gpu-aspm-off.service 2>/dev/null || echo absent), $(systemctl is-active gpu-aspm-off.service 2>/dev/null)"
  local vm
  for vm in $(virsh list --all --name 2>/dev/null); do
    virsh dumpxml "$vm" 2>/dev/null | grep -q "<hostdev" || continue
    echo "VM $vm ($(virsh domstate "$vm")): hostdev $(virsh dumpxml "$vm" | grep -A3 '<source>' | grep -oE "bus='0x[0-9a-f]+' slot='0x[0-9a-f]+' function='0x[0-9a-f]'" | sed -E "s/bus='0x([0-9a-f]+)' slot='0x([0-9a-f]+)' function='0x([0-9a-f])'/\1:\2.\3/" | paste -sd' ')"
  done
}

# write <file> <content>: show it with --dry-run, else write it
write() {
  if [ $DRY = 1 ]; then echo "---- $1"; echo "$2"; else echo "$2" > "$1"; log "wrote $1"; fi
}
run() { if [ $DRY = 1 ]; then echo "  [dry-run] $*"; else "$@"; fi; }

setup() {
  [ $DRY = 1 ] || [ "$(id -u)" = 0 ] || die "run as root"
  local cap=""
  [ -n "$LNK" ] && cap="
# Cap of the link speed: Target Link Speed of the upstream port = $SPEED GT/s (Link Control 2 = $LNK). The GPU changes
# the speed of the link itself (low when idle, high under load); with a higher target than the link holds, its speed-up
# fails and the link falls back to 2.5 GT/s.
for p in \$(printf '%s\\n' \"\${ports[@]}\" | sort -u); do setpci -s \"\$p\" CAP_EXP+30.w=000$LNK:000f; done"
  write /etc/modprobe.d/vfio-gpu.conf "# PCI passthrough ($IDS): reserved for a VM, vfio-pci before the host drivers (scripts/host-pci-passthrough.sh)
options vfio-pci ids=$IDS
softdep nvidia pre: vfio-pci
softdep nvidia_drm pre: vfio-pci
softdep snd_hda_intel pre: vfio-pci"
  write /etc/dracut.conf.d/vfio-gpu.conf "# vfio-pci in the initramfs, so it binds the passthrough devices before nvidia.ko (scripts/host-pci-passthrough.sh)
force_drivers+=\" vfio vfio_iommu_type1 vfio_pci \""
  write /usr/local/sbin/gpu-aspm-off.sh "#!/bin/bash
# Turn PCIe ASPM (L0s/L1) off on the link of the passthrough devices ($IDS), before the VMs start.
# The BIOS may enable ASPM and keep PCIe control (_OSC): the kernel argument pcie_aspm=off then cannot clear it,
# and with it an OCuLink GPU link fails (AER CmpltTO, \"PCIe link permanently failed\") when a driver starts the GPU.
# Order: the devices (downstream) first, then their upstream port. Written by scripts/host-pci-passthrough.sh.
set -u
ports=()
for id in ${IDS//,/ }; do
  for dev in \$(lspci -D -n -d \"\$id\" | awk '{print \$1}'); do
    setpci -s \"\$dev\" CAP_EXP+10.w=0000:0003
    ports+=(\"\$(basename \"\$(dirname \"\$(readlink -f /sys/bus/pci/devices/\$dev)\")\")\")
  done
done
[ \${#ports[@]} -eq 0 ] && { echo \"no passthrough device found: nothing to do\"; exit 0; }
for p in \$(printf '%s\\n' \"\${ports[@]}\" | sort -u); do setpci -s \"\$p\" CAP_EXP+10.w=0000:0003; done$cap
for d in \$(printf '%s\\n' \"\${ports[@]}\" | sort -u); do
  echo \"\$d: \$(lspci -vv -s \"\$d\" | grep -oE 'ASPM (Disabled|L0s L1 Enabled|L1 Enabled|L0s Enabled)' | head -1), \$(lspci -vv -s \"\$d\" | grep -oE 'LnkSta:[^,]*,[^,]*' | head -1), \$(lspci -vv -s \"\$d\" | grep -oE 'Target Link Speed: [0-9.]+GT/s' | head -1)\"
done"
  run chmod 755 /usr/local/sbin/gpu-aspm-off.sh
  write /etc/systemd/system/gpu-aspm-off.service "[Unit]
Description=Turn PCIe ASPM off (and cap the link speed) on the passthrough GPU link before the VMs start
After=systemd-udev-settle.service systemd-modules-load.service
Before=libvirtd.service virtqemud.service libvirt-guests.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/gpu-aspm-off.sh

[Install]
WantedBy=multi-user.target"
  run systemctl daemon-reload
  run systemctl enable gpu-aspm-off.service

  # Kernel arguments: every boot entry, and the defaults of the next kernels
  local ts; ts=$(date +%Y%m%d-%H%M%S)
  run grubby --update-kernel=ALL --args="$ARGS"
  if ! grep -q 'pcie_aspm=off' /etc/default/grub; then
    run cp -a /etc/default/grub "/etc/default/grub.bak-$ts"
    run sed -i "s/^GRUB_CMDLINE_LINUX=\"\(.*\)\"/GRUB_CMDLINE_LINUX=\"\1 $ARGS\"/" /etc/default/grub
  fi
  if [ -f /etc/kernel/cmdline ] && ! grep -q 'pcie_aspm=off' /etc/kernel/cmdline; then
    run cp -a /etc/kernel/cmdline "/etc/kernel/cmdline.bak-$ts"
    run sed -i "s/[[:space:]]*\$/ $ARGS/" /etc/kernel/cmdline
  fi
  local k; k=$(grubby --default-kernel | sed 's|/boot/vmlinuz-||')
  run dracut -f "/boot/initramfs-$k.img" "$k"
  [ $DRY = 1 ] || log "done: shut the VMs down (virsh shutdown <vm>), reboot, then: $0 status"
}

case $MODE in
  status) status ;;
  setup) setup ;;
  *) die "usage: $0 status | setup [--dry-run]" ;;
esac
