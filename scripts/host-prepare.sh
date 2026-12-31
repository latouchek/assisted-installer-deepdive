#!/usr/bin/env bash
# Prepares one host of the lab: packages, KVM, libvirt, storage pool, Open vSwitch, bridge on the LAN, networks of the VMs,
# time, DNS, firewall, GPU for a VM. Each step looks first and does only what is missing: run it as many times as needed.
#
# Do not call it by hand: scripts/lab-hosts.py prepare sends it to each host with what it found there (LAB_NIC, LAB_POOL_PATH...).
#   (no option)    says what is missing, changes nothing
#   --apply        does it, except:
#   --network      with --apply: moves the LAN card into a bridge (a few seconds without network, rolls back by itself)
#   --gpu          with --apply: reserves the GPU for its VM from the next boot; the host loses it, as a display too
# It never formats a disk, reboots, stops a VM, removes a network that a VM uses, or replaces a value of config/local.env.
# Exit code: 0 ready, 1 something to do, 2 a problem only a person can solve.
set -u     # no pipefail: "virsh ... | grep -q" would fail when grep stops reading early
APPLY=0 NETWORK=0 GPU=0
for o in "$@"; do case $o in --apply) APPLY=1 ;; --network) NETWORK=1 ;; --gpu) GPU=1 ;; *) echo "unknown option $o"; exit 2 ;; esac; done
: "${LAB_ROLES:?started by scripts/lab-hosts.py prepare}" "${LAB_NIC?}" "${LAB_BRIDGE:?}" "${LAB_POOL_PATH:?}" "${LAB_HOST_IP:?}" "${LAB_LAN:?}" "${GATEWAY:?}" "${LAB_DNS:?}" "${LAB_REPO:?}"
export LC_ALL=C DEBIAN_FRONTEND=noninteractive LIBVIRT_DEFAULT_URI=qemu:///system
LOG=/var/log/lab-host-prepare.log; POOL=${LIBVIRT_POOL:-images}
TODO=0; KO=0
ok()   { echo "OK    $*"; }
ko()   { echo "KO    $*"; KO=$((KO + 1)); }
todo() { echo "TODO  $*"; TODO=$((TODO + 1)); }
role() { [[ " $LAB_ROLES " == *" $1 "* ]]; }
have() { command -v "$1" >/dev/null 2>&1; }
quiet() { "$@" >/dev/null 2>&1 < /dev/null; }
# step <what is ready> <what is missing> <test> <action>: test, act with --apply, test again
step() {
  if $3; then ok "$1"; return 0; fi
  if [ $APPLY = 0 ]; then todo "$2"; return 1; fi
  echo "...   $2"
  echo "== $(date -Iseconds) $2" >> "$LOG"
  ( set -e; $4 ) >> "$LOG" 2>&1 < /dev/null
  if $3; then echo "done  $1"; else ko "$2: failed, end of $LOG: $(tail -n 3 "$LOG" | tr '\n' '|' | cut -c1-300)"; return 1; fi
}
[ "$(id -u)" = 0 ] || { ko "not root"; exit 2; }
FAMILY=apt; have dnf && FAMILY=dnf

# ---- 1. the processor
if ! grep -qE '^flags.*\b(vmx|svm)\b' /proc/cpuinfo; then ko "no hardware virtualization: enable VT-x or AMD-V (SVM) in the BIOS"; exit 2; fi
kvm() { [ -e /dev/kvm ]; }
kvm_on() { modprobe kvm; modprobe kvm_intel || modprobe kvm_amd; }
step "KVM" "load the KVM module" kvm kvm_on

# ---- 2. packages: only those the roles of this host need
if [ $FAMILY = dnf ]; then
  P="libvirt-daemon-kvm libvirt-client qemu-kvm qemu-img openvswitch podman jq curl openssl python3-pyyaml bind-utils httpd-tools chrony pciutils git tar"
  { role hub || role control; } && P+=" dnsmasq unzip"; role hub && P+=" coreos-installer"
  missing() { local p; for p in $P; do rpm -q --whatprovides "$p" >/dev/null 2>&1 || echo "$p"; done; }
  install_() { dnf -y install $(missing); }
