# Configuration (policies) and network of a spoke (skill `ztp-lab`, procedures 4, network)

The hard rules of `SKILL.md` apply here: Git only through a branch and a pull request (never commit or push `main`),
no secret printed, ask before destroying, never claim a check you did not run. Paths are relative to `$ZTP_DIR`,
`KUBECONFIG` is the hub (`SKILL.md`, "Source of truth").

```mermaid
flowchart LR
  E[Edit policies/ on a branch] --> R[render-policies.sh --check]
  R -->|KO| E
  R -->|OK| M[PR, the user merges, refresh] --> N{Spoke already ztp-done?}
  N -->|no| W[spoke-wait.sh: TALM applies the waves]
  N -->|yes, NonCompliant| G[apply-policies.sh, then with --yes] --> K
  N -->|yes, Compliant| K[Check the effect on the spoke]
  W --> K
  K -->|no effect| E
```

### 4. Configuration (policies)
- A cluster gets the policies of every generator whose label it carries; TALM orders them all by wave.
  Software labels `ztp-profile`, network label `ztp-network` (`policies/bond2-trunk.yaml`: NMState operator
  wave 70, NMState 80, VLAN 21 on bond2 wave 90, address derived on the spoke from the node address).
- Generators: `policies/sno-odh.yaml` (OpenShift 5.0: LVMS `stable-5.0`, Open Data Hub 2.35 from the 4.22
  community catalog), `policies/sno-rhoai.yaml` (OpenShift 5.0: LVMS `stable-5.0`, RHOAI `stable-3.x` = 3.6.0, DSC v2,
  ODF MCG `stable-5.0` standalone for S3), `policies/sno-rhoai-gpu.yaml` (OpenShift 5.0: LVMS `stable-5.0`, NFD
  `stable`, NVIDIA GPU Operator `v26.7` with driver `615.71.10` for RHCOS 10, RHOAI `stable-3.x` = 3.6.0). **Each profile but `sno-rhoai-gpu` (installed at its final release) has `<profile>-cluster-version`, a day-2 policy without wave**: ClusterVersion with
  `upstream`, channel and target release (`stable-5.0` / `5.0.4`), compliant when the history
  shows it `Completed`. TALM leaves policies without wave out of the installation CGU, so a new spoke is installed with
  the release of its ClusterImageSet and reports this policy NonCompliant; the update is a CGU created after ztp-done. A newer release = check it is recommended
  (`oc adm upgrade` on a spoke), change `desiredUpdate` and `status.history` in the generator, commit, then a CGU. Waves = annotation `ran.openshift.io/ztp-deploy-wave`; policies stay `inform`.
- Render before pushing: `scripts/render-policies.sh --check` (the plugin of the hub, nothing to install). Channels follow the catalog of the
  spoke's version: check with `oc get packagemanifest <pkg> -n openshift-marketplace` on the spoke.
- New or changed policies on a cluster that is already `ztp-done` are not enforced by themselves: run
  `scripts/apply-policies.sh <spoke>`, then with `--yes` once the user agrees (a `ClusterGroupUpgrade`, README part 13). Keep its name short
  (`<spoke>-update`): TALM names its Placement `<cgu>-<policy>-placement-xxxxx`, and over 63 characters no cluster is
  ever selected (policy stays `inform`). Update of a SNO: `timeout: 120`, ~1 h. The hub itself: deepdive
  `scripts/update-cluster.sh sno-hub` on the hub host (step 0 of its day 2).

### Network of a spoke (README part 9)
Install-time network = `siteconfig/<spoke>/network.yaml`, a JSON patch (`/spec/nodes/0/nodeNetwork`) that
kustomization.yaml adds to the ClusterInstance (name/MAC pairs + nmstate config; `oc kustomize siteconfig/<spoke>`
shows the merged object), rendered
into an NMStateConfig (`nmstate-label: <node>`) that the InfraEnv puts in the ISO. One default route, on the NIC
of `machineNetwork`. Day-2 network = NodeNetworkConfigurationPolicies from a policy. Check on the spoke:
`oc get nncp`, `oc get nns <node> -o json`, `/proc/net/bonding/bond2` (via `oc debug node`), ping `10.21.0.<n>`
and `192.168.122.<n>` from the host. VLAN dead after a host reboot: the host VLAN ports lost their addresses,
`/opt/assisted-installer-deepdive/terraform/network/setup-ovs.sh` (changes host networking: ask first).
