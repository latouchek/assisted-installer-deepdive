# A spoke with its own GPU, the shared S3, models on GPUs (skill `ztp-lab`, procedures 2b, 9, 9b, 9c)

The hard rules of `SKILL.md` apply here: Git only through a branch and a pull request (never commit or push `main`),
no secret printed, ask before destroying, never claim a check you did not run. Paths are relative to `$ZTP_DIR`,
`KUBECONFIG` is the hub. Everything here was done for `spoke04` (README part 25): copy it (`scripts/new-spoke.sh`), do not redesign it.

```mermaid
flowchart TD
  Q[Ask first: may the disks and VMs of the host go? does it keep a display? which S3?] --> H[2b: host, once]
  H -->|reboot, status OK| S[spokes.md procedure 2, label ztp-profile=sno-rhoai-gpu]
  S -->|spoke-wait.sh 0| G{nvidia.com/gpu: 1 on the node, ClusterPolicy ready?}
  G -->|no| D[Pods of nvidia-gpu-operator: first one not Running] --> G
  G -->|yes| B[9: bucket on the shared S3] --> M[9b: model]
  M --> T[9c: who uses it, with which backup]
```

### 2b. Prepare a host with a GPU (README Step 88, `../docs/16-gpu-passthrough.md`)
1. Look before you touch: `virsh list --all`, `virsh vol-list default`, what uses the GPU (`nvidia-smi`, containers). Ask
   before removing any of it; keep the XML of a removed VM.
2. LAN bridge: `../terraform/network/lan-bridge-netplan.sh <nic>` (Ubuntu; it rolls back alone after 5 min, `--confirm` from a
   new SSH session) or `../terraform/network/lan-bridge.sh` (NetworkManager). `lab-net` = bridge on `br0`.
3. `config/local.env` of that host: `PCI_PASSTHROUGH` (the GPU **and** its audio function), `PCI_PASSTHROUGH_VM`; then
   `../scripts/host-pci-passthrough.sh setup`, reboot, `../scripts/host-pci-passthrough.sh status`: `vfio-pci`, full link, 0 PCIe error.
4. It must resolve `lab.test` (the BMC downloads the ISO from the hub), have the same `/etc/sushy/bmc-password` as the spokes
   host, and `htpasswd`; then `SUSHY_LISTEN_IP=<host> lab/setup-sushy.sh <vm>`. `scripts/spoke-preflight.py` checks these.
5. VM: `machine_type = "q35"`, `pci_passthrough`, memory = host minus ~10 GiB (VFIO pins it all), 200 GiB of system disk.
   Add the host to `scripts/lab-health.sh` (`check_gpu_host`). A reservation on the router is a change of the user's
   home network: only when asked.

Driver: OpenShift 5.0 (RHCOS 10) needs the override of `../docs/16-gpu-passthrough.md` (`nvcr.io/nvidia/driver`
`615.71.10`, set in `policies/source-crs/gpu/clusterpolicy.yaml`); OpenShift 4.22 (RHCOS 9.8) used the one pinned by
the operator.

### 9. The shared S3
`scripts/shared-s3.sh <cluster> <project>`: a bucket of its own on the NooBaa of spoke03, connection `s3-shared` in the project.
Never install ODF or MinIO on another cluster for this. spoke03 off = no S3 for anybody, and a model read from it cannot
restart. spoke03 installed again = new CA (`hub/openshift-ai.yaml`, `policies/source-crs/rhoai/datasciencecluster-gpu.yaml`)
(`scripts/build-next.sh` compares them; after the merge: `oc apply -f hub/openshift-ai.yaml`, `scripts/apply-policies.sh spoke04`)
and empty buckets: run `scripts/shared-s3.sh` and the copies again.

### 9b. A model on a GPU
`demos/spoke-gpu-model/run.sh <spoke>` (bucket, copy, runtime, InferenceService, test; ~12 min the first time). Another model:
change it in `demos/spoke-gpu-model/copy-to-s3.yaml` and `demos/spoke-gpu-model/inference.yaml`, at a pinned commit.

| GPU | Works | Room |
| --- | --- | --- |
| 8 GB (RTX 3070, hub) | Qwen3 4B w4a16, `--gpu-memory-utilization=0.95` | 16,384 tokens; ~119 tokens/s |
| 16 GB (RTX 5080, spoke04) | Qwen3 14B w4a16, `0.92` | weights 9.39 GiB, KV cache 2.59 GiB = 16,960 tokens; ~92 tokens/s |

It fits when weights + KV cache (layers x 2 x KV heads x head size x 2 bytes, per token of context) + ~1.5 GiB < GPU memory.
Tools need `--enable-auto-tool-choice --tool-call-parser=hermes`. Qwen3 14B thinks first: `chat_template_kwargs:
{"enable_thinking": false}` in the request when the answer must be fast (31 s against 2 s on one question).

### 9c. Which model for an application

```mermaid
flowchart TD
  A{Context of 16k tokens and tools needed?} -->|no| C[A small model on the CPU of spoke03]
  A -->|yes| B{Must it work when the hub is ill?}
  B -->|yes| P[First qwen3-14b on spoke04, backup qwen3-4b on the hub]
  B -->|no| O[Either: 4B faster, 14B more careful]
  P --> T[Ask both the same questions with known answers, decide on the results]
  O --> T
```

An application of its own project: connection Secret as in part 2 of `demos/hub-troubleshooter/run.sh` (URL, token by a pipe, CA).
The troubleshooter does this: `demos/hub-troubleshooter/run.sh spoke03` reads the URL, token and CA of `qwen3-14b` on
`LLM_SPOKE` (default spoke04; `LLM_SPOKE=none`: the hub only) into the Secret `llm-primary`. The next model is asked when the
first does not answer, never in the middle of an answer; the page names the model that answered. Compared on 2026-12-27 (9
questions): the 14B is not clearly better, it is **independent of the hub**; do not promise more. If the API of the hub is
down, no model helps: the tools read through it.
