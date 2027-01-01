# Plan: `hci-cluster`, one OpenShift cluster on the three hosts, without ZTP

**Status: plan of 2026-12-28, measured on the hosts. Built and tested the same day (results below), then wiped to be built again by Hermes (`docs/17-hermes.md`).** What comes next, at any time: `scripts/hci-next.sh`. Goal: a compact cluster (3 control-plane nodes that also run the
applications), one node VM per host, with the features that the hub and the spokes give today. No ZTP, no ACM.

## In short

```mermaid
flowchart LR
  P[1 Prepare: scripts, manifests, skill<br/>the lab of today still runs] --> G{One yes<br/>of the user}
  G --> S[2 Wipe the three clusters<br/>VMs and disks] --> V[3 Three VMs, DNS] --> I[4 Installation, ODF] --> A[5 Argo CD: operators, login]
  A --> M[6 GPUs, models] --> W[7 OpenShift AI, workspaces, applications] --> T[8 Tests, one host stopped] --> K{0 KO?}
  K -->|yes| E[Report]
  K -->|no, no way forward| B[Back: the former lab built again from Git, build-next.sh]
```

**Approved by the user on 2026-12-28, with the wipe of the three VMs and of their disks**, just before the construction (step 2), not earlier. No way back but
a new construction from Git (`ztp/scripts/build-next.sh`, about 5 hours). What is only on these disks is lost: files of the workspaces, buckets of the S3.

## The cluster

| | node 0, .80 | node 1, .82 | node 2, .83 |
| --- | --- | --- | --- |
| Host | 16 threads, 93 GiB | 24 threads, 60 GiB | 32 threads, 123 GiB |
| VM | 14 vCPU, 72 GiB | 20 vCPU, 50 GiB | 28 vCPU, 96 GiB |
| Left to the host | 21 GiB (registry, Assisted Installer) | 10 GiB | 27 GiB (Hermes, Claude) |
| GPU | RTX 3070, 8 GB: `qwen3-4b` | RTX 5080, 16 GB: `qwen3-14b` | none: workbenches, pipelines, databases |
| Card found by itself | `lab-hosts.py`, `hub-gpu.sh`: NVIDIA or AMD | same | the Radeon and the NPU of the processor stay with the host |
| Disks of the VM (thin) | 200 + 250 GiB | 200 + 250 GiB | 200 + 250 GiB |
| Free on the host | 589 GiB | 661 GiB | 670 GiB |
| LAN | 2.5 Gb/s | 2.5 Gb/s | 10 Gb/s |
| Write with `fdatasync`, p99 | 1.9 ms | 3.0 ms | **19 ms**, with spoke03 running |

218 GiB for the cluster. The three clusters of today use 113 GiB and request 126 GiB, control planes and three OpenShift AI included.
OpenShift: the latest 5.0 (5.0.6 today). Usable Ceph storage: 250 GiB (three copies).

| Name | Address | MAC of the VM | On the router |
| --- | --- | --- | --- |
| `api`, `api-int` | 192.168.8.60 | none (virtual address) | name |
| `*.apps` | 192.168.8.61 | none (virtual address) | name |
| `hci-cluster-node0` (.80) | 192.168.8.62 | `ba:bb:cc:11:62:20` | reservation, name |
| `hci-cluster-node1` (.82) | 192.168.8.63 | `ba:bb:cc:11:63:20` | reservation, name |
| `hci-cluster-node2` (.83) | 192.168.8.64 | `ba:bb:cc:11:64:20` | reservation, name |

Not to be confused with `hci01`, the three-node spoke of ZTP on one host.

## The features: what replaces ZTP

| Today | On `hci-cluster` |
| --- | --- |
| SiteConfig, metal3, hub | Assisted Installer on .80, always the latest (rule below), and its API |
| Policies of ACM, TALM | Argo CD **in the cluster** (`ztp/hci`): the same `ztp/policies/source-crs`, in sync waves, followed on `main`; storage and registry by `scripts/day2.sh`, GPU operators by `scripts/hub-gpu.sh` |
| Hub templates (login, CA) | The login by a script; the CA is not needed any more: S3 is in the cluster |
| LVM Storage, NooBaa on spoke03 | ODF: Ceph on the three nodes (block, file, S3) |
| Three OpenShift AI | One, on day 2: the Assisted Installer refuses it without 2 workers |
| Models on the hub and on spoke04, relay | Both in the cluster, each on its card by the label `nvidia.com/gpu.product`; no relay |
| Workspaces, users, RAG, model serving, `lab-admin` | The same manifests; the RAG with a layer of its own, `ztp/hci/rag` |
| Troubleshooter of the hub and spokes | To adapt: one cluster, no ACM |
| Several clusters, ZTP | Lost by choice |

