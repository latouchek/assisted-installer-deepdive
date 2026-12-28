# Run the lab with Hermes

[Hermes](https://hermes-agent.nousresearch.com) is an AI agent for the terminal. With the skills of this repository and a model on your
own GPU, it builds, checks and repairs the lab, and you keep the decisions. This guide goes from the installation to a complete
rebuild of the lab. It was written while Hermes 1.0.0 rebuilt the lab (2026-12-27 and 28) with Gemma 4 31B, 64K tokens of context.

## In five minutes

```bash
cd /opt/assisted-installer-deepdive
scripts/hermes-lab.sh check                # 0 KO, else: scripts/hermes-lab.sh setup
hermes -s ztp-lab                          # a conversation; -s assisted-installer-lab for a cluster without ZTP
```

| You want | Say, word for word |
| --- | --- |
| The state of the lab | "Run ztp/scripts/lab-health.sh. For each KO and WARN: its cause, its fix, alone or ask." |
| A repair | "Bring lab-health.sh to 0 KO. Do each fix marked [alone], ask me once for the others." |
| A new spoke, or the whole lab | "Read what this task will need, then give me one plan with everything you must ask. After my yes, go on until COMPLETE." |
| A user | "Create the workspace of dave on spoke03, with the login. Stop before the push." |
| To understand | "Explain the graph of the skill for this step. Run nothing." |

It works for a long time alone? `scripts/hermes-lab.sh auto` (step 4). You watch: `http://<host>:9120`, **Chats**. You check at the end:
`ztp/scripts/build-next.sh` says COMPLETE and `ztp/scripts/lab-health.sh` 0 KO. You decide: deletions, reboots, network, updates of OpenShift, push and merge.

## How it works

```mermaid
flowchart LR
  Y([You]) -->|a message| H[Hermes]
  H <-->|reasoning| M[(Model on your GPU)]
  A[AGENTS.md<br/>rules, always loaded] --> H
  S[skills/<br/>graphs, tables, loops] --> H
  H -->|command| D{Block list}
  D -->|push, merge, wipe| X[Refused: you do it]
  D -->|the rest| P[Scripts of the repository] --> L[Hosts, VMs, clusters]
  P -->|OK, KO, NEXT| H
  H -->|WAITING, QUESTION, COMPLETE| Y
```

| Piece | Its job |
| --- | --- |
| The model | Reads, chooses, explains. It knows nothing of the lab, and forgets when its context is full |
| `AGENTS.md` | The rules that always apply. Hermes loads it alone when it starts in the repository |
| The skills | Which path (graph), which script (table), when to repeat and when to stop (loops) |
| The scripts | The real work and the real checks. `ztp/scripts/build-next.sh` reads the lab and names the next step: the memory of the model is never the reference |
| The block list | What Hermes cannot run, whatever the model decides. **A rule written in a skill is a request, the block list is a lock** |

The four skills: `hci-cluster` (three nodes on three hosts), `assisted-installer-lab` (the hub), `ztp-lab` (spokes, OpenShift AI, the whole lab), `local-registry` (images,
offline). Hermes loads the short `SKILL.md`, then one file of `references/` for its task: that is what makes a 64K model enough.

## Step 1. Hermes and its model

Install Hermes on the host that controls the spokes, as root, from its own documentation. It must reach the other hosts by SSH with a key.

The model needs an OpenAI-compatible server (vLLM here), **tool calls** (`--enable-auto-tool-choice` and the parser of the model) and
**64K tokens of context at least**. In `~/.hermes/config.yaml`:

```yaml
model:
  default: gemma-4-31b                    # the name that <server>/v1/models gives
  provider: my-gpu
  base_url: http://<server>:8090/v1
  context_length: 65536                   # the real limit of the server (max_model_len), never more
providers:
  my-gpu:
    base_url: http://<server>:8090/v1
    model: gemma-4-31b
```

`hermes model` asks for these values and for the key: never put the key in the repository.

## Step 2. The skills and the block list

```bash
scripts/hermes-lab.sh setup      # links the skills, adds the block list; keeps a copy of config.yaml
scripts/hermes-lab.sh check      # 0 KO
```

The skills are links to your clone: a `git pull` updates them. The change of the block list applies at once.

**Do not skip the block list.** Without it, `hermes approvals test` answers "allow" for `git push origin main`, `gh pr merge`,
`scripts/wipe-lab.sh -y` and `terraform destroy`: Hermes knows the dangers of Linux, not those of this lab. To allow one of
them for a task, run it yourself, or remove its line of `approvals.deny` and run `setup` again after. The list stops a mistake, not a determined
program: a script written by the agent can still do what it wants.

## Step 3. A first conversation, without risk

```bash
cd /opt/assisted-installer-deepdive      # so that AGENTS.md is loaded
hermes -s ztp-lab
```

- "Run the health check of the lab and explain each KO."
- "What is the next step of the construction? Do not do it."
- "Is every image of the 5.0 spokes in the local registry?"

Look at the commands it runs: they must be scripts of the repository. If it writes long commands of its own, ask: "which script of the table does this?"

## Step 4. A long task: one turn at a time

A rebuild takes hours, with waits of an hour. One long conversation fills the context, and the agent forgets its rules. Work in turns:

```mermaid
flowchart TD
  W[Write the task: goal, end, limits] --> T[hermes-lab.sh turn task.md] --> E{Last line of the answer}
  E -->|QUESTION| Q[You decide] --> N
  E -->|WAITING: log| L[Wait for the end of the step] --> N
  E -->|nothing clear| B[Run build-next.sh yourself] --> N
  N[Next message: 'run build-next.sh, do its NEXT'] --> C{Same NEXT for the 3rd time?}
  C -->|no| T2[hermes-lab.sh turn next.md session] --> E
  C -->|yes| S[Stop: read the log, correct the cause]
  E -->|COMPLETE| V[Check it yourself: build-next.sh, lab-health.sh]
```

```bash
scripts/hermes-lab.sh turn task.md               # prints the session and the file of the answer
scripts/hermes-lab.sh turn next.md <session>     # goes on with the same session
scripts/hermes-lab.sh auto next.md <session> 4   # follows the graph alone: waits for the log, sends "go on", 4 turns at most
```

`auto` stops on a question, on COMPLETE, on a failed step, or when no log is named. Check the lab when it stops, before you start it again.

### Watch it work

```bash
hermes webapp password --username admin          # once; you type the password
hermes webapp --host 0.0.0.0 --no-open           # http://<host>:9120, in a home network only
tail -f /root/agent-chat/hermes/turns/<n>.txt    # the same, in a terminal
```

The conversation is in **Chats**. Give it a name: `hermes sessions rename <session> "Rebuild of the lab"`. Nothing moves there while
Hermes waits: follow the log of the step. Do not write in the conversation during a turn, and do not restart the gateway of Hermes: it stops the turn.

A task that works says the goal, the exact end, what is already agreed, what needs a question, and how to answer:

```text
Rebuild the whole lab of this repository, OpenShift 5.0 everywhere.
Finished when ztp/scripts/build-next.sh says COMPLETE and ztp/scripts/lab-health.sh shows 0 KO.
1. Read AGENTS.md, the skill ztp-lab, then its reference for building the lab. Follow their graphs, loops and scripts.
2. One stage at a time: run build-next.sh, do its NEXT, run it again.
3. Creating the VMs and clusters is agreed. For a change of a host, a deletion, a push or a merge: stop and ask one question.
4. Never print a long file or log: grep, tail, sed.
5. A long step runs detached. When only waiting is left, end with "WAITING: <what> <log>".
End each answer with the stage, what you checked, and one line WAITING:, QUESTION: or COMPLETE.
```

Then the next message is short: "The hub installation has ended. Run build-next.sh and do its NEXT."

### What it decides without you

`AGENTS.md`, "Decide alone, or ask", is the contract: the agent creates, repairs and restarts what the task needs; it asks before a
deletion of a VM, cluster, namespace, workspace, user or volume, a change of the network or a reboot of a host, an update of OpenShift, and a push. To be
asked once and not ten times, start with: "Read what the task will need, then give me one plan with everything you must ask." To give it more
or less freedom, change that table, not your messages.

What the block list refuses stays refused, even after your yes: you run those commands. The approvals of Hermes also stop some commands that
change a host (`systemctl restart`, a copy to `/etc`) in a turn that nobody watches: it then has to ask, whatever the table says.

### The next one: `hci-cluster` with Hermes

[The plan](18-compact-three-hosts.md) is written, with its scripts and its skill. `scripts/hermes-lab.sh setup` links the new skill, `hermes -s hci-cluster` starts the conversation, then:

```text
Build hci-cluster, following docs/18-compact-three-hosts.md and its skill, without ZTP and without ACM.
Run scripts/hci-next.sh, do what NEXT says, run it again. Finished when it says COMPLETE.
My yes to the plan covers its section "What the yes covers", nothing else: wipe the VMs spoke03, spoke04 and sno-hub, no other one.
Before the installation, scripts/ai-pod.sh up: the Assisted Installer must be the latest.
One stage at a time. A long step runs with scripts/detached.sh, log in /var/log; after 15 seconds, --status.
End each answer with the stage, what you checked, and one line WAITING: <log>, QUESTION: or COMPLETE.
```

## Step 5. Check what it says

"COMPLETE" is a sentence of a model. The proof is `ztp/scripts/build-next.sh`, `ztp/scripts/lab-health.sh`, and the commands in the file of the turn.
Compare the two: did it run what it says it ran?

## What we saw in the rebuild

The lab, wiped, was complete again with 0 KO: hub, `spoke03`, `spoke04`, two models on GPUs, the shared S3, the users, the troubleshooter.
**13 turns, 49 minutes of work of the model**; the rest is the installations.

| Stage | Turns | Time of the step |
| --- | --- | --- |
| Hub (OpenShift 5.0.1) | 1 | 49 min |
| ZTP on the hub, machines of the spokes, Argo CD | 2, 3 | 21 min of Hermes |
| `spoke03` and `spoke04` (5.0.4), together | 4, 5 | 53 min |
| Credentials, GPU of the hub | 6 to 9 | 13 min |
| OpenShift AI on the hub, both models, users, troubleshooter | 9 to 12 | 21 min |
| From 2 KO to 0 | 13 | 2 min |

It was not alone: another agent watched, wrote the messages between the turns and corrected the certificate of `spoke03` in Git. That
certificate is no longer in Git, and what Hermes got wrong is now in the scripts. **They have not been through a new rebuild yet.**


| Seen | What to do |
| --- | --- |
| Asked for a plan and a first question, it started the work in the same turn | For a plan only, say "do not run anything that changes the lab" |
| It wrote a settings file of a host without asking, although `build-next.sh` said "ask" | The block list for what must never happen; a check after each turn for the rest. The block list covers commands, not the files Hermes writes |
| It put `a && b && c` in one argument of `detached.sh`, three times, and said "WAITING" for a step that never began | `detached.sh` now refuses it. In your message: "after each detached.sh, wait 15 seconds and run --status" |
| It printed a file of passwords to read the names in it | On the block list, and `build-next.sh` gives the names |
| It wrote COMPLETE with 2 KO, "a known state"; the fix was in `references/debug.md` | `build-next.sh` now says COMPLETE only at 0 KO. Told to read that file, it fixed them in one turn |
| It called a broken workbench "transient", without looking | `lab-health.sh` now gives a fix for each KO and WARN, marked `[alone]` or `[ask]`. The workspaces wait for the end of the installation, so this failure should not come back |
| It said that it had written two notes: there was one | Check what it says it wrote |
| It edited a script of the repository on `main` to get past an error | Look at `git status` after each turn. The error was a real defect: tell it to report, not to repair |
| It did not open the second skill that `build-next.sh` named | Name the skill in your message when the stage changes |

## When it goes wrong

| Symptom | Cause | Fix |
| --- | --- | --- |
| `BLOCKED` in the answer | The block list | Normal: run the command yourself if you agree with it |
| A script stops on a missing Python module | Hermes puts its own Python first in the `PATH` | `docs/troubleshooting.md` |
| The agent starts a long script a second time | It lost the memory of the first one | `scripts/detached.sh --status <log>` before any start; `build-next.sh` says what is running |
| It invents a procedure, or forgets a rule | The history was compressed | New session: `build-next.sh` is enough to resume |
| Answers cut, or errors about the length | `context_length` over the limit of the server | The value of `max_model_len` in `<server>/v1/models` |

## See also

[skills/ztp-lab](../skills/ztp-lab/README.md), [skills/assisted-installer-lab](../skills/assisted-installer-lab/README.md) and
[skills/local-registry](../skills/local-registry/README.md) list what you can ask. Part 15 of the [ZTP guide](../ztp/README.md) explains why the skills are short.
