#!/usr/bin/env bash
# Writes the files of a new single-node spoke with one NIC, copied from spoke04 (README part 25): siteconfig/<spoke>/,
# lab/terraform/spoke/<spoke>.tfvars, lab/dnsmasq-<spoke>.conf. Local files only: nothing is created on the lab.
#
# Usage: scripts/new-spoke.sh <spoke> --ip <address> --host <address of the host of the VM> \
#          [--gpu 0000:01:00.0,0000:01:00.1] [--profile sno-rhoai-gpu] [--vcpu 22] [--memory-gib 50] [--mac <mac>]
#   --gpu      PCI functions to pass (scripts/host-pci-passthrough.sh status on that host); without it, no GPU: give a --profile
#              without GPU policies (sno-rhoai)
#   --mac      default: the first ba:bb:cc:11:99:xx that no cluster of this repository uses
# Then: read the files, add the line in siteconfig/kustomization.yaml, scripts/spoke-preflight.py <spoke>
# More NICs, a bond, three nodes: copy spoke03 or hci01 by hand (skills/ztp-lab/references/spokes.md).
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
S=${1:-}; [[ $S =~ ^[a-z][a-z0-9-]{1,20}$ ]] || { sed -n '2,14p' "$0"; exit 2; }; shift
IP= HOST= GPU= PROFILE= VCPU=22 MEM=50 MAC=
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || { echo "$1: value missing" >&2; exit 2; }
  case $1 in --ip) IP=$2;; --host) HOST=$2;; --gpu) GPU=$2;; --profile) PROFILE=$2;; --vcpu) VCPU=$2;; --memory-gib) MEM=$2;; --mac) MAC=${2,,};; *) echo "unknown option $1" >&2; exit 2;; esac
  shift 2
done
[[ $IP =~ ^[0-9.]+$ && $HOST =~ ^[0-9.]+$ ]] || { echo "--ip and --host are needed" >&2; exit 2; }
[[ $VCPU =~ ^[0-9]+$ && $MEM =~ ^[0-9]+$ ]] || { echo "--vcpu and --memory-gib are numbers" >&2; exit 2; }
[ -n "$GPU" ] || [ -n "$PROFILE" ] || { echo "no --gpu: give a --profile without GPU policies, sno-rhoai for example" >&2; exit 2; }
PROFILE=${PROFILE:-sno-rhoai-gpu}
[ -z "$GPU" ] || [[ $GPU =~ ^[0-9a-f:.]+(,[0-9a-f:.]+)*$ ]] || { echo "--gpu: PCI addresses separated by commas" >&2; exit 2; }
VARS=lab/terraform/spoke/$S.tfvars; DNS=lab/dnsmasq-$S.conf
for f in "siteconfig/$S" "$VARS" "$DNS"; do [ ! -e "$f" ] || { echo "$f exists: nothing written" >&2; exit 1; }; done
if [ -z "$MAC" ]; then
  for n in $(seq 21 99); do MAC=ba:bb:cc:11:99:$n; grep -rqi "$MAC" siteconfig lab/terraform/spoke --include='*.yaml' --include='*.tfvars' || break; done
fi
[[ $MAC =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || { echo "invalid MAC $MAC" >&2; exit 2; }

adapt() { sed -e "s/spoke04/$S/g" -e "s/192\.168\.8\.43/$IP/g" -e "s/192\.168\.8\.82/$HOST/g" -e "s/ba:bb:cc:11:99:20/$MAC/g" "$1"; }
mkdir "siteconfig/$S"
for f in siteconfig/spoke04/*.yaml; do adapt "$f" > "siteconfig/$S/$(basename "$f")"; done
sed -i -e "1s/.*/# Single Node OpenShift \"$S\" on the host $HOST, written by scripts\/new-spoke.sh from spoke04 (README part 25)./" \
  -e "s/ztp-profile: .*/ztp-profile: $PROFILE/" "siteconfig/$S/clusterinstance.yaml"
adapt lab/dnsmasq-spoke04.conf > "$DNS"
gpu=; [ -z "$GPU" ] || gpu="pci_passthrough = [\"${GPU//,/\", \"}\"] # every function of the GPU"
cat > "$VARS" <<TF
# Spoke $S (siteconfig/$S) on the host $HOST, written by scripts/new-spoke.sh. From the main checkout (Terraform state):
#   terraform -chdir=lab/terraform/spoke workspace select -or-create $S
#   terraform -chdir=lab/terraform/spoke apply -var-file=$S.tfvars
libvirt_uri = "qemu+ssh://root@$HOST/system"
name        = "$S-node0"
# With a GPU, VFIO pins all the memory of the VM: leave ~10 GiB to the host
vcpu       = $VCPU
memory_mib = $((MEM * 1024))
mac        = "$MAC"
os_disk_gib     = 200
data_disk_gib   = 150
machine_type    = "q35"
$gpu
TF
echo "written: siteconfig/$S/ $VARS $DNS (MAC $MAC, profile $PROFILE)"
echo "next: add '  - $S' in siteconfig/kustomization.yaml, then the VM, BMC, DNS and Secrets, then scripts/spoke-preflight.py $S"
