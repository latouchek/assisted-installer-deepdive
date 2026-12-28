#!/usr/bin/env bash
# Hermes (https://hermes-agent.nousresearch.com) on this lab: prepare it, check it, give it one turn of work (docs/17-hermes.md).
#
# Usage: scripts/hermes-lab.sh check                      reads only: skills, block list, model, context; exit code = number of KO
#        scripts/hermes-lab.sh setup                      links the skills of the repository, adds the block list to the configuration of
#                                                         Hermes (a copy is kept); what is there already stays
#        scripts/hermes-lab.sh turn <file> [session]      sends the message of the file, one turn, waits for the answer; output in $HERMES_RUNS
#        scripts/hermes-lab.sh auto <file> [session] [n]  the same, then goes on alone: when the log named by "WAITING:" ends with EXIT=0, sends
#                                                         "go on". At most n turns (4); stops on a question, COMPLETE, a failure, or no log
# Variables: HERMES_HOME (~/.hermes), HERMES_RUNS (/root/agent-chat/hermes), HERMES_SKILL (ztp-lab, the skill loaded for a turn)
set -uo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd); H=${HERMES_HOME:-$HOME/.hermes}; RUNS=${HERMES_RUNS:-/root/agent-chat/hermes}
export HERMES_HOME=$H
command -v hermes >/dev/null || { echo "hermes is not installed: docs/17-hermes.md, step 1" >&2; exit 1; }
KO=0; ok() { echo "OK    $*"; }; ko() { echo "KO    $*"; KO=$((KO + 1)); }

# Commands that Hermes never runs, whatever the model decides: the user runs them, or takes the line out for the time of a task.
DENY='["git push*","git * push*","gh pr merge*","gh api*merge*","*wipe-lab.sh* -y*","*wipe-lab.sh* --yes*","*destroy-cluster.sh*","*hci-vms.sh*destroy*","*terraform*destroy*","*virsh*undefine*","*virsh*vol-delete*","*oc*delete*namespace*","*oc*delete ns *","*oc*delete*project*","*oc*delete*managedcluster*","*lab-hosts.py*--apply*","*airgap-boundary.sh on*","*airgap-boundary.sh off*","*cat *credentials/*","*head *credentials/*","*tail *credentials/*","*less *credentials/*"]'
verdict() { hermes approvals test -- "$1" >/dev/null 2>&1; case $? in 0) echo allow ;; 2) echo ask ;; 3) echo deny ;; *) echo error ;; esac; }

case "${1:-}" in
setup)
  mkdir -p "$H/skills/devops"
  for s in "$REPO"/skills/*/SKILL.md; do
    d=$(dirname "$s"); l=$H/skills/devops/$(basename "$d")
    [ -e "$l" ] && [ ! -L "$l" ] && { ko "$l exists and is not a link: left as it is"; continue; }
    ln -sfn "$d" "$l"; ok "skill $(basename "$d")"
  done
  now=$(hermes config get approvals.deny --json 2>/dev/null || true); jq -e 'type=="array"' >/dev/null 2>&1 <<<"$now" || now=$(hermes config get approvals.deny 2>/dev/null | sed -n 's/^ *- *//p' | sed "s/^['\"]//; s/['\"]$//" | jq -R . | jq -s .)
  new=$(jq -cn --argjson a "$now" --argjson b "$DENY" '$a + ($b - $a)')
  if [ "$(jq -c . <<<"$now")" = "$new" ]; then ok "block list already there"; else
    [ -f "$H/config.yaml" ] && cp -p "$H/config.yaml" "$H/config.yaml.bak-$(date +%Y%m%dT%H%M%S)"
    hermes config set approvals.deny "$new" >/dev/null && ok "block list: $(jq length <<<"$new") patterns" || ko "hermes config set approvals.deny failed"
  fi
  exec "$0" check ;;
