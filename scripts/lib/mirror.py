#!/usr/bin/env python3
"""Mirror settings of a disconnected installation, read from the cluster-resources folder oc-mirror writes
(idms-*.yaml, itms-*.yaml, cs-*.yaml). Used by deploy-cluster.sh, ai-pod.sh and ztp/scripts/prepare-hub.sh
(docs/14-disconnected.md). <dir> may list several folders separated by ':' (the image sets of a hub and of
its spokes), for registries-conf and digest-sources.

  mirror.py registries-conf <dir>        registries.conf for the discovery ISO and assisted-service
  mirror.py digest-sources <dir>         imageDigestSources of install-config.yaml, as JSON
  mirror.py catalog-source <dir> <name>  CatalogSource of the mirrored operator catalog, renamed <name>
"""
import glob
import json
import sys

import yaml


def documents(pattern):
    for path in sorted(glob.glob(pattern)):
        with open(path) as f:
            yield from (d for d in yaml.safe_load_all(f) if d)


def mirror_map(folder, prefix, key):
    """{source: [mirrors]} of every ImageDigestMirrorSet (idms) or ImageTagMirrorSet (itms) of the folder."""
    result = {}
    for one in folder.split(":"):
        for doc in documents(f"{one}/{prefix}-*.yaml"):
            for entry in doc.get("spec", {}).get(key, []):
                mirrors = result.setdefault(entry["source"], [])
                mirrors += [m for m in entry.get("mirrors", []) if m not in mirrors]
    return result


def registries_conf(folder):
    digest = mirror_map(folder, "idms", "imageDigestMirrors")
    tag = mirror_map(folder, "itms", "imageTagMirrors")
    lines = ['unqualified-search-registries = ["registry.access.redhat.com", "docker.io"]', ""]
    for source in sorted(set(digest) | set(tag)):
        mirrors = digest.get(source, []) + [m for m in tag.get(source, []) if m not in digest.get(source, [])]
        # A source mirrored by tag too (ImageTagMirrorSet) is redirected for any pull, not only by digest
        lines += ["[[registry]]", '  prefix = ""', f'  location = "{source}"',
                  f"  mirror-by-digest-only = {'false' if source in tag else 'true'}"]
        for m in mirrors:
            lines += ["  [[registry.mirror]]", f'    location = "{m}"']
        lines.append("")
    return "\n".join(lines)


def digest_sources(folder):
    return json.dumps([{"source": s, "mirrors": m}
                       for s, m in sorted(mirror_map(folder, "idms", "imageDigestMirrors").items())])


def catalog_source(folder, name):
    sources = [d for d in documents(f"{folder}/cs-*.yaml") if d.get("kind") == "CatalogSource"]
    if len(sources) != 1:
        sys.exit(f"expected one CatalogSource in {folder}/cs-*.yaml, found {len(sources)}")
    cs = sources[0]
    return yaml.safe_dump({
        "apiVersion": cs["apiVersion"], "kind": "CatalogSource",
        "metadata": {"name": name, "namespace": "openshift-marketplace"},
        "spec": {"sourceType": "grpc", "image": cs["spec"]["image"],
                 "displayName": "Red Hat Operators (mirror)", "publisher": "Red Hat",
                 "grpcPodConfig": {"securityContextConfig": "restricted"}},
    }, sort_keys=False)


if __name__ == "__main__":
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    cmd, folder = sys.argv[1], sys.argv[2]
    if cmd == "registries-conf":
        print(registries_conf(folder))
    elif cmd == "digest-sources":
        print(digest_sources(folder))
    elif cmd == "catalog-source" and len(sys.argv) == 4:
        print(catalog_source(folder, sys.argv[3]), end="")
    else:
        sys.exit(__doc__)
