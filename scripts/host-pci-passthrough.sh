#!/usr/bin/env bash
# Prepares this host to give PCI devices (a GPU and its audio function) to a VM: vfio-pci owns them from boot,
# and PCIe ASPM is turned off on their link. See docs/16-gpu-passthrough.md.
#
# Usage: scripts/host-pci-passthrough.sh status                 what the host and the VM have now (read-only)
#        scripts/host-pci-passthrough.sh setup [--dry-run]      write the boot settings below, then reboot
#        scripts/host-pci-passthrough.sh screen-entry [--dry-run]   only the boot entry "Ubuntu with a screen" (setup does it too)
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
#   kernel arguments                   (intel_iommu=on iommu=pt when the IOMMU of an Intel host is off) pcie_aspm=off vfio-pci.ids=... rd.driver.pre=vfio-pci (grubby, every entry,
#                                      /etc/default/grub and /etc/kernel/cmdline for the next kernels)
#   gpu-aspm-off.service               clears ASPM L0s/L1 on the devices and their upstream port before libvirt:
#                                      a BIOS that keeps PCIe control (_OSC) ignores pcie_aspm=off, and with ASPM on
#                                      an OCuLink GPU link fails as soon as a driver starts the GPU (AER CmpltTO);
#                                      with PCI_PASSTHROUGH_LINK_SPEED, also the Target Link Speed of the upstream port
#   gpu-vm-start.service               starts the VM (PCI_PASSTHROUGH_VM, default sno-hub) after libvirt, with the devices
#                                      when they are there and answer, without them otherwise (dock powered off, cable
#                                      unplugged, link down): the definition gains or loses its hostdevs at each boot.
#                                      It replaces the autostart of libvirt for that VM (disabled), and never fails
# On Ubuntu/Debian without dracut (before 26.04): vfio-pci goes in /etc/initramfs-tools/modules, the kernel arguments in
# /etc/default/grub (update-grub), and update-initramfs rebuilds the initramfs.
# Ubuntu, when a device is the ONLY display of the host: /etc/grub.d/11_lab_screen adds a second boot entry where the card stays with the
# host. In the default entry the picture stops about 7 s after the menu, when vfio-pci takes the card: the host is well, use ssh.
# then rebuilds the initramfs of the default kernel. A backup of /etc/default/grub and /etc/kernel/cmdline is kept
# next to them (*.bak-<date>).
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
[ -f "$REPO_DIR/config/local.env" ] && source "$REPO_DIR/config/local.env"

