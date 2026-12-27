# local-registry: user guide

An agent skill that looks after the local registry of the lab: what it holds, adding a version or an operator, repairs, and what
is missing before an installation without the Internet. `SKILL.md` is for the agent, this page is for you. The full guide is
[docs/14-disconnected.md](../../docs/14-disconnected.md).

You can ask:

- "What is in the local registry, and how much disk is left?"
- "Add OpenShift 5.0.5 to the local registry."
- "Is every image of the 5.0 spokes there?"
- "This pod of the offline cluster cannot pull its image: find out why."
- "Prepare the files for an offline installation of spoke03 on 5.0."

The agent asks before a mirror (hours, hundreds of GB), a deletion, a restart of the registry or a change of the network.
Without an agent: `airgap/registry-status.sh`, from any host of the lab.

The two other skills install the clusters: [assisted-installer-lab](../assisted-installer-lab/README.md) (hub) and
[ztp-lab](../ztp-lab/README.md) (spokes).
