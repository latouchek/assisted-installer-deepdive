#!/usr/bin/env bash
# Compact cluster (3 nodes) for OpenShift AI: full ODF from the Assisted Installer (odf + lso),
# then day 2 (scripts/day2.sh): ODF lean profile, registry on CephFS, OpenShift AI (rhods-operator +
# DataScienceCluster, KServe RawDeployment, no Service Mesh, no Serverless), S3 bucket with the MCG
# of ODF. No CNV. See config/compact-ai.env and docs/08-compact-odf-ai.md.
exec bash "$(dirname "$(readlink -f "$0")")/deploy-cluster.sh" compact-ai "$@"
