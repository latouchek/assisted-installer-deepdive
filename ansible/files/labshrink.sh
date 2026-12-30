#!/bin/sh
# / is not mounted yet. Never blocks the boot: at the first error it says so and leaves the volume as large as it was
. /etc/lab-shrink.conf
say() { echo "<4>lab-shrink: $*" > /dev/kmsg; }
lab_shrink() {
    [ -b "$DEV" ] || { say "no $DEV"; return; }
    e2fsck -fy "$DEV" > /run/lab-shrink.log 2>&1; r=$?
    [ $r -le 1 ] || { say "e2fsck: $r, nothing changed"; return; }
    resize2fs "$DEV" "${FS_GIB}G" >> /run/lab-shrink.log 2>&1 || { say "resize2fs failed, the volume keeps its size"; return; }
    lvm lvreduce -y -f -L "${LV_GIB}g" "$DEV" >> /run/lab-shrink.log 2>&1 || { say "lvreduce failed"; return; }
    say "OK: ${LV_GIB} GiB"
}
lab_shrink
