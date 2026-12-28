#!/usr/bin/env bash
# The skills must not rot: every file of the repository that they name must exist, every reference must be in the index,
# and SKILL.md, loaded in each session, must stay small. Run it after a change of skills/ or of the scripts they call.
# Usage: skills/check-skills.sh        exit code = number of KO
set -uo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
KO=0; ko() { echo "KO    $*"; KO=$((KO + 1)); }
for f in skills/*/SKILL.md skills/*/references/*.md; do
  skill=$(cut -d/ -f2 <<<"$f")
  # Paths that begin with a known folder; the ones with <...>, *, { or $ are patterns, not files
  while read -r p; do
    for base in . ztp "skills/$skill"; do [ -e "$base/$p" ] && continue 2; done
    git check-ignore -q "$p" && continue      # written on each site, never in Git (config/lab-hosts.env)
    ko "$f names $p: no such file"
  done < <(grep -oE '(^|[^A-Za-z0-9_./<>{}*$~-])(\.\./)?(scripts|demos|siteconfig|policies|lab|hub|docs|manifests|terraform|workloads|waas|references|ztp|airgap|config)/[A-Za-z0-9_./<>{}*$-]+' "$f" \
             | sed -E 's/^[^A-Za-z.]//; s/^\.\.\///; s/[.:]+$//' | grep -vE '[<>{}*$]|local\.env|[/-]$' | sort -u)
  [ "$(grep -c '^```' "$f")" -gt 0 ] && [ $(($(grep -c '^ *```' "$f") % 2)) = 1 ] && ko "$f: a code block is not closed"
done
for f in skills/*/references/*.md; do
  grep -q "references/$(basename "$f")" "$(dirname "$f")/../SKILL.md" || ko "$f is not in the index of its SKILL.md"
done
# The table "you are about to / use" stays complete: a script or a demo that no skill names will be written again
for p in airgap/*.sh scripts/*.sh ztp/scripts/*.sh ztp/scripts/*.py ztp/demos/*/; do
  n=$(basename "$p"); [ -d "$p" ] && n="demos/$n"
  grep -rqF --include='*.md' "$n" skills || ko "$p is named in no skill"
done
# An agent can put its own python3 first in the PATH (Hermes does), without PyYAML
for p in $(grep -lE '^import .*yaml' scripts/lib/*.py scripts/*.py ztp/scripts/*.py ztp/okd/noobaa/*.py); do
  [ "$(head -1 "$p")" = '#!/usr/bin/python3' ] || ko "$p reads YAML: its first line must be #!/usr/bin/python3"
done
# A graph sends only to loops that exist
for f in skills/*/SKILL.md; do
  while read -r n; do grep -q "^$n\. \*\*" "$f" || ko "$f: a graph names Loop $n, not in its list"; done < <(grep -oE '\[Loop [0-9]+' "$f" | grep -oE '[0-9]+' | sort -u)
done
for f in skills/*/SKILL.md; do
  n=$(($(wc -c < "$f") / 4)); [ $n -le 5500 ] || ko "$f: ~$n tokens, 5500 at most: move details to references/"
  echo "INFO  $f ~$n tokens"
done
echo "== $KO KO"; exit $KO