## Step by step

| Step | What | Proof before the next one | Time |
| --- | --- | --- | --- |
| 1 | Write `config/hci-cluster.env`, the three `.tfvars`, `scripts/hci-vms.sh`, `scripts/hci-day2.sh`, `scripts/hci-next.sh`, the folder of Argo CD, the skill. The manifests are tried on the clusters of today (server dry run) | `check-skills.sh` 0 KO, dry run accepted, pull request merged | preparation, the lab runs |
| 2 | Wipe spoke03, spoke04, sno-hub, in this order: VMs, disks, automatic start | no VM, no disk of theirs in the pools, memory free; `fdatasync` of .83 again: p99 under 10 ms | 10 min |
| 3 | `ai-pod.sh up` (latest), cluster and ISO, names in dnsmasq of .80 and .83, three VMs with their GPU | 3 hosts `known`, no failed validation | 15 min |
| 4 | Installation with ODF | 3 nodes Ready, operators Available, Ceph `HEALTH_OK` | 50 min measured: 24 of installation, 15 of Ceph, 10 of checks |
| 5 | Argo CD, then registry, NFD, GPU Operator, OpenShift AI; `lab-admin` | every Application Synced and Healthy, `admin` logs in | 12 min measured, with the GPU operators at the same time |
| 6 | Models on their card, from the S3 of the cluster | both answer, `nvidia.com/gpu` 1 on nodes 0 and 1 | 14 min measured |
| 7 | Workspaces and logins, RAG, model serving, troubleshooter | one real question to each application | 30 min; RAG 12 min and model serving 5 min measured |
| 8 | Stop node 1, then node 0, one at a time | API and S3 answer, Ceph comes back to `HEALTH_OK` | 40 min |

About 4 to 5 hours from step 2. The times come from the compact cluster of `docs/08-compact-odf-ai.md` (92 min on one host) and from the rebuild of
2026-12-28; the times "measured" are those of the build of the same day (OpenShift 5.0.6). Step 8: `scripts/hci-stop-test.sh <0|1|2>`.

### The troubleshooter without ACM

`scripts/hci-day2.sh troubleshooter` installs the application of `ztp/demos/hub-troubleshooter` in single-cluster mode (`run-single.sh`, `single/`): it runs on
the cluster that it reads, asks `qwen3-14b` first and `qwen3-4b` when the first one does not answer. Differences with the hub: no ACM and no fleet; `storage_status` (Ceph, S3,
volumes) and `node_stop_check` (may a node be stopped, what stops with it: decided by code); the figures of each card kept apart. Page:
`https://hub-troubleshooter-hub-troubleshooter.apps.hci-cluster.lab.test`, for administrators. From a shell: `KUBE_DIR=/opt/assisted-installer-deepdive/kube ztp/demos/hub-troubleshooter/ask.sh hci-cluster "question"`.

It answers from more than the health of the cluster: `token_usage` (tokens of the conversation, of the user, of each model), `resource_usage` (CPU and memory used and reserved, by node and
by pod), `alerts`, `metrics_query` (any PromQL), `resource` (any kind of a list, read only). Never a Secret nor a ConfigMap: its account has no right on them.

It also **deploys applications**, in the project `troubleshooter-apps` and nowhere else: "Deploy nginx, name it hello-web", "scale hello-web to 3", "delete hello-web".

```mermaid
flowchart LR
  Q[Request in the chat] --> M[The model calls propose_app] --> K{The code checks:<br/>name, image, port, quota}
  K -->|refused| M
  K -->|right| P[Card: image, size, address, effect] --> H{A person approves?}
  H -->|no| N[Nothing changes]
  H -->|yes| W[Written with the account of the actions] --> V{Admission policy of the API}
  V -->|refused| R[What was created is removed]
  V -->|accepted| T[Pods ready, address opened: done and verified]
```

