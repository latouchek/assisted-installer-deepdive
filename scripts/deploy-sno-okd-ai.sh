#!/usr/bin/env bash
# SNO with OKD plus, at install time, LVM Storage (upstream) and Open Data Hub. Needs the Assisted Installer
# started with assisted-installer/configmap-okd.yml. See config/sno-okd-ai.env and docs/11-okd-sno.md.
OKD_TOPOLOGY=sno-okd-ai exec bash "$(dirname "$(readlink -f "$0")")/deploy-sno-okd.sh" "$@"
