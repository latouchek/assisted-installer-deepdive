# Prepare the hub, disconnected lab, OKD (skill `ztp-lab`, procedures 1, 1b, 1c)

The hard rules of `SKILL.md` apply here: Git only through a branch and a pull request (never commit or push `main`),
no secret printed, ask before destroying, never claim a check you did not run. Paths are relative to `$ZTP_DIR`,
`KUBECONFIG` is the hub (`SKILL.md`, "Source of truth").

| Item | Value |
| --- | --- |
| Disconnected lab | README part 17 and deepdive `docs/14-disconnected.md`. Mode of the lab: `oc -n openshift-gitops get applications.argoproj.io clusters -o jsonpath='{.spec.source.repoURL} {.spec.source.path}'` = `http://git.lab.test:3000/... ztp/siteconfig-disconnected` means disconnected. Then: images from Quay `registry.lab.test:8443/mirror`, ISOs `http://images.lab.test`, Git = Gitea mirror of GitHub (refreshed every 10 min, `mirror-sync` to force), the VMs reach the LAN only (boundary `airgap-boundary.sh` on both hosts), spoke pull secret `/opt/airgap/auth.json`, folders `siteconfig-disconnected/` and `policies-disconnected/`, workloads not deployed (label removed). The disconnected settings (`MIRROR_*`, `ZTP_MIRROR_RESOURCES_DIRS`) are in `config/local.env` of the **hub host** only |

```mermaid
flowchart LR
  H{Hub} -->|OpenShift, connected| P[prepare-hub.sh] --> S[Machines, Secrets, preflight 0 KO] --> B[bootstrap-gitops.sh main]
  H -->|disconnected| D[1b: prepare-hub.sh ON the hub host] -->|line 'disconnected: ISOs from'| SD[Secrets with the mirror auth] --> BD[bootstrap-gitops.sh on Gitea]
  D -->|line missing| X[Stop: config/local.env of the hub host]
  H -->|OKD| O[1c: build-okd-catalog.sh, prepare-hub.sh] --> SO[okd-auth.json] --> BO[bootstrap-gitops.sh, siteconfig-okd]
  P -->|a wait times out| R[Fix that operator, run it again: idempotent] --> P
```

The whole construction, and what comes before and after: `references/build-lab.md`.

### 1. Prepare the hub (once, idempotent)
`scripts/prepare-hub.sh` (~10 min): operators, MultiClusterHub with SiteConfig, AgentServiceConfig, metal3
Provisioning, PolicyGenerator plugin in Argo CD. Then `scripts/bootstrap-gitops.sh <branch>`
(`GIT_REPO=<fork url>` for a fork). A new OpenShift minor version for spokes needs its ISO in
`hub/agentserviceconfig.yaml` (`osImages`), then `oc apply -f hub/agentserviceconfig.yaml`.

### 1b. Disconnected lab (README part 17), in this order
1. Hub from the mirror: skill `assisted-installer-lab` on the hub host (`scripts/ai-pod.sh restart configmap-disconnected.yml`,
   then `scripts/deploy-sno-hub.sh`), credentials copied to the spokes host.
2. `prepare-hub.sh` **on the hub host** (its `config/local.env` has the mirror settings):
   `ssh root@192.168.8.80 'cd /opt/assisted-installer-deepdive/ztp && KUBECONFIG=../kube/config-hub-cluster scripts/prepare-hub.sh'`.
   Expected: `disconnected: ISOs from http://images.lab.test, mirrors of 20 sources handed to the spokes` and the
   plugin image by digest (`@sha256:`). Without that line the hub would hand no mirror to the spokes: stop and report.
3. Spoke VM, BMC, DNS as in procedure 2 (steps 1-2); secrets with the mirror credentials:
   `PULL_SECRET_FILE=/opt/airgap/auth.json scripts/create-spoke-secrets.sh <spoke>`.
4. Argo CD on Gitea: `GIT_REPO=http://git.lab.test:3000/lab/assisted-installer-deepdive.git SITECONFIG_PATH=ztp/siteconfig-disconnected POLICIES_PATH=ztp/policies-disconnected scripts/bootstrap-gitops.sh <branch>`.
   The branch must exist in Gitea: `git ls-remote http://git.lab.test:3000/lab/assisted-installer-deepdive.git <branch>`;
   force a refresh with `curl -u gitadmin:$(ssh root@192.168.8.80 cat /opt/airgap/gitea-admin-password) -X POST http://git.lab.test:3000/api/v1/repos/lab/assisted-installer-deepdive/mirror-sync`.
