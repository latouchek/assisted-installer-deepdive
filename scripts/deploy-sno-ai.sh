#!/usr/bin/env bash
# Single Node OpenShift dedicated to OpenShift AI: operators lvm,openshift-ai, then day 2
# (scripts/day2.sh sno-ai): KServe RawDeployment, internal registry on LVM, S3 storage with ODF MCG
# (DAY2_S3=no to skip it). See config/sno-ai.env, docs/05-openshift-ai-s3.md and docs/07-day2.md.
exec bash "$(dirname "$(readlink -f "$0")")/deploy-cluster.sh" sno-ai "$@"