else
  P="qemu-system-x86 qemu-utils libvirt-daemon-system libvirt-clients openvswitch-switch podman jq curl openssl python3-yaml bind9-dnsutils apache2-utils chrony pciutils git tar"
  { role hub || role control; } && P+=" dnsmasq unzip"
  missing() { local p; for p in $P; do [ "$(dpkg-query -W -f='${db:Status-Status}' "$p" 2>/dev/null)" = installed ] || echo "$p"; done; }
  # dnsmasq starts as soon as it is installed: without its configuration it fights with systemd-resolved for port 53
  install_() { [[ "$P" == *dnsmasq* ]] && dns_write; apt-get -q update; apt-get -qy install $(missing); }
fi
packages() { [ -z "$(missing)" ]; }

dns_write() {   # one server per lab host: the names of every cluster, the rest from the router
  mkdir -p /etc/dnsmasq.d
  { echo "# Written by scripts/host-prepare.sh: names of the clusters of the lab. Everything else: the router."
    if ! grep -RqsE '^listen-address' /etc/dnsmasq.d --include='*' --exclude=ztp-lab-hosts.conf; then
      printf 'listen-address=127.0.0.1\nlisten-address=%s\nno-resolv\nserver=%s\n' "$LAB_HOST_IP" "$GATEWAY"
      # The libvirt package of Ubuntu brings a file with bind-interfaces, which refuses bind-dynamic
      grep -RqsE '^bind-interfaces' /etc/dnsmasq.d --exclude=ztp-lab-hosts.conf || echo bind-dynamic
    fi
    echo "local=/$DOMAIN/"
    local r c ip
    for r in $LAB_RECORDS; do c=${r%%=*} ip=${r#*=}
      printf 'host-record=api.%s,%s\nhost-record=api-int.%s,%s\naddress=/.apps.%s/%s\n' "$c.$DOMAIN" "$ip" "$c.$DOMAIN" "$ip" "$c.$DOMAIN" "$ip"
      case $c in hub-cluster) echo "host-record=sno-hub.$c.$DOMAIN,$ip" ;; *) echo "host-record=$c-node0.$c.$DOMAIN,$ip" ;; esac
    done; } > /etc/dnsmasq.d/ztp-lab-hosts.conf
}
DOMAIN=${BASE_DOMAIN:-lab.test}
step "packages" "install: $(missing | paste -sd' ')" packages install_