MODE=${1:-status}
DRY=0; [ "${2:-}" = --dry-run ] && DRY=1
DEVS=(${PCI_PASSTHROUGH:-})
[ ${#DEVS[@]} -gt 0 ] || die "PCI_PASSTHROUGH is empty: set it in config/local.env (lspci -D -nn | grep -E '\[03')"
for d in "${DEVS[@]}"; do [ -e "/sys/bus/pci/devices/$d" ] || die "no PCI device $d (lspci -D)"; done

# The port of the host that the card is plugged into. An AMD card holds a PCIe switch of its own: its GPU is two bridges further
# (0000:03:00.0 for a card in 0000:01), and the link of the slot or of the dock is above these bridges, not just above the GPU.
card_port() {
  local up v; v=$(cat "/sys/bus/pci/devices/$1/vendor"); up=$(dirname "$(readlink -f "/sys/bus/pci/devices/$1")")
  while [ "$(cat "$up/vendor" 2>/dev/null)" = "$v" ]; do up=$(dirname "$up"); done; basename "$up"
}
ids() {  # vendor:device of every device, unique, in the order of PCI_PASSTHROUGH, comma separated
  for d in "${DEVS[@]}"; do
    printf '%s:%s\n' "$(sed 's/^0x//' "/sys/bus/pci/devices/$d/vendor")" "$(sed 's/^0x//' "/sys/bus/pci/devices/$d/device")"
  done | awk '!seen[$0]++' | paste -sd,
}
IDS=$(ids)
# An idle AMD card put to sleep (D3) does not always wake up: "SMU: No response" without end, RX 6900 XT, 2026-12-29. vfio-pci leaves it awake
NOD3=""; [[ ",$IDS" != *,1002:* ]] || NOD3=" disable_idle_d3=1"
ARGS="pcie_aspm=off vfio-pci.ids=$IDS rd.driver.pre=vfio-pci"
DRACUT=0; command -v dracut >/dev/null && DRACUT=1     # Fedora, RHEL, and Ubuntu since 26.04 (its update-initramfs calls dracut)
DEBIAN=0; command -v grubby >/dev/null || { command -v update-initramfs >/dev/null && DEBIAN=1; }
[ $DRACUT = 0 ] && ARGS="pcie_aspm=off vfio-pci.ids=$IDS"     # rd.driver.pre is an argument of dracut
# An Intel IOMMU (ACPI table DMAR) can be there and stay off in the kernel: no IOMMU group, no passthrough. AMD is on by itself.
if [ -e /sys/firmware/acpi/tables/DMAR ] && { [ -z "$(ls /sys/kernel/iommu_groups 2>/dev/null)" ] || grep -q intel_iommu=on /proc/cmdline; }; then ARGS="intel_iommu=on iommu=pt $ARGS"; fi
SPEED=${PCI_PASSTHROUGH_LINK_SPEED:-}
VM=${PCI_PASSTHROUGH_VM:-sno-hub}
case "$SPEED" in   # Target Link Speed field of the Link Control 2 register (bits 3:0)
  "") LNK= ;; 2.5) LNK=1 ;; 5) LNK=2 ;; 8) LNK=3 ;; 16) LNK=4 ;; 32) LNK=5 ;;
  *) die "PCI_PASSTHROUGH_LINK_SPEED: 2.5, 5, 8, 16 or 32 (GT/s), or empty" ;;
esac