5. Watch as usual. Plateaus seen: BMH `inspecting` ~9 min, `provisioning` to Agent `known` ~5 min, installation ~35 min,
   policies (13, one in wave 1: `sno-rhoai-mirror-catalog`). On the spoke, check that the images come from the mirror
   (README Step 45) and that `oc -n openshift-marketplace get catalogsource redhat-operators` is `READY` on the mirror.
6. Start again from nothing: `scripts/wipe-lab.sh --dry-run`, then `scripts/wipe-lab.sh -y` only if the user asked for a
   wipe. It keeps the mirror, Gitea, the network and DNS; the spoke VM must then be created again (procedure 2, step 1,
   and `lab/setup-sushy.sh` for its new UUID).

### 1c. The same lab with OKD (README part 18)
OKD only, no Red Hat product: hub OKD 5.0.0-okd-scos.10 (`scripts/deploy-sno-okd-hub.sh` with the Assisted Installer
started from `configmap-okd.yml`, or `configmap-okd-disconnected.yml`), spoke03 OKD 4.22.0-okd-scos.10.
1. Catalog of the lab: `scripts/build-okd-catalog.sh` (opm, public bundles: stolostron 0.8.2, TALM upstream,
   argocd-operator, Open Data Hub 2.35, NMState) → `registry.lab.test:8443/mirror/okd/okd-lab-operators:v1`.
2. `scripts/prepare-hub.sh`: detects OKD from the version (`*-okd-*`) and uses `hub-okd/` (catalog, CA of the
   registry, ArgoCD instance `openshift-gitops` with Dex and the OpenShift login, image overrides: image service for
   the EROFS root of SCOS, console plugins of the 5.0 line for PatternFly 6). Engine namespace `stolostron-engine`.
   Check the consoles after it: Fleet management pages styled (not raw buttons), Argo CD login page with
   LOG IN VIA OPENSHIFT. A plugin pod in CrashLoopBackOff with `TLS profile watch: Forbidden` = `hub-okd/console-rbac.yaml`
   not applied; Argo CD `has_sso_error` = `oc -n openshift-gitops get secret argocd-secret` without
   `oidc.dex.clientSecret` (Role `okd-lab-argocd-operator-dex-token`); `failed to verify the token` = ConfigMap
   `okd-lab-ingress-ca` missing (README part 18 troubleshooting).
3. Spoke pull secret `/opt/airgap/okd-auth.json` (`fake` + the registry of the lab), then
   `SITECONFIG_PATH=ztp/siteconfig-okd POLICIES_PATH=ztp/policies-okd scripts/bootstrap-gitops.sh main`
   (disconnected: `GIT_REPO=http://git.lab.test:3000/...` and `ztp/siteconfig-okd-disconnected`).
   Labels `ztp-profile=okd-odh`, `ztp-network=okd-bond2-trunk`; 10 policies (LVMS upstream, ODH 2.35, NooBaa 6.0, NMState).
4. Disconnected: `airgap/mirror-okd.sh` (releases with `oc adm release mirror --keep-manifest-list`, catalog and
   `airgap/imageset-okd.yaml`), `SCOS_ISOS=... airgap/setup-images.sh`, OKD block of `config/local.env` of the hub
   host (`MIRROR_RESOURCES_DIR=/opt/airgap/cluster-resources/okd`, `MIRROR_AUTH_FILE=/opt/airgap/okd-auth.json`).
Checks: DSC `Ready` (Open Data Hub 2.35.0), `noobaa` `Ready`, an ObjectBucketClaim on `openshift-storage.noobaa.io`
bound. Known issues and fixes: README part 18 troubleshooting table (read it before debugging an OKD spoke).


### Disconnected lab: what not to do
The VMs have no Internet on purpose. A pull or signature error is a missing image or mirror setting to report
(README part 17 troubleshooting, deepdive `docs/14-disconnected.md`); never turn the boundary off, never point the
cluster back at quay.io or GitHub, never delete images of the mirror registry.
