# The hosts of the lab, for the scripts: HUB_HOST, SPOKES_HOST, GPU_HOST, CONTROL_HOST, LAB_DNS, LAB_HOSTS_ALL. Source it.
# Read from config/lab-hosts.env, written by scripts/lab-hosts.py discover; found now (read only, a few seconds) if it is missing.
# A value of the environment wins: HUB_HOST=... scripts/...
_hosts_repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
if [ ! -s "$_hosts_repo/config/lab-hosts.env" ] && [ -z "${HUB_HOST:-}" ]; then
  echo "hosts of the lab not known yet: scripts/lab-hosts.py discover" >&2
  "$_hosts_repo/scripts/lab-hosts.py" discover >&2 || { echo "no usable plan of the hosts: see above" >&2; exit 2; }
fi
# shellcheck disable=SC1091
[ -s "$_hosts_repo/config/lab-hosts.env" ] && . "$_hosts_repo/config/lab-hosts.env"
