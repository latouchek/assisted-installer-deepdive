#!/usr/bin/env bash
# Single Node OpenShift, default profile (operators: lvm,nmstate). See config/sno.env.
exec bash "$(dirname "$(readlink -f "$0")")/deploy-cluster.sh" sno "$@"