| Limit | Value | Where |
| --- | --- | --- |
| Images | seven ready to use (nginx, httpd, hello, podinfo, redis, postgresql, grafana), or any full image with its port, 1024 or higher | `CATALOG` in `app/app.py` |
| Size of the project | 2 CPU, 4 GiB, 40 GiB of disk, 15 pods, no GPU | `single/apps-project.yaml` |
| Rights of the pods | no root, no account, no access to the cluster or to the local network; Internet open | same file |
| Rights of the application | create, scale and delete what carries its label; it cannot read a Secret | `single/apps-access.yaml` |
| Passwords | never in the chat: `NAME=generate`, kept in the Secret of the application | `oc -n troubleshooter-apps extract secret/<name> --to=-` |

An address is open to the whole local network, without login unless the application has its own. Deleting an application with a disk deletes its data: the card says so. After a change:
`test_actions.py` (offline), then `test-apps.sh` (its own applications `selftest-*`, then six refusals). Without any action: `run-single.sh hci-cluster --read-only`.

Its limit: it runs on the cluster it diagnoses. API down or both models down: use `oc` and the skill. History of the models beyond one hour needs the monitoring of user
projects, which is not enabled here.

### RAG and model serving

`scripts/hci-day2.sh rag`, then `scripts/hci-day2.sh serving`: one after the other, the script refuses two stages at once. Each one ends with real questions, and `hci-next.sh`
says `done` only when they were answered (annotation `lab/tested` of the project).

```mermaid
graph LR
  U[Browser] --> C[rag-chat] --> O[OGX: file_search] --> D[(pgvector)]
  C -->|engine by hand| D
  O --> E[embeddings, on CPU]
  C --> E
  O --> R[llm-relay]
  C --> R -->|https, token| T[Route of the model] --> Q[qwen3-14b, gpu-models]
```

**RAG** (`ztp/hci/rag`, on top of `ztp/workloads/rag-demo`): `https://rag-chat-rag-demo.apps.hci-cluster.lab.test`, no login. The answers come from the largest model Ready in
`gpu-models`, found by the script: no server outside, no closed hours. It passes by the Route because the NetworkPolicy of OpenShift AI blocks the Service from another project. The
reasoning of Qwen3 is off (`/no_think`): it would use up the tokens of the answer. Left out: the legal knowledge base (an hour of indexing, 2 CPU and 4 GiB more). The model stops with its
card: no answers while that node is stopped. It indexes the guides of `main` on GitHub: run `ztp/scripts/rag-ingest.sh hci-cluster rag-ingest` and `rag-ingest-ogx` after a merge.

**Model serving** (`ztp/demos/model-serving`): a model of Hugging Face, checked, copied, made into an image, served from three sources on CPU.

| Measured on 2026-12-28 | Result |
| --- | --- |
| RAG, same question to both engines | 2.4 s (OGX) and 0.9 s (by hand), right answer, with its source |
| SmolLM2 360M from Hugging Face, bucket, image | Ready in 104, 94, 80 s; the same answer from the three, 1.2 to 1.5 s, 26 to 33 tokens/s |

Not tested on this cluster: the Playground of the dashboard, the notebook of the workbench, documents added by hand. Three deployments kept fill node 0 (91 to 97% of its CPU
requested): the stage `serving` deletes them once they have answered; `FREE=no` keeps them.

### Models-as-a-Service (optional)

`scripts/hci-day2.sh maas` installs the AI gateway of OpenShift AI 3.6 (`ztp/hci/maas`): the models behind one address, personal keys, a limit of tokens for each user. 5 min, about
3 CPU and 5 GiB reserved on the three nodes. It is not in the stages of `hci-next.sh`, and it does not touch the models of `gpu-models`. Built and tested on 2026-12-29 with OpenShift 5.0.6,
OpenShift AI 3.6.0 and Connectivity Link 1.5.3; OpenShift 5 is in no text of Red Hat for this feature.

![The way of a request](images/maas-request.svg)

```mermaid
flowchart LR
  I[hci-day2.sh maas] --> C{run.sh --check: 0 KO?}
  C -->|no| F[Read the KO line, find the cause, run the same command again: twice at most] --> C
  C -->|yes| T{run.sh --test passes?}
  T -->|yes| E([Finished])
  T -->|no| F
  F -->|3rd failure| S[Stop: tell the user, propose run.sh --remove]
```

| To | Command |
| --- | --- |
| know if it works | `ztp/hci/maas/run.sh hci-cluster --check` (read only) |
| test keys, limits and refusals | `ztp/hci/maas/run.sh hci-cluster --test` (1 min, simulated model, removed at the end; `KEEP=yes` keeps it) |
| remove all of it, the keys included | ask, then `ztp/hci/maas/run.sh hci-cluster --remove` (1 min). It refuses while a model is published |

