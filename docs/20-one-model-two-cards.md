# One model on two different cards (llm-d)

`qwen3-14b` runs on the RTX 5080 (node1) and on the Radeon RX 6900 XT (node0) of hci-cluster. Users see one model: one address, their keys, their limits.
The scheduler of llm-d, part of OpenShift AI, chooses the card of each request. Done and measured on 2026-12-30.

```mermaid
flowchart LR
  U[User, key] --> G[Gateway of Models-as-a-Service<br/>key, limit]
  G --> S{Scheduler of llm-d}
  S -->|first choice| A[RTX 5080<br/>qwen3-14b<br/>image of Red Hat]
  S -->|the RTX has 8,000 tokens in progress more| B[Radeon RX 6900 XT<br/>qwen3-14b-amd<br/>our image, INT8 cache]
  T[Troubleshooter, chat on the guides] -->|directly: each card in turn| A & B
```

## What it brings, what it costs

| | RTX alone | Both cards |
| --- | --- | --- |
| 1 user | 91 tokens/s | the same: the RTX is the first choice |
| 24 users | 1,366 tokens/s, first token 0.47 s | 1,237 tokens/s, 0.19 s |
| 48 users | 1,653 tokens/s, 0.78 s | 1,759 tokens/s, 0.44 s |
| 64 users | 1,898 tokens/s, 0.87 s | 2,081 tokens/s, 0.71 s |
| 12 questions of about 3,500 tokens at once | half have their first token after 7.2 s | after 5.4 s |
| one card stops | no model | **240 requests of 240 answered** in 3 min without the RTX, about 0.9 s each; it needs 7.5 min to come back |

First token: the median. One run of 11 s for each line: a difference of less than about 10 % says nothing. The true gain is that a card may stop. Little more
speed: the Radeon is three to four times slower. The cost: `qwen3-4b` is stopped (one card holds one model); its keys are kept.

## Do it

```bash
ztp/hci/maas/two-cards.sh                  # which cards serve the model, requests answered by each
ztp/hci/maas/two-cards.sh --check          # 8 s: does the scheduler accept its settings? Nothing live is touched
ztp/hci/maas/two-cards.sh --apply          # qwen3-4b stops, the second copy starts, then the scheduler. 4 min
MODEL=qwen3-14b ztp/hci/maas/publish.sh hci-cluster --test
ztp/hci/maas/two-cards.sh --undo           # the second copy goes away, qwen3-4b comes back
```

Before: the image of the Radeon must be in the registry of the cluster, `gpu-models/vllm-rdna2:4569f24-r2` (`oc tag` from the project of the campaign).

## How it works

- **Two services, one group.** `qwen3-14b.second-card.yaml` is a second `LLMInferenceService`, with another image and another card. It has no route. Its pod
  carries the name of the first (`spec.labels`: `app.kubernetes.io/name: qwen3-14b`), so it enters the `InferencePool` of the first.
- **The same names of the model** on both (`--served-model-name`), otherwise one card answers 404.
- **The network rule** lets the scheduler read the load of each pod on port 8000. Without this line it would choose blind.

## The setting that matters: cards that are not equal

With its default settings the scheduler gave half of the requests to each card: **628 tokens/s for 24 users, less than half of the RTX alone.** Two causes:
it takes all cards as equal, and it counts only the questions not read yet, not the answers being written. Our settings, in `qwen3-14b.yaml`:

| Line | What it does |
| --- | --- |
| `prefix-cache-affinity-filter` | a conversation stays on the card that already holds its start |
| `context-length-aware` with the label `lab/slow-card` | a fixed advantage for the RTX, larger for a long question, which the Radeon reads slowly (11 s for 9,600 tokens) |
| `inflight-load-producer`, `addEstimatedOutputTokens: true` | counts the expected answers too |
| `token-load-scorer` | the more tokens in progress, the less a card is chosen |

A preference, never a ban: with one card left, it serves everything.

## When it goes wrong

| What you see | Cause | What to do |
| --- | --- | --- |
| Half of the requests on each card, answers slower | the scheduler does not run; the gateway goes on without it and **nothing says so** | `two-cards.sh` shows `scheduler: ready` without a 1; `oc -n gpu-models logs deploy/qwen3-14b-kserve-router-scheduler`; correct, `--check` |
| The scheduler refuses `RunningRequestsSize` | the documentation on GitHub is newer than the version of Red Hat | always `--check` before `--apply` |
| Half and half for a minute after a change | the former scheduler takes 60 s to stop | wait, then measure |
| A controller restarts, the API is slow for some seconds | seen once: the 10 GB of the model written on the disk of node0, which is also the disk of etcd (14 slow writes, exactly during the download) | it comes back alone; not seen at the first start. For good: another SSD for node0, or the model on a Ceph volume, not downloaded at each start |

## Checked, and not checked

Checked: keys, limits, refusals, tools, the way around the gateway closed, 100 requests with 32 at once, the chat on the guides, the RTX stopped under load,
the Radeon restarted under load.

The Radeon alone with its INT8 cache, 24 users for 30 minutes: 5,640 answers, 0 errors, 375 tokens/s, first token 1.8 s (median), no restart, no fault of the
card in the kernel log.

Not checked: node0 or node1 switched off for real, more than 64 users, the troubleshooter on the second card. The troubleshooter and the chat do not pass by
the scheduler: one of their questions of two goes to the Radeon.
