#!/usr/bin/env bash
# Single Node OpenShift sized as a management hub (16 vCPU / 48 GiB, LVM Storage), the starting point
# of the GitOps ZTP guide (github.com/latouchek/ztp-blog). See config/sno-hub.env and docs/12-sno-hub.md.
exec bash "$(dirname "$(readlink -f "$0")")/deploy-cluster.sh" sno-hub "$@"
