#!/usr/bin/env bash
# The skills must not rot: every file of the repository that they name must exist, every reference must be in the index,
# and SKILL.md, loaded in each session, must stay small. Run it after a change of skills/ or of the scripts they call.
# Usage: skills/check-skills.sh [--draw]        exit code = number of KO; --draw: also draws every graph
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
  grep -q '^ *```mermaid' "$f" || ko "$f has no graph (rule 7 of AGENTS.md)"
  grep -q "references/$(basename "$f")" "$(dirname "$f")/../SKILL.md" || ko "$f is not in the index of its SKILL.md"
done
# The table "you are about to / use" stays complete: a script or a demo that no skill names will be written again
for p in airgap/*.sh scripts/*.sh scripts/*.py ztp/scripts/*.sh ztp/scripts/*.py ztp/hci/*/*.sh ztp/demos/*/; do
  n=$(basename "$p"); [ -d "$p" ] && n="demos/$n"
  [ "$n" != run.sh ] || n=${p#ztp/hci/}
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
for f in skills/*/SKILL.md; do   # the loops with a name: [Loop: change a card] needs the title "## Loop: change a card"
  while read -r n; do grep -q "^## Loop: $n" "$f" || ko "$f: a graph names 'Loop: $n', no such title"; done < <(grep -oE '\[Loop: [^].,]+' "$f" | sed 's/^\[Loop: //' | sort -u)
done
# --draw: each graph is really drawn, a mistake of syntax is not seen by reading. 1 min, needs podman and the image of mermaid-cli
if [ "${1:-}" = --draw ]; then
  W=$(mktemp -d); chmod 777 "$W"; trap 'rm -rf "$W"' EXIT
  for f in AGENTS.md skills/*/SKILL.md skills/*/references/*.md; do
    [ "$(grep -c '^ *```mermaid' "$f")" = 0 ] || { cp "$f" "$W/$(tr / _ <<<"$f")"; chmod 666 "$W/"*; }
  done
  podman run --rm --network=none --entrypoint sh -v "$W:/data" docker.io/minlag/mermaid-cli:latest -c '
    cd /data; r=0; for f in *.md; do m=$(/home/mermaidcli/node_modules/.bin/mmdc -p /puppeteer-config.json -i "$f" -o "/tmp/$f" -q 2>&1) || { echo "$f: $m" | head -4; r=1; }; done; exit $r' || ko "a graph is not drawn: see above"
  echo "INFO  $(cat "$W"/*.md | grep -c '^ *```mermaid') graphs drawn"
fi
for f in skills/*/SKILL.md; do
  n=$(($(wc -c < "$f") / 4)); [ $n -le 5500 ] || ko "$f: ~$n tokens, 5500 at most: move details to references/"
  echo "INFO  $f ~$n tokens"
done
echo "== $KO KO"; exit $KO
