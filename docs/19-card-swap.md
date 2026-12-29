# 19. Change the graphics card of a node of hci-cluster

Done for real on 2026-12-29: the RTX 3070 of .80 (node 0) replaced by a Radeon RX 6900 XT, OpenShift 5.0.6. From power on to a card offered by the cluster: about 11 minutes.

It is for any card, NVIDIA or AMD, on a host of hci-cluster. Run every command on .83, in `/opt/assisted-installer-deepdive`. `0` is the number of the node: 0 = .80, 1 = .82, 2 = .83.

| Step | Who | Time |
| --- | --- | --- |
| 1. Check, protect the network | script | 1 min |
| 2. Stop the node, switch the host off | script | 5 min |
| 3. Change the card | you | 10 min |
| 4. Give the card to the node | script, one reboot | 5 min |
| 5. Install its operator | script | 3 min, 10 the first time for NVIDIA |
| 6. Test what the card can run | script | 10 min |
| 7. Choose the model | you | |

```mermaid
flowchart TD
  A[hci-swap.sh before N] -->|KO: ports known by their name| B[Ask, then before N --apply] --> A
  A -->|KO: not whole| W[Wait 5 min, 3 times at most, then the cause of that line] --> A
  A -->|0 KO| C[Ask once: stop, power off, one reboot, operator] --> D[hci-swap.sh stop N, then power off]
  D --> P[The person changes the card, switches on]
  P --> E{The host answers after 5 min?}
  E -->|no| S[Screen on the host: ip -br link. Part When it goes wrong]
  E -->|yes| F[hci-vms.sh card N]
  F -->|KO| G[card N --apply, stop of the VM, reboot of the host] --> F
  F -->|0 KO| H[hci-swap.sh back N] --> I[hci-day2.sh gpu] --> J{Another maker or another chip?}
  J -->|same kind| M[The model comes back alone]
  J -->|AMD| K[amd-card-test.sh] --> L[Ask: which model, which engine]
```

## 1. Check, and protect the network

```bash
scripts/hci-swap.sh before 0
```

It must say `OK` twice. `KO ports known by their name` is the dangerous one:

![An AMD card adds two bridges: the network ports change name](images/card-swap-pci.svg)

```bash
scripts/hci-swap.sh before 0 --apply      # the ports are recognized by their MAC address; the link does not stop
```

## 2. Stop the node, then the host

```bash
scripts/hci-swap.sh stop 0                # moves the pods, stops the VM. Wait for OK
ssh root@192.168.8.80 systemctl poweroff
```

- From here to step 4, **stop no other node**: two of three keep the cluster alive.
- .80 also carries the registry, the Assisted Installer and Jellyfin: they stop with it.
- .80 took about 2 minutes to switch off. Wait for the light to go out.

## 3. Change the card

1. Switch off the dock too, and unplug it.
2. Change the card. Connect every power plug, on separate cables if the power supply has them. The RX 6900 XT took 275 W under load.
3. Switch on the dock first, then the host.
4. Wait up to 5 minutes, then `ping 192.168.8.80`.

The node starts by itself, without a card: the cluster is complete again, except the model of that node.

## 4. Give the card to the node

```bash
scripts/hci-vms.sh card 0                 # read only: which card, what is missing
scripts/hci-vms.sh card 0 --apply         # writes the boot settings of the host
ssh root@192.168.8.80 virsh shutdown hci-cluster-node0
ssh root@192.168.8.80 virsh domstate hci-cluster-node0      # again until: shut off
ssh root@192.168.8.80 systemctl reboot
```

Three minutes later:

```bash
scripts/hci-vms.sh card 0                 # OK three times
scripts/hci-swap.sh back 0                # pods allowed again, Ceph, OpenShift AI, Assisted Installer
```

`back` says `KO models without a running pod` as long as the new card has no model: expected here.

## 5. Install the operator of the card

```bash
scripts/detached.sh /var/log/hci-gpu.log $PWD/scripts/hci-day2.sh gpu
scripts/detached.sh --wait /var/log/hci-gpu.log
```

It finds the maker by itself. The end must show each card:

```text
hci-cluster-node0: AMD, amd.com/gpu 1
hci-cluster-node1: NVIDIA, nvidia.com/gpu 1
```

## 6. Test what the card can run

NVIDIA: nothing to do, vLLM runs on it. AMD: a card that is offered is not yet a card that computes.

```bash
scripts/detached.sh /var/log/amd-card-test.log $PWD/scripts/amd-card-test.sh
```

| Card | vLLM of Red Hat | llama.cpp |
| --- | --- | --- |
| RX 6900 XT (`gfx1030`) | **no**: `device kernel image is invalid` | yes: `qwen3-14b`, 50 tokens/s for one user, 159 for four together |

The log ends with `EXIT=3` when only llama.cpp works: that is an answer, not a failure.

The image of Red Hat (vLLM 0.31.0, ROCm 7.14) is built for three chips only: `gfx90a`, `gfx942`, `gfx950`. They are Instinct cards, for data centers. No setting changes that.

## 7. Models

- **Same maker, memory still in the range of the model:** the model comes back by itself in 5 to 10 minutes. Check: `ztp/hci/maas/publish.sh hci-cluster --test`.
- **Another maker:** the model waits for a card that is not there any more. Its keys are kept. Check: `ztp/hci/maas/publish.sh hci-cluster --fits`.
- **Never run `publish.sh --undo` to "repair" it**: it deletes every key of the model. `publish.sh` now refuses to start without the right card.
- KServe and Models-as-a-Service go on saying `Ready` for this model. Look at the pods: `oc -n gpu-models get pods`.

## When it goes wrong

| What you see | Cause | What to do |
| --- | --- | --- |
| The host does not answer after 5 minutes | Its ports changed name, step 1 was not done | Screen and keyboard: `ip -br link` for the new names, then `nmcli con mod <connection> connection.interface-name <new name>` and `nmcli con up <connection>` |
| `no card seen in 192.168.8.80, one is expected` | No power, or loose cable | Everything off, dock included, then dock first |
| On the host, `SMU: No response` again and again, commands on the card hang | The driver of the host took the AMD card, put it to sleep and cannot wake it | Step 4: `vfio-pci` takes the card first and never lets it sleep. If it stays after the reboot: full stop, dock included |
| `boot settings are for '0000:01:00.0 …'` | They are for the former card | Step 4, `--apply` |
| OpenShift AI `Not Ready`, `modules are degraded: ogx`, pods are fine | Its operator did not look again after the stop | `scripts/hci-swap.sh back 0` restarts it |
| `hci-next.sh` says STOP, a model has no card any more | Another maker | Step 7 |

## Go back to the former card

The same steps, from 1. The model published before comes back alone, with its keys.

## Checked, and not checked

- Checked: every step above by hand on .80, `before` on the three hosts, `card` on the three hosts, `back`, `amd-card-test.sh`.
- `hci-swap.sh stop` was written after the swap, from the commands that were run by hand. It has not run yet as a script.
- Not done: the way back to NVIDIA; a change on .82 or .83.
- AMD lists neither this card nor OpenShift 5 for its operator: it works, without support.
