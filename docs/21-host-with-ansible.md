# 21. Prepare a host with Ansible

A fresh Ubuntu Server becomes a host of `hci-cluster` again: network, disks, KVM, card, DNS, Assisted Installer. **Ansible prepares the
host only; the VM belongs to terraform** (`terraform/hci`, through `scripts/hci-vms.sh`). Written and used on 2026-12-30 for 192.168.8.80, after its SSD was replaced.

```mermaid
flowchart LR
  U[Person: Ubuntu Server,<br/>SSH key of the control host for root] --> C[--check --diff] --> P[ansible-playbook hci-host.yml]
  P -->|a disk holds something| A[Ask, then -e erase_data_disk=true] --> P
  P -->|failed=0| V[--tags verify] -->|0 KO| O[Power off, plug the card, power on]
  V -->|KO| R[Its line says what: the part of that name again,<br/>2 times at most] --> V
  O --> V2[--tags verify: the card is reserved] --> B[hci-vms.sh restore N backup<br/>only if its disks are gone] --> T[hci-vms.sh node N: the plan] -->|a disk would change| X[Refused: stop, look for the cause]
  T -->|only the VM changes| T2[hci-vms.sh node N --apply] --> S[hci-power.sh up, or hci-swap.sh back N]
```

## 1. Run it

From the control host:

```bash
cd ansible
ansible-playbook hci-host.yml --check --diff --tags base,boot,network   # what would change
ansible-playbook hci-host.yml                                          # everything. Again: only what is missing
ansible-playbook hci-host.yml --tags verify                            # read only: OK or KO for each point
```

The settings of the host are in `ansible/inventory.yml`: MAC addresses, serial numbers of the disks, card. There is no secret in the
playbook: the pull secret is read on the control host.

## 2. What each part does

| `--tags` | What it does |
| --- | --- |
| `base` | name, time zone, packages, time served to the LAN |
| `boot` | this system starts first, not Windows |
| `network` | bond, bridge `br0`, fixed address. Goes back by itself after 3 minutes if the host no longer answers |
| `gpu` | the card goes to `vfio-pci`; the VM starts with it, or without it when it is missing |
| `disks` | the second disk holds only the VMs, in `/var/lib/libvirt/images` |
| `virt` | pool `images`, network `lab-net`, AppArmor rule for the files of the pool |
| `dns` | names of the cluster |
| `assisted` | Assisted Installer on port 8080 (page) and 8090 (API) |
| `verify` | read only |

## 3. The VM, with terraform

```bash
scripts/hci-vms.sh restore 0 /mnt/ssd-2t/backup-host80/node0   # only if its disks are gone: copy, checksums. Never over a disk that is there
scripts/hci-vms.sh node 0                                      # the plan, read only
scripts/hci-vms.sh node 0 --apply                              # the VM must be stopped
```

`node` refuses a plan that creates, replaces or deletes a disk. The state of terraform is in the main checkout: from a worktree, add
`TF_DIR=/opt/assisted-installer-deepdive/terraform/hci`. Afterwards the plan says `No changes`.

`restore` was written after the copy of 2026-12-30, which used the same commands from the playbook: the script itself has not copied a disk yet.

## 4. What went wrong once, and what is done about it

- **The names of the disks change at a reboot.** `nvme1n1` was the Sabrent before the reboot and the Samsung after it. Every command that
  erases looks for the disk by its **serial number**, in the same command.
- **The names of the network ports change** when a disk or a card is added (`enp49s0` became `enp46s0`). Ports are known by their MAC address.
- **The installer of Ubuntu joins all the disks it is given in one volume**: one disk lost, everything lost. `/` is shrunk during a
  reboot, before it is mounted, then the second disk leaves the volume. It needs `-e erase_data_disk=true`.
- **The BIOS puts Windows first again at each reboot.** The order alone does not hold: the service `lab-boot-first` names Ubuntu for the
  next boot, each time it starts and stops. To go to Windows: the menu of GRUB.
- **"Permission denied" on the disk at the start of the VM**: terraform gives the disks as volumes of the pool, and the AppArmor profile that
  libvirt writes on Ubuntu forgets those. One rule opens the pool to the VMs, the rest of the protection stays.
- **An older copy of a node must not replace a newer one**: the disks are copied only when they are missing.

## 5. Not done here

The local registry (Quay, Gitea, images: `docs/14-disconnected.md`) and Jellyfin.
