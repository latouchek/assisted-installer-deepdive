#!/bin/bash
# dracut module, used once by ansible/tasks/disks.yml then removed: / cannot be shrunk while it is in use
check() { return 0; }
depends() { echo lvm; }
install() {
    inst_multiple e2fsck resize2fs lvm
    inst_simple /etc/lab-shrink.conf
    inst_hook pre-mount 10 "$moddir/labshrink.sh"
}
