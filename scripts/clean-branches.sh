#!/usr/bin/env bash
# At most 3 branches: main and two topics (rule of the owner, AGENTS.md rule 1). Deletes the branches whose commits are ALL in origin/main,
# here and on GitHub, and their worktrees when nothing in them is uncommitted or in use. Never touched: main, the current branch, the head
# of an open pull request, a branch with a commit that is not in main (listed: its owner decides).
#
# Usage: scripts/clean-branches.sh            shows only
#        scripts/clean-branches.sh --apply    deletes
# Exit code: 0 = 3 branches or fewer on GitHub, 1 = more (or something to delete)
set -euo pipefail
APPLY=0; [ "${1:-}" = --apply ] && APPLY=1; MAX=3
git fetch -q --prune origin; git worktree prune
cur=$(git branch --show-current); open=$(gh pr list --state open --limit 100 --json headRefName -q '.[].headRefName')   # no answer from GitHub = stop here
keep() { [ "$1" = main ] || [ "$1" = "$cur" ] || grep -qxF -- "$1" <<<"$open"; }
merged() { git merge-base --is-ancestor "$1" origin/main; }
used() { local p; for p in /proc/[0-9]*/cwd; do case "$(readlink "$p" 2>/dev/null)/" in "$1"/*) return 0 ;; esac; done; return 1; }
del=() todo=0
while read -r b; do
  keep "$b" && continue
  merged "refs/remotes/origin/$b" && { echo "github  $b: all in main"; del+=("$b"); } || echo "KEPT    $b (GitHub): $(git rev-list --count "origin/main..origin/$b") commit(s) not in main"
done < <(git for-each-ref --format='%(refname:lstrip=3)' refs/remotes/origin | grep -vx HEAD)
[ ${#del[@]} = 0 ] || { todo=1; [ $APPLY = 0 ] || { l=(); for b in "${del[@]}"; do l+=("--force-with-lease=$b:$(git rev-parse "origin/$b")"); done; git push -q "${l[@]}" origin --delete "${del[@]}"; }; }
while read -r b; do
  keep "$b" && continue
  merged "refs/heads/$b" || { echo "KEPT    $b (here): $(git rev-list --count "origin/main..$b") commit(s) not in main"; continue; }
  w=$(git worktree list --porcelain | awk -v b="refs/heads/$b" '/^worktree /{w=substr($0,10)} $0=="branch " b{print w}')
  if [ -n "$w" ]; then
    if [ -n "$(git -C "$w" status --porcelain)" ] || used "$w"; then echo "KEPT    $b (here): its worktree $w has changes or is in use"; continue; fi
    [ $APPLY = 0 ] || git worktree remove "$w" || { echo "KEPT    $b (here): worktree $w not removed"; continue; }
  fi
  echo "here    $b: all in main${w:+, worktree $w}"; todo=1; [ $APPLY = 0 ] || git branch -q -D "$b"
done < <(git for-each-ref --format='%(refname:lstrip=2)' refs/heads)
n=$(git for-each-ref --format='%(refname:lstrip=3)' refs/remotes/origin | grep -cvx HEAD)
echo "== $n branch(es) on GitHub, $MAX at most"; [ $APPLY = 1 ] && todo=0; [ "$n" -le $MAX ] && [ $todo = 0 ]
