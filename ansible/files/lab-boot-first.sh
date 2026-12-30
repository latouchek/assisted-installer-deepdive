#!/bin/bash
# This system first in the boot order of the BIOS (ansible/hci-host.yml). Some BIOS put Windows back in first place after a reboot
# (NucBox EVO-T1 V1.05, 2026-12-30): the order alone does not hold, so this system is also named
# for the next boot, at each start (a power cut) and at each stop.
# Windows stays in the menu of GRUB. The entry is found by the partition that holds /boot/efi, not by its number.
set -u
part=$(blkid -s PARTUUID -o value "$(findmnt -no SOURCE /boot/efi)") || exit 0
me=$(efibootmgr -v | grep -i "GPT,$part" | grep -iE '\\EFI\\ubuntu\\' | sed -nE 's/^Boot([0-9A-Fa-f]{4}).*/\1/p' | head -1)
[ -n "$me" ] || { echo "no boot entry for this system"; exit 0; }
order=$(efibootmgr | sed -n 's/^BootOrder: //p'); rest=$(tr ',' '\n' <<<"$order" | grep -vix "$me" | paste -sd,)
new=$me${rest:+,$rest}
[ "$order" = "$new" ] && echo "order already right: $order" || { efibootmgr -q -o "$new" && echo "order was $order, now $new"; }
efibootmgr -q -n "$me" && echo "next boot: $me"
exit 0