| Choice | Why |
| --- | --- |
| Address: `.65` of the network of the cluster, `MAAS_IP` to change it | the gateway needs a `LoadBalancer` service; MetalLB gives this one address to `openshift-ingress` only, else a service of ODF takes it. Reserved on the router as `maas-gateway.hci-cluster.lab.test` |
| Name `maas.apps.hci-cluster.lab.test`, by a Route | the wildcard of the cluster already leads there: no change of DNS |
| Gateway first, Connectivity Link after | in the other order nothing is enforced: **a request without a key is answered**. The script checks `Enforced=True`, then tests it |
| Argo CD ignores `aigateway` of the DataScienceCluster | Git says `Removed`; Argo CD would switch it off again |
| Removal in two steps: MaaS, then the gateway | both at once stops the controller before its cleaning, and its tenant stays for ever |
| No Leader Worker Set | only for a model spread over several nodes |

#### The network, entrance by entrance

![Network flows](images/maas-network.svg)

| Address | Who answers | Used for |
| --- | --- | --- |
| 192.168.8.60:6443 | the API servers (keepalived) | `oc`, administration |
| 192.168.8.61:443 | the OpenShift router (keepalived), names `*.apps` | every web page, S3, and `maas.apps…`: the router passes it to the gateway without decrypting it |
| 192.168.8.65:443 | the gateway of Models-as-a-Service (MetalLB, layer 2) | a second way in, which does not need the router |

The troubleshooter and the chat on the guides ask the models directly, inside the cluster. Traffic between two nodes crosses the home network in a Geneve tunnel; IPsec is off, so only what the
applications encrypt themselves (HTTPS to the models) is encrypted.

#### The models, published

`ztp/hci/maas/publish.sh` publishes one model: `qwen3-4b` by default, `MODEL=qwen3-14b` for the one of the RTX 5080. A model must be an `LLMInferenceService`, so its `InferenceService` is replaced (one card, one
model): 2 min without `qwen3-4b`, about 7 min without `qwen3-14b`. vLLM behind Models-as-a-Service is a Technology Preview.

| | `qwen3-14b` | `qwen3-4b` |
| --- | --- | --- |
| Card | RTX 5080, node 1 | RTX 3070, node 0 |
| Files | the bucket of the cluster (`s3://`), read with the ServiceAccount `models-s3` | Hugging Face, at each start |
| Limits, per user | small 2,000 tokens a minute (its reasoning counts), large 50,000 | small 1,000, large 50,000 |
| Secret of the test keys (`--keys`), in `maas-clients` | `maas-keys-qwen3-14b` | `maas-keys` |
| Asked directly by | the troubleshooter first, the chat on the guides | the troubleshooter as a backup |

![Where the models run](images/maas-nodes.svg)

![The objects that publish a model](images/maas-objects.svg)

```mermaid
flowchart LR
  A[run.sh --check: 0 KO] --> B[The former model stops] --> C{New format loaded<br/>and published, 15 min at most?}
  C -->|yes| D[The troubleshooter and the chat take the new address] --> E{Test: answer, tool call, 401, 403,<br/>limits, way around closed?}
  C -->|no| F[The former model comes back by itself] --> S[Stop: read the log of the pod]
  E -->|yes| G([Finished])
  E -->|no| H[Read the KO line, correct, publish.sh again: twice at most] --> E
  H -->|3rd failure| U[publish.sh --undo, tell the user]
```

| To | Command |
| --- | --- |
| publish, or apply a change of the file of the model (limits, users) | `ztp/hci/maas/publish.sh hci-cluster` |
| test, 100 requests with 32 at once included | `ztp/hci/maas/publish.sh hci-cluster --test` (1 min) |
| make two keys of 30 days, small and large | `ztp/hci/maas/publish.sh hci-cluster --keys` |
| go back to the former format | `ztp/hci/maas/publish.sh hci-cluster --undo` (3 min). It deletes the subscriptions: every key of this model is lost for ever, and each user makes a new one after the next publication. |

![Measured limits](images/maas-limits.svg)