status() {
  echo "kernel arguments: $(grep -oE 'pcie_aspm=[^ ]*|vfio-pci.ids=[^ ]*|rd.driver.pre=[^ ]*|intel_iommu=[^ ]*|amd_iommu=[^ ]*' /proc/cmdline | paste -sd' ')"
  echo "IOMMU groups: $(find /sys/kernel/iommu_groups -mindepth 1 -maxdepth 1 | wc -l) (0 = IOMMU off: VT-d/AMD-Vi in the BIOS)"
  local d port
  for d in "${DEVS[@]}"; do
    port=$(card_port "$d")
    echo "$d $(lspci -s "$d" | cut -d' ' -f2-)"
    echo "   driver $(basename "$(readlink "/sys/bus/pci/devices/$d/driver" 2>/dev/null)" 2>/dev/null || echo none)," \
         "IOMMU group $(basename "$(readlink "/sys/bus/pci/devices/$d/iommu_group")"): $(ls "/sys/bus/pci/devices/$d/iommu_group/devices" | paste -sd' ')"
    echo "   link $(lspci -vv -s "$d" | grep -oE 'LnkSta:[^,]*,[^,(]*' | sed 's/LnkSta:\s*//; s/ *$//'), ASPM $(lspci -vv -s "$d" | grep -oE 'ASPM (Disabled|L0s L1 Enabled|L1 Enabled|L0s Enabled)' | head -1 | cut -d' ' -f2-)"
    echo "   upstream port $port: ASPM $(lspci -vv -s "$port" | grep -oE 'ASPM (Disabled|L0s L1 Enabled|L1 Enabled|L0s Enabled)' | head -1 | cut -d' ' -f2-), $(lspci -vv -s "$port" | grep -oE 'Target Link Speed: [0-9.]+GT/s' | head -1) (PCI_PASSTHROUGH_LINK_SPEED=${SPEED:-none})"
  done
  echo "PCIe errors since boot: $(dmesg 2>/dev/null | grep -cE 'PCIe Bus Error|CmpltTO|link reported as permanently failed')"
  echo "gpu-aspm-off.service: $(systemctl is-enabled gpu-aspm-off.service 2>/dev/null || echo absent), $(systemctl is-active gpu-aspm-off.service 2>/dev/null)"
  echo "gpu-vm-start.service: $(systemctl is-enabled gpu-vm-start.service 2>/dev/null || echo absent), $(systemctl is-active gpu-vm-start.service 2>/dev/null); autostart of $VM by libvirt: $(virsh dominfo "$VM" 2>/dev/null | awk '/^Autostart:/{print $2}')"
  journalctl -b -u gpu-vm-start --no-pager -o cat 2>/dev/null | grep '^gpu-vm-start:' | tail -3 | sed 's/^/   /'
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

only_display() {   # a passthrough device is the only display adapter (PCI class 03) of the host
  local c
  for c in /sys/bus/pci/devices/*/class; do
    [[ $(cat "$c") == 0x03* ]] || continue
    [[ " ${DEVS[*]} " == *" $(basename "$(dirname "$c")") "* ]] || return 1
  done
}
# The first entry of 10_linux again, without the reservation: it follows the updates of the kernel. The default entry stays the first one
screen_entry() {
  only_display || { log "another display on this host: no boot entry needed"; return; }
  [ $DEBIAN = 1 ] || { log "WARN: the card is the only display: no picture after vfio-pci takes it, use ssh"; return; }
  write /etc/grub.d/11_lab_screen "$(cat <<'SCRIPT'
#!/bin/sh
# A boot with a picture: the GPU stays with the host, the VM of the lab starts without it. Written by scripts/host-pci-passthrough.sh.
"$(dirname "$0")/10_linux" 2>/dev/null | awk '/^menuentry / {p = 1} p {print} p && /^}/ {exit}' | sed -E \
  -e "s/^menuentry '[^']*'/menuentry 'Ubuntu WITH A SCREEN (the first entry gives the GPU to the lab: its picture freezes, the host works)'/" \
  -e "s/'gnulinux-simple-[^']*'/'lab-screen'/" \
  -e '/^[[:space:]]*linux/{s/ vfio-pci\.ids=[^ ]*//g; s/ rd\.driver\.pre=vfio-pci//g; s/$/ module_blacklist=vfio_pci/}'
SCRIPT
)"
  run chmod 755 /etc/grub.d/11_lab_screen
  # Gone since Linux 6.2 (part of vfio): asked for, it writes an error at each boot
  local f; for f in $(grep -lsx vfio_virqfd /etc/modules /etc/modules-load.d/*.conf); do run sed -i 's/^vfio_virqfd$/# & (part of vfio since Linux 6.2)/' "$f"; done
}

setup() {
  [ $DRY = 1 ] || [ "$(id -u)" = 0 ] || die "run as root"
  local cap=""
  [ -n "$LNK" ] && cap="
# Cap of the link speed: Target Link Speed of the upstream port = $SPEED GT/s (Link Control 2 = $LNK). The GPU changes
# the speed of the link itself (low when idle, high under load); with a higher target than the link holds, its speed-up
# fails and the link falls back to 2.5 GT/s.
for p in \$(printf '%s\\n' \"\${ports[@]}\" | sort -u); do setpci -s \"\$p\" CAP_EXP+30.w=000$LNK:000f; done"
  write /etc/modprobe.d/vfio-gpu.conf "# PCI passthrough ($IDS): reserved for a VM, vfio-pci before the host drivers (scripts/host-pci-passthrough.sh)
options vfio-pci ids=$IDS$NOD3
$(for m in nvidia nvidia_drm snd_hda_intel $(for d in "${DEVS[@]}"; do lspci -k -s "$d" | sed -nE 's/^\s*Kernel modules: //p' | tr -d ','; done); do echo "$m"; done | grep -vx vfio-pci | sort -u | sed 's/.*/softdep & pre: vfio-pci/')"
  [ $DRACUT = 0 ] || write /etc/dracut.conf.d/vfio-gpu.conf "# vfio-pci in the initramfs, so it binds the passthrough devices before nvidia.ko (scripts/host-pci-passthrough.sh)
force_drivers+=\" vfio vfio_iommu_type1 vfio_pci \""
  write /usr/local/sbin/gpu-aspm-off.sh "#!/bin/bash
# Turn PCIe ASPM (L0s/L1) off on the link of the passthrough devices ($IDS), before the VMs start.
# The BIOS may enable ASPM and keep PCIe control (_OSC): the kernel argument pcie_aspm=off then cannot clear it,
# and with it an OCuLink GPU link fails (AER CmpltTO, \"PCIe link permanently failed\") when a driver starts the GPU.
# Order: the devices (downstream) first, then the bridges of the card (AMD), then the port of the host. Written by scripts/host-pci-passthrough.sh.
set -u
ports=()
for id in ${IDS//,/ }; do
  for dev in \$(lspci -D -n -d \"\$id\" | awk '{print \$1}'); do
    setpci -s \"\$dev\" CAP_EXP+10.w=0000:0003
    v=\$(cat /sys/bus/pci/devices/\$dev/vendor); up=\$(dirname \"\$(readlink -f /sys/bus/pci/devices/\$dev)\")
    while [ \"\$(cat \"\$up/vendor\" 2>/dev/null)\" = \"\$v\" ]; do setpci -s \"\$(basename \"\$up\")\" CAP_EXP+10.w=0000:0003; up=\$(dirname \"\$up\"); done
    ports+=(\"\$(basename \"\$up\")\")
  done
done
[ \${#ports[@]} -eq 0 ] && { echo \"no passthrough device found: nothing to do\"; exit 0; }
for p in \$(printf '%s\\n' \"\${ports[@]}\" | sort -u); do setpci -s \"\$p\" CAP_EXP+10.w=0000:0003; done$cap
for d in \$(printf '%s\\n' \"\${ports[@]}\" | sort -u); do
  echo \"\$d: \$(lspci -vv -s \"\$d\" | grep -oE 'ASPM (Disabled|L0s L1 Enabled|L1 Enabled|L0s Enabled)' | head -1), \$(lspci -vv -s \"\$d\" | grep -oE 'LnkSta:[^,]*,[^,]*' | head -1), \$(lspci -vv -s \"\$d\" | grep -oE 'Target Link Speed: [0-9.]+GT/s' | head -1)\"
done
exit 0   # never fails the boot: no GPU (dock off, cable unplugged) is not an error"
  run chmod 755 /usr/local/sbin/gpu-aspm-off.sh
  write /etc/systemd/system/gpu-aspm-off.service "[Unit]
Description=Turn PCIe ASPM off (and cap the link speed) on the passthrough GPU link before the VMs start
After=systemd-udev-settle.service systemd-modules-load.service
Before=libvirtd.service virtqemud.service libvirt-guests.service

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=60
ExecStart=/usr/local/sbin/gpu-aspm-off.sh

[Install]
WantedBy=multi-user.target"
  run systemctl daemon-reload
  run systemctl enable gpu-aspm-off.service

  # The VM starts with its passthrough devices when they are there, without them otherwise. libvirt cannot start a
  # domain whose PCI hostdev is missing (dock powered off, cable unplugged, card not enumerated) or dead (a failed
  # link reads 0xffff): with its autostart the hub would stay down. gpu-vm-start.service starts the VM instead,
  # after libvirt and gpu-aspm-off, puts the hostdevs into the definition or takes them out, and never fails the boot.
  local vmstart
  vmstart=$(cat <<'SCRIPT'
#!/bin/bash
# Start the VM @VM@ with its passthrough devices (@DEVS@) when they are present and answer, without them otherwise
# (dock powered off, cable unplugged, link failed): the definition gets or loses its hostdevs at each boot, and if the
# VM does not start with them it starts without. Never fails: the host boot and the VM do not depend on the GPU.
# GPU_VM_START_DRY=1: print the decisions, change nothing. Written by scripts/host-pci-passthrough.sh.
VM=@VM@
DEVS="@DEVS@"
DRY=${GPU_VM_START_DRY:-0}
say() { echo "gpu-vm-start: $*"; }
run() { if [ "$DRY" = 1 ]; then say "[dry-run] $*"; else "$@"; fi; }
xml() {   # the hostdev element of a PCI address 0000:01:00.0
  local dom=${1%%:*} rest=${1#*:}; local bus=${rest%%:*} sf=${rest#*:}
  echo "<hostdev mode='subsystem' type='pci' managed='yes'><source><address domain='0x$dom' bus='0x$bus' slot='0x${sf%%.*}' function='0x${sf#*.}'/></source></hostdev>"
}
in_config() {   # the source address of the hostdev (no type attribute, unlike the address of the device in the VM)
  local dom=${1%%:*} rest=${1#*:}; local bus=${rest%%:*} sf=${rest#*:}
  virsh dumpxml --inactive "$VM" | grep -q "<address domain='0x$dom' bus='0x$bus' slot='0x${sf%%.*}' function='0x${sf#*.}'/>"
}
usable() {   # present, owned by vfio-pci, and its config space answers (a dead link reads ffff)
  local d=$1
  [ -e "/sys/bus/pci/devices/$d" ] || { say "$d absent (dock off or unplugged?)"; return 1; }
  local drv; drv=$(basename "$(readlink "/sys/bus/pci/devices/$d/driver" 2>/dev/null)" 2>/dev/null)
  [ "$drv" = vfio-pci ] || { say "$d bound to '${drv:-none}', not vfio-pci"; return 1; }
  local id; id=$(timeout 5 setpci -s "$d" VENDOR_ID 2>/dev/null)
  [ -n "$id" ] && [ "$id" != ffff ] || { say "$d does not answer (vendor '${id:-none}'): link down?"; return 1; }
}
set_hostdevs() {   # add | remove the hostdevs in the definition (not the running VM)
  local d f
  for d in $DEVS; do
    f=$(mktemp); xml "$d" > "$f"
    if [ "$1" = add ] && ! in_config "$d"; then run virsh attach-device "$VM" "$f" --config >/dev/null && say "hostdev $d added"
    elif [ "$1" = remove ] && in_config "$d"; then run virsh detach-device "$VM" "$f" --config >/dev/null && say "hostdev $d removed"
    fi
    rm -f "$f"
  done
}

virsh dominfo "$VM" >/dev/null 2>&1 || { say "no VM $VM: nothing to do"; exit 0; }
[ "$(virsh domstate "$VM" 2>/dev/null)" = "running" ] && { say "$VM already running"; exit 0; }
ok=1; for d in $DEVS; do usable "$d" || ok=0; done
if [ $ok = 1 ]; then
  say "devices usable: $VM starts with them"; set_hostdevs add
else
  say "WARNING: $VM starts WITHOUT its passthrough devices (they come back at the next boot with the device there)"; set_hostdevs remove
fi
if ! run virsh start "$VM"; then
  if [ $ok = 1 ]; then
    say "WARNING: $VM did not start with its devices: again without them"; set_hostdevs remove; run virsh start "$VM" || say "ERROR: $VM did not start"
  else
    say "ERROR: $VM did not start"
  fi
fi
exit 0
SCRIPT
)
  vmstart=${vmstart//@VM@/$VM}
  vmstart=${vmstart//@DEVS@/${DEVS[*]}}
  write /usr/local/sbin/gpu-vm-start.sh "$vmstart"
  run chmod 755 /usr/local/sbin/gpu-vm-start.sh
  write /etc/systemd/system/gpu-vm-start.service "[Unit]
Description=Start the VM $VM with its passthrough GPU if it is there, without it otherwise
Wants=virtqemud.service
After=virtqemud.service libvirtd.service gpu-aspm-off.service network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=300
ExecStart=/usr/local/sbin/gpu-vm-start.sh

[Install]
WantedBy=multi-user.target"
  run systemctl daemon-reload
  run systemctl enable gpu-vm-start.service
  # This service starts the VM: the autostart of libvirt would try first, and fail without the GPU
  if virsh dominfo "$VM" >/dev/null 2>&1; then run virsh autostart --disable "$VM"; fi

  # Kernel arguments: every boot entry, and the defaults of the next kernels
  local ts; ts=$(date +%Y%m%d-%H%M%S)
  # another card before: its numbers go, everywhere, else the next kernel reserves the card that left and gives the new one to the host
  local f
  for f in /etc/default/grub /etc/kernel/cmdline; do
    [ -f "$f" ] && grep -q 'vfio-pci\.ids=' "$f" && ! grep -qE "vfio-pci\.ids=$IDS([\" ]|\$)" "$f" || continue
    run cp -a "$f" "$f.bak-$ts"; run sed -i -E "s/vfio-pci\.ids=[^\" ]*/vfio-pci.ids=$IDS/" "$f"
  done
  [ $DEBIAN = 1 ] || { run grubby --update-kernel=ALL --remove-args="vfio-pci.ids"; run grubby --update-kernel=ALL --args="$ARGS"; }
  if ! grep -q 'pcie_aspm=off' /etc/default/grub; then
    run cp -a /etc/default/grub "/etc/default/grub.bak-$ts"
    run sed -i "s/^GRUB_CMDLINE_LINUX=\"\(.*\)\"/GRUB_CMDLINE_LINUX=\"\1 $ARGS\"/" /etc/default/grub
  fi
  if [ -f /etc/kernel/cmdline ] && ! grep -q 'pcie_aspm=off' /etc/kernel/cmdline; then
    run cp -a /etc/kernel/cmdline "/etc/kernel/cmdline.bak-$ts"
    run sed -i "s/[[:space:]]*\$/ $ARGS/" /etc/kernel/cmdline
  fi
  if [ $DEBIAN = 1 ]; then
    local m
    [ $DRACUT = 1 ] || for m in vfio vfio_iommu_type1 vfio_pci; do
      grep -qx "$m" /etc/initramfs-tools/modules || run sed -i "\$a $m" /etc/initramfs-tools/modules
    done
    screen_entry
    run update-grub
    run update-initramfs -u || die "update-initramfs failed: do not reboot"
    checked "$(readlink -f /boot/initrd.img)"
    return
  fi
  local k; k=$(grubby --default-kernel); k=${k##*/vmlinuz-}     # /boot can be a folder of the root file system: only the name counts
  run dracut -f "/boot/initramfs-$k.img" "$k" || die "dracut failed: do not reboot"
  checked "/boot/initramfs-$k.img"
}

# Without vfio-pci in the initramfs the driver of the host takes the GPU first, and nothing says so: look before saying done
checked() {
  [ $DRY = 1 ] && return
  local list; if [ $DRACUT = 1 ]; then list=$(lsinitrd "$1" 2>/dev/null); else list=$(lsinitramfs "$1"); fi
  grep -q 'vfio-pci\.ko' <<<"$list" || die "no vfio-pci in $1: the GPU would stay with the host"
  mkdir -p /var/lib/lab-host; echo "$IDS" > /var/lib/lab-host/vfio-ids       # read by scripts/host-prepare.sh
  log "done: shut the VMs down (virsh shutdown <vm>), reboot, then: $0 status"
}

case $MODE in
  status) status ;;
  setup) setup ;;
  screen-entry) [ $DRY = 1 ] || [ "$(id -u)" = 0 ] || die "run as root"; screen_entry; [ ! -e /etc/grub.d/11_lab_screen ] || run update-grub ;;
  *) die "usage: $0 status | setup | screen-entry [--dry-run]" ;;
esac
