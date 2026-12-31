#!/bin/bash
# What exists only on the control host, copied to another disk: credentials, kubeconfigs, state of terraform, guides, projects without a remote.
# Not the disks of the VMs: Ceph and etcd keep two other copies on the other nodes. The copy holds secrets: a disk that stays with you.
#   scripts/backup-control-host.sh [folder]     default /mnt/ssd-2t/backup-host83. About 1 min; again at any time
# If the host is lost: docs/21-host-with-ansible.md, part "The control host is lost"
set -uo pipefail
B=${1:-/mnt/ssd-2t/backup-host83}; umask 077
[ -d "$(dirname "$B")" ] || { echo "KO   $(dirname "$B") does not exist"; exit 1; }
[ "$(findmnt -no SOURCE -T "$(dirname "$B")" | sed 's/\[.*//')" != "$(findmnt -no SOURCE / | sed 's/\[.*//')" ] || { echo "KO   $B is on the system disk"; exit 1; }
mkdir -p "$B/vm"; chmod 700 "$B"
L=(); for p in /etc /root/guides /root/research /root/.ssh /root/.config /root/.gitconfig /root/.kube /root/.claude/projects /root/.claude/settings.json \
  /root/backup-* /opt/assisted-installer-deepdive /opt/whatsapp-transcripts /opt/Demo /opt/OSP17-AIO; do [ -e "$p" ] && L+=("$p"); done
nice rsync -aHAX --relative --exclude=.terraform/ --exclude=node_modules/ "${L[@]}" "$B/" || { echo "KO   rsync: the copy is not complete"; exit 1; }
for v in $(virsh list --all --name); do virsh dumpxml --inactive "$v" > "$B/vm/$v.xml"; done
for n in $(virsh net-list --all --name); do virsh net-dumpxml "$n" > "$B/vm/net-$n.xml"; done
lsblk -o NAME,SIZE,MODEL,SERIAL,MOUNTPOINTS > "$B/disks.txt"; ip -br a > "$B/addresses.txt"
systemctl list-unit-files --state=enabled --no-legend | awk '{print $1}' > "$B/enabled-units.txt"
date -Is > "$B/date"; sync
for f in credentials kube terraform/hci/terraform.tfstate.d; do
  diff -rq "/opt/assisted-installer-deepdive/$f" "$B/opt/assisted-installer-deepdive/$f" >/dev/null && echo "OK   $f" || { echo "KO   $f differs"; exit 1; }
done
echo "OK   $(du -sh "$B" | cut -f1) in $B"
