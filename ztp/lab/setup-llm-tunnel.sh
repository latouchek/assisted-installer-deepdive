#!/usr/bin/env bash
# Installs a persistent SSH tunnel from the lab to an LLM server that is not reachable from the lab directly
# (README part 10, external model). Run as root on the lab host, with an SSH key accepted by the remote machine.
#
# Usage: lab/setup-llm-tunnel.sh <user@remote-host> <target-host:port> [listen-ip:port]
#   target = the address of the LLM server as the remote machine sees it (for a Kubernetes Service: its ClusterIP)
#   listen = default 10.17.3.1:8001, the lab network
# Result: /etc/ztp-lab/llm-tunnel.env, service llm-tunnel. Test: curl http://10.17.3.1:8001/health
set -euo pipefail
REMOTE=${1:?usage: $0 <user@remote-host> <target-host:port> [listen-ip:port]}
TARGET=${2:?usage: $0 <user@remote-host> <target-host:port> [listen-ip:port]}
LISTEN=${3:-10.17.3.1:8001}
HERE=$(cd "$(dirname "$0")" && pwd)

ssh -o BatchMode=yes -o ConnectTimeout=10 "$REMOTE" true \
  || { echo "SSH to $REMOTE with a key does not work" >&2; exit 1; }
install -d -m 700 /etc/ztp-lab
printf 'REMOTE=%s\nTARGET=%s\nLISTEN=%s\n' "$REMOTE" "$TARGET" "$LISTEN" > /etc/ztp-lab/llm-tunnel.env
chmod 600 /etc/ztp-lab/llm-tunnel.env
install -m 644 "$HERE/llm-tunnel/llm-tunnel.service" /etc/systemd/system/llm-tunnel.service
systemctl daemon-reload
systemctl enable --now llm-tunnel.service
systemctl restart llm-tunnel.service
for i in $(seq 1 15); do
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://$LISTEN/health") || true
  [ "$code" = 200 ] && break
  sleep 2
done
[ "${code:-}" = 200 ] || { echo "no answer on http://$LISTEN/health (HTTP ${code:-none}): journalctl -u llm-tunnel" >&2; exit 1; }
echo "tunnel up: http://$LISTEN -> $TARGET through $REMOTE"