if role hub || role control; then
  # Neither is in the repositories of the distributions: official archives, checksum verified
  terraform_() { have terraform; }
  get_terraform() { local v d; v=$(curl -sf https://checkpoint-api.hashicorp.com/v1/check/terraform | jq -r .current_version); d=$(mktemp -d); cd "$d"
    curl -sfO "https://releases.hashicorp.com/terraform/$v/terraform_${v}_linux_amd64.zip"; curl -sf "https://releases.hashicorp.com/terraform/$v/terraform_${v}_SHA256SUMS" | grep linux_amd64.zip | sha256sum -c
    unzip -qo "terraform_${v}_linux_amd64.zip" terraform; install -m 755 terraform /usr/local/bin/; cd /; rm -rf "$d"; }
  step "terraform" "install terraform (releases.hashicorp.com)" terraform_ get_terraform
  oc_() { have oc; }
  get_oc() { local u=https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable d; d=$(mktemp -d); cd "$d"
    curl -sfO $u/openshift-client-linux.tar.gz; curl -sf $u/sha256sum.txt | grep ' openshift-client-linux.tar.gz$' | sha256sum -c
    tar xzf openshift-client-linux.tar.gz oc; install -m 755 oc /usr/local/bin/; cd /; rm -rf "$d"; }
  step "oc" "install oc (mirror.openshift.com)" oc_ get_oc
fi
role hub && [ $FAMILY = apt ] && ! have coreos-installer && ko "coreos-installer is not packaged for this system: give the hub to a Fedora or RHEL host (LAB_PLACE)"

# ---- 3. libvirt: one daemon per driver on Fedora and RHEL, libvirtd on Debian and Ubuntu
modular() { systemctl cat virtqemud.socket >/dev/null 2>&1 && ! systemctl is-active -q libvirtd.service; }
libvirt() { have virsh && quiet virsh uri && quiet virsh net-list && quiet virsh pool-list && { systemctl is-enabled -q virtqemud.service || systemctl is-enabled -q libvirtd.service; } 2>/dev/null; }
libvirt_on() { if modular; then for d in qemu network storage nodedev nwfilter secret interface; do systemctl enable --now "virt${d}d.socket"; done; systemctl enable --now virtqemud.service virtnetworkd.service virtstoraged.service
  else systemctl enable --now libvirtd.service; fi; }
step "libvirt" "start libvirt, and at each boot" libvirt libvirt_on

# ---- 4. storage pool
pool() { have virsh && virsh pool-info "$POOL" 2>/dev/null | grep -q 'State:.*running' && virsh pool-info "$POOL" | grep -q 'Autostart:.*yes'; }
pool_on() {
  if ! quiet virsh pool-info "$POOL"; then
    mkdir -p "$LAB_POOL_PATH"
    # another folder than the usual one: SELinux must let the VMs read it
    if [[ "$LAB_POOL_PATH" != /var/lib/libvirt/* ]] && have selinuxenabled && selinuxenabled; then
      have semanage || dnf -y install policycoreutils-python-utils
      semanage fcontext -a -t virt_image_t "$LAB_POOL_PATH(/.*)?" || true; restorecon -R "$LAB_POOL_PATH"
    fi
    virsh pool-define-as "$POOL" dir --target "$LAB_POOL_PATH"
  fi
  virsh pool-info "$POOL" | grep -q 'State:.*running' || virsh pool-start "$POOL"
  virsh pool-autostart "$POOL"
}
step "storage pool $POOL in $LAB_POOL_PATH" "create the storage pool $POOL in $LAB_POOL_PATH" pool pool_on
free=$(df -BG --output=avail "$(p=$LAB_POOL_PATH; until [ -d "$p" ]; do p=$(dirname "$p"); done; echo "$p")" | tail -1 | tr -dc 0-9)
[ "$free" -ge "${POOL_MIN_FREE_GIB:-150}" ] && ok "$free GiB free for the VMs" || ko "$free GiB free for the VMs, ${POOL_MIN_FREE_GIB:-150} at least: free some, or add a disk (docs/00-lab-setup.md)"

# ---- 5. Open vSwitch: the bridge of the VLANs, and its addresses at each boot
OVS=openvswitch; [ $FAMILY = apt ] && OVS=openvswitch-switch
ovs() { have ovs-vsctl && ovs-vsctl --timeout=5 br-exists ovsbr0 2>/dev/null && ip -4 addr show vlan20 2>/dev/null | grep -q 'inet ' && systemctl is-enabled -q lab-ovs.service 2>/dev/null; }
ovs_on() { systemctl enable --now $OVS.service
  sed -e "s|@REPO@|$LAB_REPO|" -e "s|openvswitch.service|$OVS.service|g" "$LAB_REPO/terraform/network/lab-ovs.service" > /etc/systemd/system/lab-ovs.service
  # bash named here: with SELinux enforcing, systemd may not run a script of /opt directly
  sed -i 's|^ExecStart=/opt|ExecStart=/usr/bin/bash /opt|' /etc/systemd/system/lab-ovs.service
  systemctl daemon-reload; systemctl enable lab-ovs.service; systemctl restart lab-ovs.service; }
step "Open vSwitch: ovsbr0, VLANs 20-25, again at each boot" "configure Open vSwitch: ovsbr0, VLANs 20-25, lab-ovs.service" ovs ovs_on

# ---- 6. the LAN card in a bridge: the VMs get addresses of the LAN
bridge() { [ -d "/sys/class/net/$LAB_BRIDGE/bridge" ] && ip -4 addr show "$LAB_BRIDGE" | grep -q " $LAB_HOST_IP/"; }
bridge_on() { local s=lan-bridge.sh i; have nmcli && quiet systemctl is-active NetworkManager || s=lan-bridge-netplan.sh
  bash "$LAB_REPO/terraform/network/$s" "$LAB_NIC" "$LAB_BRIDGE"
  for i in $(seq 1 45); do sleep 2; bridge && ping -c1 -W2 "$GATEWAY" && return 0
    systemctl is-active -q "lan-bridge-switch-$LAB_BRIDGE.service" || { [ "$i" -gt 5 ] && ! bridge && break; }; done
  journalctl -u "lan-bridge-switch-$LAB_BRIDGE" -n 5 -o cat --no-pager; return 1; }
if bridge; then ok "bridge $LAB_BRIDGE on the LAN ($LAB_HOST_IP)"
elif [ -z "$LAB_NIC" ]; then ko "no physical network card has the address $LAB_HOST_IP"
elif [ $APPLY = 1 ] && [ $NETWORK = 0 ]; then todo "move $LAB_NIC into the bridge $LAB_BRIDGE: cuts the network a few seconds, only with --network"
else step "bridge $LAB_BRIDGE on the LAN ($LAB_HOST_IP), with $LAB_NIC" "move $LAB_NIC into the bridge $LAB_BRIDGE (--network: cuts the network a few seconds)" bridge bridge_on; fi

# ---- 7. networks of the VMs
net_is() { have virsh && virsh net-info "$1" 2>/dev/null | grep -q 'Active:.*yes' && virsh net-info "$1" | grep -q 'Autostart:.*yes'; }
net_up() {  # <name> <xml>
  quiet virsh net-info "$1" || { local f; f=$(mktemp); echo "$2" > "$f"; virsh net-define "$f"; rm -f "$f"; }
  virsh net-info "$1" | grep -q 'Active:.*yes' || virsh net-start "$1"; virsh net-autostart "$1"; }
lab() { net_is lab-net && virsh net-dumpxml lab-net | grep -q "bridge name=.$LAB_BRIDGE'"; }
lab_on() { net_up lab-net "<network><name>lab-net</name><forward mode='bridge'/><bridge name='$LAB_BRIDGE'/></network>"; }
if ! bridge; then todo "network lab-net: after the bridge"
elif quiet virsh net-info lab-net && ! virsh net-dumpxml lab-net | grep -q "bridge name=.$LAB_BRIDGE'"; then ko "lab-net exists and is not on $LAB_BRIDGE: its VMs must be off to change it (ztp/README.md Step 36)"
else step "network lab-net on $LAB_BRIDGE" "create the network lab-net on $LAB_BRIDGE" lab lab_on; fi
trunk() { net_is osp-trunk-network; }
trunk_on() { net_up osp-trunk-network "<network><name>osp-trunk-network</name><forward mode='bridge'/><bridge name='ovsbr0'/><virtualport type='openvswitch'/>
  <portgroup name='vlan-native' default='yes'><vlan><tag id='1' nativeMode='untagged'/></vlan></portgroup>
  <portgroup name='vlan-all'><vlan trunk='yes'><tag id='1' nativeMode='untagged'/><tag id='20'/><tag id='21'/><tag id='22'/><tag id='23'/><tag id='24'/><tag id='25'/></vlan></portgroup></network>"; }
step "network osp-trunk-network" "create the network osp-trunk-network on ovsbr0" trunk trunk_on
# The stock network "default" of libvirt has the same addresses, 192.168.122.0/24: stopped (not deleted), and only without VM
users() { local v; for v in $(virsh list --all --name); do virsh dumpxml "$v" | grep -q "network='default'" && echo "$v"; done; }
ctl() { net_is rhoso-ctlplane; }
ctl_on() { if virsh net-dumpxml default 2>/dev/null | grep -q "192.168.122.1'"; then virsh net-autostart default --disable; quiet virsh net-destroy default || true; fi
  net_up rhoso-ctlplane "<network><name>rhoso-ctlplane</name><forward mode='nat'/><ip address='192.168.122.1' netmask='255.255.255.0'><dhcp><range start='192.168.122.100' end='192.168.122.254'/></dhcp></ip></network>"; }
if ! ctl && have virsh && [ -n "$(users)" ]; then ko "the network default (192.168.122.0/24) is used by $(users | paste -sd' '), rhoso-ctlplane needs the same addresses: move these VMs"
else step "network rhoso-ctlplane" "create the network rhoso-ctlplane (the stock network default is stopped, not deleted)" ctl ctl_on; fi

# ---- 8. time
CHRONY=/etc/chrony.conf UNIT=chronyd; [ -d /etc/chrony/conf.d ] && CHRONY=/etc/chrony/conf.d/lab.conf UNIT=chrony
ntp() { have chronyc && quiet systemctl is-active $UNIT && chronyc accheck "${LAB_LAN%.*}.250" 2>/dev/null | grep -q allowed; }
ntp_on() { grep -qxs "allow $LAB_LAN" $CHRONY || echo "allow $LAB_LAN" >> $CHRONY; grep -rqsE '^local ' /etc/chrony.conf /etc/chrony || echo "local stratum 10" >> $CHRONY; systemctl enable $UNIT; systemctl restart $UNIT; sleep 2; }
step "time served to $LAB_LAN" "serve the time to $LAB_LAN (chrony)" ntp ntp_on

# ---- 9. names: tested by asking them, whatever the files are
ask() { local r c ip; for r in ${LAB_RECORDS:-}; do c=${r%%=*} ip=${r#*=}; [ "$(dig +short +time=2 +tries=1 "@$1" "api.$c.$DOMAIN" | tail -1)" = "$ip" ] && [ "$(dig +short +time=2 +tries=1 "@$1" "x.apps.$c.$DOMAIN" | tail -1)" = "$ip" ] || return 1; done; }
if role hub || role control; then
  dns() { have dig && quiet systemctl is-enabled dnsmasq && ask "$LAB_HOST_IP"; }
  dns_on() { dns_write; dnsmasq --test
    # at boot the address of the bridge comes late: wait for the network, and try again
    mkdir -p /etc/systemd/system/dnsmasq.service.d
    printf '[Unit]\nWants=network-online.target\nAfter=network-online.target\nStartLimitIntervalSec=0\n[Service]\nRestart=on-failure\nRestartSec=5\n' > /etc/systemd/system/dnsmasq.service.d/lab.conf
    systemctl daemon-reload; systemctl enable dnsmasq; systemctl restart dnsmasq; sleep 2; }
  step "DNS server of the lab: ${LAB_RECORDS:-}" "serve the names of the clusters (dnsmasq)" dns dns_on
fi
NAME=$(set -- ${LAB_RECORDS:-x=}; echo "$1")
resolve() { [ "$(getent ahostsv4 "api.${NAME%%=*}.$DOMAIN" | awk 'NR==1{print $1}')" = "${NAME#*=}" ]; }
resolve_on() { quiet systemctl is-active systemd-resolved || { echo "no systemd-resolved: add 'nameserver $LAB_DNS' to the DNS configuration of this host"; return 1; }
  mkdir -p /etc/systemd/resolved.conf.d; local d=$LAB_DNS; { role hub || role control; } && d=127.0.0.1
  printf '[Resolve]\nDNS=%s\nDomains=~%s\n' "$d" "$DOMAIN" > /etc/systemd/resolved.conf.d/lab.conf; systemctl restart systemd-resolved; sleep 2; }
if ! resolve && ! role hub && ! role control && have dig && ! ask "$LAB_DNS"; then todo "names of the lab on this host: after the DNS server $LAB_DNS"
else step "this host resolves $DOMAIN" "ask the names of $DOMAIN to the lab" resolve resolve_on; fi

# ---- 10. firewall
PORTS="123/udp"; { role hub || role control; } && PORTS+=" 53/udp 53/tcp"; role hub && PORTS+=" 8080/tcp 8090/tcp 8888/tcp"; role spoke && PORTS+=" 8100/tcp"
if quiet systemctl is-active firewalld; then
  zone() { firewall-cmd --get-zone-of-interface="$LAB_BRIDGE" 2>/dev/null || firewall-cmd --get-default-zone; }
  fw() { local p; for p in $PORTS; do quiet firewall-cmd --zone="$(zone)" --query-port="$p" || return 1; done; }
  fw_on() { local p; for p in $PORTS; do firewall-cmd --zone="$(zone)" --add-port="$p"; firewall-cmd --permanent --zone="$(zone)" --add-port="$p"; done; }
  step "firewalld: $PORTS open" "open in firewalld: $PORTS" fw fw_on
elif have ufw && ufw status | grep -q '^Status: active'; then
  fw() { local p s; s=$(ufw status); for p in $PORTS; do grep -qE "^$p +ALLOW" <<<"$s" || return 1; done; }
  fw_on() { local p; for p in $PORTS; do ufw allow from "$LAB_LAN" to any port "${p%/*}" proto "${p#*/}"; done; }
  step "ufw: $PORTS open" "open in ufw: $PORTS" fw fw_on
else ok "no active firewall"; fi

# ---- 11. settings of this host for the deployment scripts: only the missing ones
E=$LAB_REPO/config/local.env; VARS="LAB_SUBNET_PREFIX LAB_HOST_IP GATEWAY ISO_DIR PCI_PASSTHROUGH PCI_PASSTHROUGH_VM"; role hub && VARS+=" SNO_IP"
unset_() { local v; for v in $VARS; do [ -n "${!v:-}" ] && ! grep -qs "^$v=" "$E" && echo "$v"; done; }
settings() { [ -z "$(unset_)" ]; }
settings_on() { local v; mkdir -p "$(dirname "$E")"; for v in $(unset_); do echo "$v=\"${!v}\"" >> "$E"; done; }
step "config/local.env" "add to config/local.env: $(unset_ | paste -sd' ')" settings settings_on
for v in $VARS; do
  now=$(sed -nE "s/^$v=//p" "$E" 2>/dev/null | tail -1 | tr -d "\"'")
  [ -n "$now" ] && [ -n "${!v:-}" ] && [ "$now" != "${!v}" ] && ko "config/local.env says $v=$now, this host has ${!v}: correct the line, or remove it"
done
if role hub || role control; then
  [ -s "$LAB_REPO/pull-secret.json" ] && ok "pull secret" || ko "no $LAB_REPO/pull-secret.json: copy it there (docs/00-lab-setup.md), never in Git"
  ls /root/.ssh/id_ed25519.pub >/dev/null 2>&1 && ok "SSH key" || step "SSH key" "create /root/.ssh/id_ed25519" "test -s /root/.ssh/id_ed25519.pub" "ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519"
fi

# ---- 12. the GPU of this host, for its VM
if [ -n "${PCI_PASSTHROUGH:-}" ]; then
  drv() { basename "$(readlink "/sys/bus/pci/devices/$1/driver" 2>/dev/null)" 2>/dev/null; }
  vfio() { local d; for d in $PCI_PASSTHROUGH; do [ "$(drv "$d")" = vfio-pci ] || return 1; done; }
written() { local d; for d in $PCI_PASSTHROUGH; do grep -qs "$(cut -c3- "/sys/bus/pci/devices/$d/vendor"):$(cut -c3- "/sys/bus/pci/devices/$d/device")" /var/lib/lab-host/vfio-ids || return 1; done; }   # written once the boot image was checked
  gpu_on() { cd "$LAB_REPO" && PCI_PASSTHROUGH=$PCI_PASSTHROUGH PCI_PASSTHROUGH_VM=$PCI_PASSTHROUGH_VM bash scripts/host-pci-passthrough.sh setup; }
  shown=""; for d in $PCI_PASSTHROUGH; do [ "$(cat "/sys/bus/pci/devices/$d/boot_vga" 2>/dev/null)" = 1 ] && shown=", the display of this host: SSH only afterwards"; done
  gone=""; for d in $PCI_PASSTHROUGH; do [ -e "/sys/bus/pci/devices/$d" ] || gone+=" $d"; done
  if [ -n "$gone" ]; then ko "no device$gone any more: the card was changed. On a host of hci-cluster: scripts/hci-vms.sh card <node>; else lab-hosts.py discover, then PCI_PASSTHROUGH in config/local.env"; PCI_PASSTHROUGH=""; fi
fi
if [ -n "${PCI_PASSTHROUGH:-}" ]; then
  for d in $PCI_PASSTHROUGH; do   # vfio-pci takes cards by model, not by slot
    for t in $(lspci -Dn -d "$(cut -c3- "/sys/bus/pci/devices/$d/vendor"):$(cut -c3- "/sys/bus/pci/devices/$d/device")" 2>/dev/null | cut -d' ' -f1); do
      [[ " $PCI_PASSTHROUGH " == *" $t "* ]] || echo "WARN  $t is the same model as $d: the host loses it too"; done; done
  if vfio; then ok "GPU $PCI_PASSTHROUGH reserved for $PCI_PASSTHROUGH_VM (vfio-pci)"
  elif written; then todo "reboot this host: the GPU $PCI_PASSTHROUGH goes to vfio-pci at boot. Still '$(drv "${PCI_PASSTHROUGH%% *}")' after a reboot: scripts/host-pci-passthrough.sh status"
  elif [ $APPLY = 1 ] && [ $GPU = 0 ]; then todo "reserve the GPU $PCI_PASSTHROUGH for $PCI_PASSTHROUGH_VM$shown: only with --gpu"
  else step "GPU settings written" "reserve the GPU $PCI_PASSTHROUGH for $PCI_PASSTHROUGH_VM (--gpu, then a reboot)$shown" written gpu_on && todo "reboot this host, then run this again"; fi
  if ! ls /sys/kernel/iommu_groups/ 2>/dev/null | grep -q .; then
    if [ -e /sys/firmware/acpi/tables/DMAR ] || [ -e /sys/firmware/acpi/tables/IVRS ]; then written && ! grep -q 'iommu=on' /proc/cmdline || todo "the IOMMU is off in the kernel: on after the GPU step and a reboot"
    else ko "no IOMMU: enable VT-d or AMD-Vi (IOMMU) in the BIOS, the GPU cannot go to a VM without it"; fi
  fi
fi
echo "---- $KO KO, $TODO to do"
[ $KO -gt 0 ] && exit 2; [ $TODO -gt 0 ] && exit 1; exit 0