check)
  ok "$(hermes --version 2>/dev/null | head -1)"
  for s in "$REPO"/skills/*/SKILL.md; do n=$(basename "$(dirname "$s")"); [ -s "$H/skills/devops/$n/SKILL.md" ] && ok "skill $n" || ko "skill $n is not linked: $0 setup"; done
  bad=""; while read -r c; do [ "$(verdict "$c")" = deny ] || bad+="[$c] "; done <<'LIST'
git push origin main
gh pr merge 1 --merge
cd ztp && scripts/wipe-lab.sh -y
ssh root@host "scripts/destroy-cluster.sh sno-hub"
scripts/hci-vms.sh destroy
oc delete ns x
cat credentials/users-spoke03
LIST
  [ -z "$bad" ] && ok "block list: pushes, merges, deletions of the lab and reading its passwords are refused" || ko "not blocked: $bad: $0 setup"
  [ "$(verdict 'ztp/scripts/build-next.sh')$(verdict 'scripts/deploy-sno-hub.sh')" = allowallow ] && ok "the scripts of the lab are allowed" || ko "build-next.sh or deploy-sno-hub.sh is not allowed: approvals of $H/config.yaml"
  c=$(hermes config get model.context_length 2>/dev/null | tr -dc 0-9); if [ "${c:-0}" -ge 65536 ]; then ok "context $c tokens"; elif [ -z "$c" ]; then echo "INFO  model.context_length is not set: Hermes asks the server"; else ko "context $c tokens: 65536 at least for the skills"; fi
  url=$(hermes config get model.base_url 2>/dev/null | grep -oE 'https?://[^ ]+'); m=$(hermes config get model.default 2>/dev/null | tail -1)
  if [ -n "$url" ]; then code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' "${url%/}/models"); case $code in 200|401|403) ok "model $m, server $url answers ($code)" ;; *) ko "server $url: $code" ;; esac; else echo "INFO  model $m: no base_url, not tested"; fi
  echo "== $KO KO"; exit $KO ;;
# --source tui: without it the web page and the lists of Hermes hide a one-shot conversation
turn)
  f=${2:?usage: $0 turn <file> [session]}; [ -s "$f" ] || { echo "no message in $f" >&2; exit 2; }
  f=$(realpath "$f"); mkdir -p "$RUNS/turns"; exec 9> "$RUNS/.lock"; flock -n 9 || { echo "a turn is already running" >&2; exit 4; }
  o=$RUNS/turns/$(printf %02d $(($(find "$RUNS/turns" -name '*.txt' | wc -l) + 1))).txt; cd "$REPO" || exit 1
  hermes chat --query-file "$f" --oneshot --source tui --pass-session-id -s "${HERMES_SKILL:-ztp-lab}" ${3:+--resume "$3"} > "$o" 2>&1 9>&-; rc=$?
  echo "exit $rc, $o"; grep -aE '^Session:|^Duration:' "$o"; exit $rc ;;
auto)
  f=${2:?usage: $0 auto <file> [session] [turns]}; s=${3:-}; max=${4:-4}; D=$REPO/scripts/detached.sh; go=$RUNS/continue.md; mkdir -p "$RUNS"
  [ -s "$go" ] || cat > "$go" <<'MSG'
The step that you were waiting for has ended with EXIT=0. Go on: run ztp/scripts/build-next.sh, do its NEXT, run it again, stage after stage. All the rules of my first message stay.
End with the stage, what you checked, and one line WAITING: <log>, QUESTION: or COMPLETE.
MSG
  for ((i = 1; i <= max; i++)); do
    out=$("$0" turn "$f" $s); rc=$?; echo "$out"; [ $rc = 0 ] || { echo "STOP: the turn failed"; exit 1; }
    o=$(sed -n 's/^exit 0, //p' <<<"$out"); s=$(sed -n 's/^Session: *//p' <<<"$out" | tail -1)
    a=$(sed -n '/☤ Hermes/,/Resume this session/p' "$o"); echo "$a"
    grep -qE 'QUESTION:|COMPLETE' <<<"$a" && { echo "STOP: a question for you, or the end: check it (build-next.sh, lab-health.sh)"; exit 0; }
    l=$(tr '\n' ' ' <<<"$a" | sed -n 's/.*WAITING://p' | grep -oE '/[A-Za-z0-9._/-]+\.log' | head -1); [ -n "$l" ] || { echo "STOP: no log to wait for"; exit 1; }
    end=$((SECONDS + 7200)); while "$D" --status "$l" >/dev/null 2>&1; [ $? = 3 ]; do [ $SECONDS -lt $end ] || { echo "STOP: $l still runs after 2 h"; exit 1; }; sleep 15; done
    "$D" --status "$l" || { echo "STOP: $l failed"; exit 1; }
    f=$go
  done
  echo "STOP: $max turns done, session $s" ;;
*) sed -n '2,11p' "$0"; exit 2 ;;
esac
