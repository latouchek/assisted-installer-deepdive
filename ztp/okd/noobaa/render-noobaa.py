#!/usr/bin/env python3
"""Renders the manifests of NooBaa (S3 object storage, the upstream of the Multicloud Object Gateway of ODF) for the
OKD spokes: the deploy/ folder of github.com/noobaa/noobaa-operator at a release tag, in the namespace
openshift-storage (so the ObjectBucketClaim StorageClass keeps its OpenShift name, openshift-storage.noobaa.io).

  ztp/okd/noobaa/render-noobaa.py > ztp/policies-okd/source-crs/s3/noobaa-operator.yaml

No CloudNativePG: a NooBaa resource without dbSpec uses the standalone database (pkg/system/db_reconciler.go).
"""
import sys
import urllib.request

import yaml

TAG = "v6.0.0"
OPERATOR_IMAGE = "quay.io/noobaa/noobaa-operator:6.0-20261123"   # quay.io build of v6.0.0 (no Docker Hub limits)
NAMESPACE = "openshift-storage"
FILES = [
    "namespace.yaml",
    "crds/noobaa.io_backingstores.yaml", "crds/noobaa.io_bucketclasses.yaml", "crds/noobaa.io_namespacestores.yaml",
    "crds/noobaa.io_noobaaaccounts.yaml", "crds/noobaa.io_noobaas.yaml",
    "obc/objectbucket.io_objectbucketclaims_crd.yaml", "obc/objectbucket.io_objectbuckets_crd.yaml",
    "service_account.yaml", "service_account_core.yaml", "service_account_db.yaml", "service_account_endpoint.yaml",
    "service_account_ui.yaml", "service_acount_hpav2.yaml",
    "role.yaml", "role_core.yaml", "role_db.yaml", "role_endpoint.yaml", "role_ui.yaml",
    "role_resource_reader_hpav2.yaml", "role_server_resources_hpav2.yaml",
    "role_binding.yaml", "role_binding_core.yaml", "role_binding_db.yaml", "role_binding_endpoint.yaml",
    "role_binding_auth_delegator_hpav2.yaml", "role_binding_auth_reader_hpav2.yaml",
    "role_binding_resource_reader_hpav2.yaml", "role_binding_server_resources_hpav2.yaml",
    "cluster_role.yaml", "cluster_role_binding.yaml",
    "scc_core.yaml", "scc_db.yaml", "scc_endpoint.yaml", "scc_agent.yaml",
    "operator.yaml",
]


def fix(o):
    """Namespace noobaa -> NAMESPACE everywhere it names the install namespace."""
    if isinstance(o, dict):
        for k, v in list(o.items()):
            if k == "namespace" and v == "noobaa":
                o[k] = NAMESPACE
            elif isinstance(v, str) and v.startswith("system:serviceaccount:noobaa:"):
                o[k] = v.replace(":noobaa:", f":{NAMESPACE}:")
            else:
                fix(v)
    elif isinstance(o, list):
        for i, v in enumerate(o):
            if isinstance(v, str) and v.startswith("system:serviceaccount:noobaa:"):
                o[i] = v.replace(":noobaa:", f":{NAMESPACE}:")
            else:
                fix(v)


docs = []
for f in FILES:
    url = f"https://raw.githubusercontent.com/noobaa/noobaa-operator/{TAG}/deploy/{f}"
    for d in yaml.safe_load_all(urllib.request.urlopen(url, timeout=60).read()):
        if not d:
            continue
        if d["kind"] == "Namespace":
            d["metadata"]["name"] = NAMESPACE
        fix(d)
        if d["kind"] in ("Role", "RoleBinding", "ServiceAccount", "Deployment") and "namespace" not in d["metadata"]:
            d["metadata"]["namespace"] = NAMESPACE
        # ServiceAccount subjects without namespace (the noobaa CLI fills it in)
        for subj in d.get("subjects", []) if d["kind"] in ("RoleBinding", "ClusterRoleBinding") else []:
            if subj.get("kind") == "ServiceAccount" and not subj.get("namespace"):
                subj["namespace"] = NAMESPACE
        if d["kind"] == "Deployment":
            for c in d["spec"]["template"]["spec"]["containers"]:
                if c["image"] == "NOOBAA_OPERATOR_IMAGE":
                    c["image"] = OPERATOR_IMAGE
            d["status"] = {"availableReplicas": 1}   # check of the policy: the operator runs
        docs.append(d)
sys.stdout.write(f"# NooBaa {TAG} (github.com/noobaa/noobaa-operator deploy/), namespace {NAMESPACE}, rendered by\n"
                 "# ztp/okd/noobaa/render-noobaa.py: do not edit by hand.\n" + yaml.safe_dump_all(docs, sort_keys=False))
