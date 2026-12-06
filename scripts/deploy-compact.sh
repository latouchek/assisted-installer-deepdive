#!/usr/bin/env bash
# Compact cluster: 3 schedulable control-plane nodes, API/Ingress VIPs, bonded NICs. See config/compact.env.
exec bash "$(dirname "$(readlink -f "$0")")/deploy-cluster.sh" compact "$@"