| Fact, checked on 2026-12-29 | Consequence |
| --- | --- |
| KServe makes a NetworkPolicy open to every pod for each `LLMInferenceService`, and the model asks for no key | a pod got an answer without a key. An `AdminNetworkPolicy` closes this way: only the gateway, the monitoring, the troubleshooter and the chat pass. **Each new published model needs its own** |
| The limit is counted for the user and the subscription, not for the key | a second key does not give more tokens |
| With `--enable-force-include-usage`, vLLM puts a running total in each piece of a streamed answer and the gateway keeps the first one: the question alone was counted (44 tokens of 164) | never this option: the gateway asks for one total at the end by itself (`stream_usage_inject`). Corrected on 2026-12-30: 20,677 tokens counted of 20,677, both cards; `publish.sh --test` checks it. **Still not counted when streamed**: `/v1/messages`, `/v1/responses`, `/v1/completions`, a client that hangs up; a client that sends `continuous_usage_stats: true` pays its question only |
| `LLMInferenceService` and the MaaS condition say `Ready` for a moment before the pod exists | the scripts wait for the pod, then for a real answer |
| The troubleshooter and the chat on the guides ask the models directly | no key that expires, and an answer when the gateway is broken |
| The vLLM of the new format takes more memory at start: "OOM on device" appears in its log while it measures | not a failure: wait for `CUDA graphs`, then for the pod to be ready |
| The disks of the three nodes receive 5 to 7 MB/s without rest, 20 on btrfs (2026-12-31); `maas/run.sh --check`: KO "one pull secret per account" | KServe copies the account of the model for its scheduler, with the name of its pull secret: two accounts claim one Secret, OpenShift changes its owner 70 times per second | `spec.router.scheduler.template.serviceAccountName`, an account of its own (`ztp/hci/maas/qwen3-14b.yaml`). The former account, `<model>-epp-sa`, keeps the reference: remove its annotation and its two references to that Secret while the Secret belongs to the account of the model, again until it gets its own |
| `scripts/hci-day2.sh models` leaves a published model as it is | the former one would ask for the same card |
| OpenShift AI lets 8 requests at a time through its gateway; the next ones get HTTP 500 (`overflow` in the log of the gateway) | with 16 at once, 318 of 400 failed. `run.sh` sets 64 on `MaasTenantConfig/default-tenant` (annotations `experimental-extproc-…`, 1 MiB per request at most) and restarts `ai-gateway-controller`, which does not see an annotation by itself: 800 of 800 answered, up to 64 at once. The name says experimental: `--check` shows it if an update removes it |
| Connectivity Link gives 200 ms to the check of a key, then HTTP 500; 100 ms to the count of tokens, then the request passes uncounted | seen once in about 300 requests. `run.sh` sets 2 s and 1 s in the subscription of its operator (`AUTH_SERVICE_TIMEOUT`, `RATELIMIT_…_TIMEOUT`) |
| OpenShift AI runs one copy of the payload processing (two services, Praxis) and of `maas-api`; without the first, the gateway refuses every request | `run.sh` asks for two copies (`MaasTenantConfig/default-tenant`: `maasApi`, `payloadPreProcessing`, `payloadProcessing`, field `replicas`). 2026-12-30: placed on two nodes; one copy of each stopped in turn, 225 requests of 225 answered, 199 key checks of 199. Not tested: a node lost for real. Still one copy: PostgreSQL, Authorino, Limitador, the scheduler of llm-d |
| A token limit does not stop a burst: Limitador adds the tokens of a request when its answer ends | Known limit, nothing changed. Measured 2026-12-30 on the subscription of 2,000 per minute, 320 tokens per request: one after the other, 7 pass (2,240 tokens) then 429 until 60 s after the first; 12 at the same time all pass (3,840). The 429 has no `Retry-After` |
| Speed for one user: 124 tokens/s (`qwen3-4b`), 90 (`qwen3-14b`), as before | the gateway costs nothing visible |

A revoked key still works for about a minute. A user makes their own keys, in the dashboard or by the API; nobody can make one for them. By the API, write the end of a key `"expiresIn":"30d"`: the
`expiresInDays` of the guide of Red Hat is ignored without an error, and the key lasts 90 days. Model name in a request: `publishers/gpu-models/models/<model>`; the short one returns 404.

### S3 on the filer instead of the cluster: tried on 2026-12-28, not adopted

`metal-filer-music` (192.168.8.81, TrueNAS 27.0.1) has an S3 service in early access, port 9000. Tried with a temporary account, bucket and key, deleted since (`scripts/s3-compat-test.py`):

