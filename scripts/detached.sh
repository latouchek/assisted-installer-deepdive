#!/usr/bin/env bash
# Runs a long step detached: it survives the end of the SSH session, and the log ends with its real exit code.
#
#   scripts/detached.sh <log> <command> [argument ...]     starts it (refused while the one of the same log runs)
#   scripts/detached.sh --status <log>                     running, or finished; exit 0 = finished with 0, 1 = failed, 3 = running
#   scripts/detached.sh --wait <log> [seconds, 160]        waits for the end, 160 s at most. "STILL RUNNING" and exit 0 = run it again; "FINISHED" and
#                                                          exit 0; "FAILED" and exit 1. Never 3 here: Hermes counts each code other than 0 as a failure, says
#                                                          "this looks like a loop" and blocks the 6th wait. 160 because it cuts a command at 180 s
#
# On another host: ssh root@<host> 'cd /opt/assisted-installer-deepdive && scripts/detached.sh /var/log/hub.log scripts/deploy-sno-hub.sh'
# Why not nohup by hand: inside double quotes "...; echo EXIT=$?" is filled in before the command runs, always 0.
set -euo pipefail
usage() { sed -n '4,8p' "$0"; exit 2; }
[ $# -ge 2 ] || usage
if [ "$1" = --wait ]; then
  LOG=$2; MAX=${3:-160}; [[ $MAX =~ ^[0-9]+$ ]] || usage
  [ -f "$LOG" ] && flock -w "$MAX" "$LOG.lock" true 2>/dev/null || true
  rc=0; out=$("$0" --status "$LOG") || rc=$?
  # One line for the person who follows: the agent writes it as it is (rule of the skills)
  since=$(sed -nE '1s/^START ([^ ]+) .*/\1/p' "$LOG" 2>/dev/null); what=$(sed -nE '1s/^START [^ ]+ (.*)/\1/p' "$LOG" 2>/dev/null | sed -E 's:[^ ]*/::g' | cut -c1-80)
  if [ -n "$since" ]; then
    to=$(sed -nE '$s/^EXIT=[0-9]+ (.*)/\1/p' "$LOG"); m=$(( ($(date -d "${to:-now}" +%s) - $(date -d "$since" +%s)) / 60 ))
    case $rc in 0) s="finished in $m min" ;; 3) s="running for $m min, now: $(grep -v '^[[:space:]]*$' "$LOG" | tail -n 1 | cut -c1-160)" ;; *) s="FAILED after $m min" ;; esac
    echo "STATUS (tell the user): $(date +%H:%M), $what: $s"
    p=$(dirname "$(readlink -f "$0")")/hci-progress.py
    case $rc:$LOG in 3:/var/log/hci-*) echo "Right now (tell the user):"; timeout 14 "$p" 2>/dev/null || echo "  - (the cluster gave no details this time)" ;; esac
  fi
  case $rc in
    0) echo "FINISHED: $out"
       echo "DO NOW, in this order: 1. write a message to the user: this step is finished, in how long. 2. In the same answer, run the script that gives the next step (scripts/hci-next.sh, ztp/scripts/build-next.sh)." ;;
    3) echo "STILL RUNNING, this is normal."
       echo "DO NOW, in this order: 1. write a message to the user, 2 to 4 sentences in plain words, from the STATUS and Right now lines above: the user does not see this output. 2. In the same answer, run the same command again."; exit 0 ;;
    *) echo "FAILED: $out. Read the end of $LOG" ;;
  esac
  exit $rc
fi
if [ "$1" = --status ]; then
  LOG=$2; [ -f "$LOG" ] || { echo "no log $LOG"; exit 1; }
  if ! flock -n "$LOG.lock" true 2>/dev/null; then echo "running, last line: $(tail -n 1 "$LOG")"; exit 3; fi
  code=$(sed -nE '$s/^EXIT=([0-9]+) .*/\1/p' "$LOG")
  [ -n "$code" ] || { echo "stopped without an exit code (killed, or the host went down): $LOG"; exit 1; }
  tail -n 1 "$LOG"; [ "$code" = 0 ] && exit 0 || exit 1
fi
LOG=$1; shift
# Said at once, not in a log that nobody reads: an agent gave "a && b" as one argument, then waited for a step that never began
command -v -- "$1" >/dev/null 2>&1 || { echo "not a command: $1" >&2; case "$1" in *[[:space:]]*) echo "one command and its arguments, each one apart. Several commands: a script of the repository, or: bash -c '<commands>'" >&2 ;; esac; exit 2; }
case "$LOG" in /*) ;; *) echo "the log needs a full path, /var/log/<step>.log for example: $LOG" >&2; exit 2 ;; esac
exec 9> "$LOG.lock"          # taken here and inherited: --status is right from the first second
flock -n 9 || { echo "already running, see $LOG" >&2; exit 1; }
setsid bash -c '
  echo "START $(date -Iseconds) $*"; rc=0; "$@" 9>&- || rc=$?; echo "EXIT=$rc $(date -Iseconds)"' _ "$@" > "$LOG" 2>&1 < /dev/null &
echo "started, log $LOG; then: scripts/detached.sh --status $LOG"
