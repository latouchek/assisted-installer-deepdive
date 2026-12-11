#!/usr/bin/env bash
# SNO with OKD sized as the hub of the GitOps ZTP guide (config/sno-okd-hub.env). Needs the Assisted Installer
# started with assisted-installer/configmap-okd.yml (docs/11-okd-sno.md).
OKD_TOPOLOGY=sno-okd-hub exec bash "$(dirname "$(readlink -f "$0")")/deploy-sno-okd.sh" "$@"