| | Filer | S3 of the cluster (NooBaa on Ceph) |
| --- | --- | --- |
| 1 GB written, read | 377, 904 MB/s | 119, 232 MB/s |
| 1200 small objects written, read | 2.3, 1.4 s | 6.7, 3.7 s |
| Model loaded by KServe, artifacts of a pipeline | both work, 0.73 GB in 2.8 s | both work |
| Refused | lifecycle rules, CORS; names such as `dir/`, `x//y`, `x` with `x/y`, a part over 255 characters | nothing |
| A node or the machine stops | no S3 at all | goes on without one node |

None of the 118 objects stored that day has a refused name. The S3 of the cluster reserved 5 CPU and 12.4 GiB
and used 0.12 CPU: its requests were lowered instead (below). To adopt the filer: replace the ObjectBucketClaims
(a bucket and its key per project, made by a script), copy 11 GB, start the service at boot, TLS, then switch NooBaa and RGW off. Not tried: OGX files on the filer, TLS, that switch.

### Smaller requests for the S3 of the cluster

`DAY2_S3_SMALL=yes` (`config/hci-cluster.env`, applied by `scripts/day2.sh`), from the peaks of the first six hours, load tests included; the limits stay, so a service can still use more.
Applied on 2026-12-28 to the running cluster, one service at a time, with an object written and read every 2 s:

| Service | CPU requested | Memory requested | Longest time without S3 |
| --- | --- | --- | --- |
| Databases (2) | 1 -> 0.2 each | 2 -> 1 GiB each | 17 s |
| Core (2) | 0.5 -> 0.2 each | 1 GiB, kept: it uses 0.97 | 17 s |
| Endpoint | 0.5 -> 0.2 | 1 GiB, kept: it peaks at 1.8 | 3 s |
| RGW | 1 -> 0.25 | 4 -> 1 GiB | 41 s |

Total: 5.0 -> 1.7 CPU, 12.3 -> 7.3 GiB. `day2.sh` changes the four at once: S3 may be away longer than here on a cluster in use. Back: `DAY2_S3_SMALL=no` does not undo it, remove the four entries
of `spec.resources` in the StorageCluster.

### Step 8: results of 2026-12-28

| Node stopped | Measured | Not measured |
| --- | --- | --- |
| node 1 (.82), clean stop, about 4 min off | API, console, S3, `qwen3-4b`: 6 s of silence at most. Ready again about 50 s after its start, `HEALTH_OK` in 70 s, `qwen3-14b` in 530 s | writes to Ceph: the probe of the script wrote nothing (corrected since) |
| node 0 (.80), clean stop (114 s), 4 min off | API 6 s of silence at most, console, S3 and `qwen3-14b` 4 s, writes to Ceph 17 s. Ready again about 45 s after its start, `HEALTH_OK` in 100 s, `qwen3-4b` in 277 s | - |

With .80 off the network for that change, API, console, S3 and `qwen3-14b` answered and the 4 workspaces ran (read at 11:05, not measured from the start).

### The whole cluster off, then on

```bash
scripts/detached.sh /var/log/hci-power.log $PWD/scripts/hci-power.sh down     # 6 min on 2026-12-29
scripts/detached.sh /var/log/hci-power.log $PWD/scripts/hci-power.sh up       # about 15 to 30 min
scripts/detached.sh --status /var/log/hci-power.log                           # where it is
```

- **`down`**: a backup of etcd on node 0, no new pod, the volumes of Ceph freed while Ceph still answers, then the 3 VMs stop together. The hosts stay on.
- **`up`**: the 3 VMs, the certificates of the nodes, Ceph, OpenShift AI, the models. The certificate of a node lives 24 h after an installation, then 30 days: if it expired while the cluster was off, the node waits for an approval, and `up` gives it.

**The three hosts off as well** (ask first; done on 2026-12-30). Only after the `EXIT=0` of `down`, and .83 last: the scripts and the credentials are on it.

```bash
for h in 80 82; do ssh root@192.168.8.$h systemctl poweroff; done
systemctl poweroff      # on .83
```

Back: switch on the three hosts, .83 included. Their VM starts with them, but the nodes still refuse pods: run `hci-power.sh up` on .83 once the three answer, always.

## What the yes covers

Given on 2026-12-28, until the end:

1. wipe the VMs `spoke03`, `spoke04` and `sno-hub` with their disks, and take away their automatic start (libvirt, `gpu-vm-start`);
2. make `gpu-vm-start` of .80 and .82 start the new node instead;
3. add the names of `hci-cluster` to dnsmasq on .80 and .83;
4. create the three VMs and the cluster;
5. at step 8, stop one node at a time.

Points 1 and 5 are used up. A new build needs a new yes from the user: the message that asks for it says what is agreed.

Not in it, asked when the time comes: deleting anything else (other VMs, registry, images), any change of the router, a reboot of a host. During the work, the applications of today do not answer.

## Risks

| Risk | What we do |
| --- | --- |
| **Memory of .82**: control plane, Ceph and the 14B model on 50 GiB (spoke04 uses 31 GiB today, without Ceph) | ODF profile `lean`, nothing else heavy on this node. Too short: the 14B model gets a smaller context, or Ceph less memory |
| **etcd on .83**: 19 ms at p99, 10 ms at most is wanted. Two causes possible: spoke03 writes on the same disk, btrfs | Measured again at step 2, alone. Still over 10 ms: the disk of node 2 goes elsewhere before anything is installed |
| **OpenShift 5.0 with ODF by the Assisted Installer, three nodes**: proven here on 4.21 only | The Assisted Installer of today says "supported" for ODF, Local Storage and the NVIDIA GPU on 5.0 bare metal, and the packages are in the 5.0 catalog (ODF 5.0.4). If the Assisted Installer refuses, ODF on day 2, as `ztp/policies/hci-ai.yaml` does |
| **An AMD card replaces the RTX 3070**: done on 2026-12-29, RX 6900 XT; AMD lists neither OpenShift 5.0 nor this card as supported | Found and installed by the scripts in 2 min 24 s. vLLM of Red Hat does not run on it, our own image does (110 tokens/s with qwen3-4b). Procedure: [19](19-card-swap.md) |
| **One host stops**: the cluster goes on, its GPU model does not | The applications already try the other model |
| **2.5 Gb/s**, and Ceph writes three copies | Enough for models and notebooks; no large copy during a demonstration |
| **Large writes slow etcd on node 0** (measured 2026-12-28): an image of 5 GB pulled while something else downloads takes the p99 of its writes from 0.01 s to 0.5 to 1.4 s for about 90 s; controllers lose their lease and restart, a webhook answers 500. Cause: the SSD of .80 that holds the VM (Kingston NV3) is 100% busy at about 190 MB/s and its flushes go from 0.3 to 24 ms; the other SSD of the volume group is idle. Not the network, not the other nodes | `cache=none` on the disks of the VM (`terraform/hci`): 1422 ms before, 815 and 487 ms after, on one and two runs: softer, **not cured**. One stage at a time (`hci-day2.sh` refuses two). The cure is the disk: the VM of node 0 on another SSD. Compare with `scripts/hci-etcd-disk-test.sh 0` |
| **.80 is the busiest**: registry, Assisted Installer, node 0, disk 79% full | A check at 90%; the data of Ceph stays under 250 GiB |

## The NPU of .83 (Strix Halo)

Not in the cluster. AMD: "Due to hardware constraint, the NPU device can't be passed through to a VM" (`amd/xdna-driver`, issue 178), and the node is a VM. RHCOS
10.2 has no `amdxdna` driver either (looked for on spoke03), and no Kubernetes plugin for it was found. What can work: a model server on the **host** .83 (its
driver is loaded, `/dev/accel/accel0`), for example Lemonade with FastFlowLM, called by the cluster as an external model. Small models only; not tried.

## The Assisted Installer is always the latest

Rule of the user, 2026-12-28: before each installation, the service runs its latest images, and only the latest release of **4.22 and later** and of
**5.x** is offered and downloaded.

```mermaid
flowchart TD
  U[scripts/ai-pod.sh up] --> L[Reads mirror.openshift.com: latest 4.22+ and 5.x] --> E{A pod exists?}
  E -->|no| D[Downloads the images] --> N[New pod, ISO of these releases only]
  E -->|yes| C{Behind? images or releases}
  C -->|no| OK[Up to date]
  C -->|yes| B{A cluster not installed yet in it?}
  B -->|yes| K[Kept, WARN: again when it is finished]
  B -->|no| P[Downloads the images FIRST] -->|all there| N
  P -->|failed| S[The former pod stays, WARN]
  N --> F[preflight.sh: KO if behind]
```
