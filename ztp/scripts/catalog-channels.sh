#!/usr/bin/env bash
# What the operator catalog of an OpenShift version offers: channels and last versions. Read it before you change the
# version of a cluster or a channel of policies/. Needs no cluster. Changes nothing on the host.
#
# Usage: scripts/catalog-channels.sh <5.0> [operator ...]     default: the operators of redhat-operators in policies/
# Exit 1 when an operator is absent. ~400 MB downloaded, the text is kept 7 days in CACHE.
# Variables: AUTH (pull secret), CACHE (/var/tmp/catalog-<version>), LAB_DNS (the one of scripts/lab-hosts.py)
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
[[ "${1:-}" =~ ^[0-9]+\.[0-9]+$ ]] || { sed -n '5,7p' "$0"; exit 2; }
V=$1; shift
AUTH=${AUTH:-/opt/assisted-installer-deepdive/pull-secret.json}; CACHE=${CACHE:-/var/tmp/catalog-$V}; [ -n "${LAB_DNS:-}" ] || . ../scripts/lib/hosts.sh
INDEX=registry.redhat.io/redhat/redhat-operator-index:v$V
if [ -z "$(find "$CACHE/configs" -maxdepth 0 -mtime -7 2>/dev/null)" ]; then
  tmp=$(mktemp -d /var/tmp/catalog.XXXXXX); trap 'rm -rf "$tmp"' EXIT
  # The resolver of the host can return addresses of the CDN that do not answer; the DNS of the lab has good ones. The
  # hosts file is replaced in the mount namespace of this command only.
  cp /etc/hosts "$tmp/hosts"
  { dig +short +time=3 +tries=1 "@$LAB_DNS" cdn01.quay.io | grep -E '^[0-9.]+$' | head -1 | sed 's/$/ cdn01.quay.io/' >> "$tmp/hosts"; } || true
  echo "downloading $INDEX" >&2
  unshare -m --propagation private bash -c 'mount --bind "$1/hosts" /etc/hosts && exec timeout 540 skopeo copy -q --retry-times 3 \
    --authfile "$2" --override-os linux --override-arch amd64 "docker://$3" "dir:$1/img"' _ "$tmp" "$AUTH" "$INDEX"
  mkdir "$tmp/out"
  for l in $(jq -r '.layers[].digest' "$tmp/img/manifest.json" | cut -d: -f2); do
    if tar -tf "$tmp/img/$l" | grep '^configs/' >/dev/null; then tar -xf "$tmp/img/$l" -C "$tmp/out" --no-same-owner configs; fi
  done
  [ -d "$tmp/out/configs" ] || { echo "KO    no catalog in $INDEX" >&2; exit 1; }
  touch "$tmp/out/configs"; mkdir -p "$CACHE"; rm -rf "$CACHE/configs"; mv "$tmp/out/configs" "$CACHE/configs"
fi
[ $# -gt 0 ] || set -- $(grep -rlE '^  source: redhat-operators' policies/source-crs | xargs awk '/^kind: Subscription/{s=1} /^---/{s=0} s&&/^  name: /{n=$2} s&&/^  source: redhat-operators/{print n}' | sort -u)
rc=0
for p in "$@"; do
  if [ ! -d "$CACHE/configs/$p" ]; then echo "KO    $p: not in the catalog of $V"; rc=1; continue; fi
  find "$CACHE/configs/$p" -type f -exec cat {} + | jq -rs --arg p "$p" '
    def ver: sub("^[^0-9]*"; "") | [scan("[0-9]+") | tonumber];
    [.[] | select(.schema == "olm.package") | .defaultChannel][0] as $d
    | [.[] | select(.schema == "olm.channel") | {name, last: ([.entries[].name] | sort_by(.[($p | length):] | ver) | last)}]
    | sort_by(.name | ver) | .[-4:] + [.[] | select(.name == $d)] | unique_by(.name) | sort_by(.name | ver)
    | "OK    \($p) (default \($d)): " + (map("\(.name) -> \(.last)") | join(", "))'
done
exit $rc
