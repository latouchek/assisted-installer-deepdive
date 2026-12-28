"""Any model, any source: from Hugging Face to an OpenAI-compatible endpoint on OpenShift AI (README part 23).

A Kubeflow Pipelines v2 pipeline for the pipeline server of OpenShift AI. Given a model of Hugging Face that is not
in the catalog of OpenShift AI, it checks it, brings it into the platform in two ways, and serves it from three
sources with the same runtime (vLLM CPU), then tests and compares the three endpoints:

    inspect-model --+-----------------------------------> deploy (hf://)  --> test --+
                    +--> copy-to-s3 --+-----------------> deploy (s3://)  --> test --+--> compare
                                      +--> package-oci -> deploy (oci://) --> test --+
                                                     +-> register-model (model registry of OpenShift AI)

1. inspect-model  model card and files through the Hugging Face API; pins the revision (commit) used by every
                  later step; refuses what the platform should not run: gated or private model, no safetensors
                  (pickle files can run code), code to run (trust_remote_code), too big for the CPUs of the lab.
                  Chooses the task from the architecture: chat (a generative model) or embeddings.
2. copy-to-s3     only the files the runtime needs, into the bucket of the project (models/<name>/<revision>/),
                  with a manifest.json: source, revision, licence, SHA-256 of every file. The governed copy: it
                  no longer depends on Hugging Face, it is what a disconnected cluster would use.
3. package-oci    the same files as an OCI image (a "modelcar": the files under /models), built by OpenShift
                  Builds and pushed into the internal registry, tagged <name>-<revision>, served by its digest.
                  A model becomes an image: versioned, signed, mirrored and cached like any other.
4. deploy (x3)    one InferenceService per source, same runtime, same arguments, only the storage differs:
                    hf://<org>/<model>:<revision>    downloaded from Hugging Face at each start
                    s3 connection + path             downloaded from the bucket at each start
                    oci://<registry>/<image>@<digest> pulled as an image, cached by the node
                  Measures the time until Ready.
5. test (x3)      the OpenAI API of each endpoint: /v1/models, then a chat completion (or an embedding):
                  latency, tokens per second, the answer.
6. compare        one table: source, URI, time to Ready, latency, tokens per second, answer.
7. register-model the model registry of OpenShift AI (policy sno-rhoai-model-registry): the model, a version per
                  revision, the copy in the bucket as its artifact; the dashboard deploys a version from there.

Compile:  python3 serve_any_model.py   -> serve_any_model.yaml (run.sh uploads it; or "Import pipeline" in the
          dashboard). Needs pip install kfp==2.18.3 kfp-kubernetes.
"""
from typing import NamedTuple

from kfp import compiler, dsl, kubernetes

# Built on the spoke by builds.yaml (Python 3.12 + kfp, huggingface_hub, boto3, requests), pulled from the internal
# registry: the steps start without installing anything.
BASE_IMAGE = "image-registry.openshift-image-registry.svc:5000/model-serving/model-pipeline-base:latest"
S3_SECRET = "s3-model-serving"  # the S3 connection of the project (s3-connection-job.yaml)
S3_ENV = {k: k for k in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_S3_ENDPOINT", "AWS_S3_BUCKET")}


@dsl.component(base_image=BASE_IMAGE, install_kfp_package=False)
def inspect_model(model_id: str, revision: str, name: str, max_size_gb: float,
                  card: dsl.Output[dsl.Markdown]) -> NamedTuple("Model", commit=str, name=str, task=str,
                                                                files=list, max_model_len=int):
    """Model card, files and configuration from Hugging Face; checks; the revision pinned to a commit."""
    import json
    import re
    from collections import namedtuple

    from huggingface_hub import HfApi, hf_hub_download

    api = HfApi()
    info = api.model_info(model_id, revision=revision, files_metadata=True)
    commit = info.sha
    files = {s.rfilename: (s.size or 0) for s in info.siblings}
    config = json.load(open(hf_hub_download(model_id, "config.json", revision=commit)))
    architectures = config.get("architectures") or []
    licence = getattr(info.card_data, "license", None)

    # The files the runtime needs: configuration, tokenizer, chat template, weights in safetensors, and the pooling
    # of a sentence-transformers model (1_Pooling/config.json: without it vLLM pools an embedding model its own way).
    # Not the other formats (ONNX, GGUF, pickle), the training logs, the README of the repository.
    keep = re.compile(r"^(1_Pooling/config\.json|[^/]+\.(json|safetensors|txt|model|jinja|tiktoken))$")
    selected = sorted(f for f in files if keep.match(f)
                      and not f.startswith(("training_", "trainer_")) and not f.endswith("_results.json"))
    weights = sum(files[f] for f in selected if f.endswith(".safetensors"))
    total = sum(files.values())

    generative = any(a.endswith(("ForCausalLM", "ForConditionalGeneration")) for a in architectures)
    task = "chat" if generative else "embeddings"
    # The context the model was trained for, capped: on CPU the KV cache of a long context costs memory
    max_model_len = int(min(config.get("max_position_embeddings") or 4096, 4096 if generative else 512))
    if not name:
        name = re.sub(r"[^a-z0-9]+", "-", model_id.split("/")[-1].lower()).strip("-")[:30].strip("-")

    checks = [
        ("public model, no licence to accept", not info.gated and not info.private,
         f"gated={info.gated} private={info.private}"),
        ("weights in safetensors (no pickle: it can run code)", weights > 0,
         f"{weights / 1e9:.2f} GB of safetensors"),
        ("no code to run (trust_remote_code)", "auto_map" not in config,
         "auto_map in config.json" if "auto_map" in config else "standard architecture"),
        (f"fits the CPUs of the lab (at most {max_size_gb} GB)", 0 < weights <= max_size_gb * 1e9,
         f"{weights / 1e9:.2f} GB"),
        ("a licence is declared", bool(licence), licence or "none"),
    ]
    rows = "\n".join(f"| {'OK' if ok else 'FAILED'} | {what} | {detail} |" for what, ok, detail in checks)
    with open(card.path, "w") as f:
        f.write(f"""# {model_id}

| | |
| --- | --- |
| Source | https://huggingface.co/{model_id} |
| Revision asked / pinned | `{revision}` / `{commit}` |
| Licence | {licence} |
| Architecture | {", ".join(architectures)} ({config.get("model_type")}) |
| Parameters | {(info.safetensors.total if info.safetensors else 0) / 1e6:.0f} M |
| Task | {task} |
| Context served | {max_model_len} tokens |
| Repository | {len(files)} files, {total / 1e9:.2f} GB |
| Kept for serving | {len(selected)} files, {sum(files[f] for f in selected) / 1e9:.2f} GB |
| Name of the deployments | `{name}-hf`, `{name}-s3`, `{name}-oci` |

## Checks

| Result | Check | Detail |
| --- | --- | --- |
{rows}

## Files kept

{chr(10).join(f"- `{f}` ({files[f]:,} bytes)" for f in selected)}
""")
    print(open(card.path).read())
    # A licence is shown, not enforced: the other checks stop the pipeline
    failed = [what for what, ok, _ in checks[:4] if not ok]
    if failed:
        raise SystemExit(f"{model_id} refused: {'; '.join(failed)}")
    Model = namedtuple("Model", ["commit", "name", "task", "files", "max_model_len"])
    return Model(commit, name, task, selected, max_model_len)


@dsl.component(base_image=BASE_IMAGE, install_kfp_package=False)
def copy_to_s3(model_id: str, commit: str, name: str, files: list,
               report: dsl.Output[dsl.Markdown]) -> NamedTuple("Copy", path=str, size=int):
    """The files kept, from Hugging Face into the bucket, with a manifest of checksums. A file already in the bucket
    with the same checksum is not sent again."""
    import datetime
    import hashlib
    import json
    import os
    from collections import namedtuple

    import boto3
    from botocore.exceptions import ClientError
    from huggingface_hub import hf_hub_download

    s3 = boto3.client("s3", endpoint_url=os.environ["AWS_S3_ENDPOINT"], region_name="us-east-1")
    bucket = os.environ["AWS_S3_BUCKET"]
    path = f"models/{name}/{commit[:12]}"
    manifest = {"source": f"https://huggingface.co/{model_id}", "model": model_id, "revision": commit,
                "copied": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"), "files": {}}
    lines, size = [], 0
    for rel in files:
        local = hf_hub_download(model_id, rel, revision=commit, local_dir="/tmp/model")
        digest = hashlib.sha256()
        with open(local, "rb") as f:
            for block in iter(lambda: f.read(1 << 20), b""):
                digest.update(block)
        sha = digest.hexdigest()
        length = os.path.getsize(local)
        key = f"{path}/{rel}"
        try:
            same = s3.head_object(Bucket=bucket, Key=key).get("Metadata", {}).get("sha256") == sha
        except ClientError:
            same = False
        if not same:
            s3.upload_file(local, bucket, key, ExtraArgs={"Metadata": {"sha256": sha}})
        manifest["files"][rel] = {"bytes": length, "sha256": sha}
        lines.append(f"| `{rel}` | {length:,} | `{sha[:16]}...` | {'already there' if same else 'copied'} |")
        size += length
        os.remove(local)
    s3.put_object(Bucket=bucket, Key=f"{path}/manifest.json", Body=json.dumps(manifest, indent=2).encode())
    with open(report.path, "w") as f:
        f.write(f"# Copy into the platform\n\n`s3://{bucket}/{path}/` ({size / 1e9:.2f} GB, from revision "
                f"`{commit}`)\n\n| File | Bytes | SHA-256 | |\n| --- | --- | --- | --- |\n" + "\n".join(lines) +
                "\n\n`manifest.json` in the same folder records the source, the revision and the checksums.\n")
    print(open(report.path).read())
    return namedtuple("Copy", ["path", "size"])(path, size)


@dsl.component(base_image=BASE_IMAGE, install_kfp_package=False)
def package_oci(model_id: str, commit: str, name: str, path: str,
                report: dsl.Output[dsl.Markdown]) -> NamedTuple("Image", uri=str):
    """The files of the bucket as a modelcar image, built by OpenShift Builds (BuildConfig modelcar, binary input),
    pushed into the internal registry, tagged <name>-<revision>. Returns the oci:// URI with the digest."""
    import os
    import tarfile
    import time
    from collections import namedtuple

    import boto3
    import requests

    ns = open("/var/run/secrets/kubernetes.io/serviceaccount/namespace").read()
    token = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read()
    k8s = requests.Session()
    k8s.headers["Authorization"] = f"Bearer {token}"
    k8s.verify = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    # The launcher of the pipeline server sets a CA bundle in the environment of the step, which requests prefers to
    # session.verify: ignore the environment for the calls to the Kubernetes API (CA of the service account, no proxy)
    k8s.trust_env = False
    api = "https://kubernetes.default.svc"

    s3 = boto3.client("s3", endpoint_url=os.environ["AWS_S3_ENDPOINT"], region_name="us-east-1")
    bucket = os.environ["AWS_S3_BUCKET"]
    os.makedirs("/tmp/ctx/models", exist_ok=True)
    pages = s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=path + "/")
    for obj in (o for page in pages for o in page.get("Contents", [])):
        target = os.path.join("/tmp/ctx/models", obj["Key"][len(path) + 1:])
        os.makedirs(os.path.dirname(target), exist_ok=True)
        s3.download_file(bucket, obj["Key"], target)
    # ubi-micro: the smallest UBI image that still has a shell, which KServe needs to link /models into the pod
    with open("/tmp/ctx/Dockerfile", "w") as f:
        f.write(f"""FROM registry.access.redhat.com/ubi9/ubi-micro:latest
LABEL org.opencontainers.image.title="{name}" \\
      org.opencontainers.image.source="https://huggingface.co/{model_id}" \\
      org.opencontainers.image.revision="{commit}" \\
      io.huggingface.model="{model_id}"
COPY --chown=0:0 models/ /models/
USER 1001
""")
    with tarfile.open("/tmp/context.tar", "w") as tar:
        tar.add("/tmp/ctx", arcname=".")
    for root, _, names in os.walk("/tmp/ctx", topdown=False):  # free the space before the upload
        for n in names:
            os.remove(os.path.join(root, n))

    with open("/tmp/context.tar", "rb") as body:
        r = k8s.post(f"{api}/apis/build.openshift.io/v1/namespaces/{ns}/buildconfigs/modelcar/instantiatebinary",
                     data=body, headers={"Content-Type": "application/octet-stream"}, timeout=1800)
    r.raise_for_status()
    build = r.json()["metadata"]["name"]
    print(f"build {build} started")
    started = time.time()
    while True:
        b = k8s.get(f"{api}/apis/build.openshift.io/v1/namespaces/{ns}/builds/{build}").json()
        phase = b["status"]["phase"]
        if phase == "Complete":
            break
        if phase in ("Failed", "Error", "Cancelled") or time.time() - started > 1800:
            log = k8s.get(f"{api}/apis/build.openshift.io/v1/namespaces/{ns}/builds/{build}/log").text
            raise SystemExit(f"build {build}: {phase}\n{log[-3000:]}")
        time.sleep(10)
    digest = b["status"]["output"]["to"]["imageDigest"]
    seconds = time.time() - started

    tag = f"{name}-{commit[:12]}"
    url = f"{api}/apis/image.openshift.io/v1/namespaces/{ns}/imagestreamtags/modelcar:{tag}"
    k8s.delete(url)
    istag = {"apiVersion": "image.openshift.io/v1", "kind": "ImageStreamTag", "metadata": {"name": f"modelcar:{tag}"},
             "tag": {"from": {"kind": "ImageStreamImage", "name": f"modelcar@{digest}"}}}
    k8s.post(f"{api}/apis/image.openshift.io/v1/namespaces/{ns}/imagestreamtags", json=istag).raise_for_status()

    image = f"image-registry.openshift-image-registry.svc:5000/{ns}/modelcar"
    uri = f"oci://{image}@{digest}"
    with open(report.path, "w") as f:
        f.write(f"""# The model as an OCI image (modelcar)

| | |
| --- | --- |
| Build | `{build}` ({seconds:.0f} s) |
| Image | `{image}:{tag}` |
| Digest | `{digest}` |
| URI served | `{uri}` |
| Content | the files of `s3://{bucket}/{path}/` under `/models`, on `ubi9/ubi-micro` |

The image can be signed, scanned, mirrored to a disconnected registry and is cached by the node like any other.
""")
    print(open(report.path).read())
    return namedtuple("Image", ["uri"])(uri)


@dsl.component(base_image=BASE_IMAGE, install_kfp_package=False)
def register_model(model_id: str, commit: str, name: str, task: str, path: str, oci_uri: str, registry_url: str,
                   report: dsl.Output[dsl.Markdown]):
    """The model in the model registry of OpenShift AI: a registered model per Hugging Face model, a version per
    revision, the copy in the bucket as its artifact (the dashboard deploys it with the S3 connection of the project),
    the image and the Hugging Face URI as properties. Idempotent: an existing model or version is reused. Skipped on a
    cluster without a registry."""
    import os
    import urllib.parse

    import requests

    if not registry_url:
        with open(report.path, "w") as f:
            f.write("# Model registry\n\nNo registry (parameter registry_url empty): skipped.\n")
        print("no model registry: skipped")
        return
    # Through the Route of the registry, as the dashboard: the NetworkPolicy of the operator lets the ingress and the
    # namespaces of OpenShift AI reach its Service, not a data science project. The Route is signed by the ingress CA
    # (in the ca.crt of the service account); kube-rbac-proxy checks the token (Role registry-user-<registry>).
    api = registry_url.rstrip("/") + "/api/model_registry/v1alpha3"
    reg = requests.Session()
    reg.trust_env = False      # the CA bundle of the launcher would replace the one below
    reg.verify = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    reg.headers["Authorization"] = "Bearer " + open("/var/run/secrets/kubernetes.io/serviceaccount/token").read()

    def props(**kv):
        return {k: {"string_value": str(v), "metadataType": "MetadataStringValue"} for k, v in kv.items()}

    def find(kind, **params):
        r = reg.get(f"{api}/{kind}", params=params, timeout=30)
        if r.status_code == 404:
            return None
        r.raise_for_status()
        return r.json()

    def create(kind, body):
        r = reg.post(f"{api}/{kind}", json=body, timeout=30)
        if not r.ok:
            raise SystemExit(f"POST {kind}: {r.status_code} {r.text[:500]}")
        return r.json()

    ns = open("/var/run/secrets/kubernetes.io/serviceaccount/namespace").read()
    bucket = os.environ["AWS_S3_BUCKET"]
    endpoint = os.environ["AWS_S3_ENDPOINT"]
    model = find("registered_model", name=name) or create("registered_models", {
        "name": name, "owner": f"pipeline serve-any-model ({ns})",
        "description": f"{model_id} of Hugging Face, checked and copied by the pipeline serve-any-model",
        "customProperties": props(source=f"https://huggingface.co/{model_id}", task=task)})
    version_name = commit[:12]
    version = find("model_version", name=version_name, parentResourceId=model["id"]) or create("model_versions", {
        "name": version_name, "registeredModelId": model["id"], "author": f"pipeline serve-any-model ({ns})",
        "description": f"Revision {commit} of {model_id}",
        "customProperties": props(revision=commit, manifest=f"s3://{bucket}/{path}/manifest.json",
                                  oci_image=oci_uri, huggingface_uri=f"hf://{model_id}:{commit}")})
    # The URI form the dashboard maps to the S3 connection of the project (same endpoint, bucket and region)
    uri = (f"s3://{bucket}/{path}?" +
           urllib.parse.urlencode({"endpoint": endpoint, "defaultRegion": "us-east-1"}))
    artifacts = reg.get(f"{api}/model_versions/{version['id']}/artifacts", timeout=30).json().get("items", [])
    artifact = next((a for a in artifacts if a.get("uri") == uri), None) or create(
        f"model_versions/{version['id']}/artifacts", {
            "artifactType": "model-artifact", "name": f"{name}-{version_name}", "uri": uri,
            "modelFormatName": "vLLM", "modelFormatVersion": "1", "storageKey": "s3-model-serving",
            "storagePath": path, "description": "The copy in the bucket of the project (SHA-256 in manifest.json)"})
    with open(report.path, "w") as f:
        f.write(f"""# Model registry

| | |
| --- | --- |
| Registered model | `{model['name']}` (id {model['id']}) |
| Version | `{version['name']}` (id {version['id']}), revision `{commit}` |
| Artifact | `{artifact['uri']}` |
| Also | image `{oci_uri}`, `hf://{model_id}:{commit}` (properties of the version) |

In the dashboard: AI hub > Models > Registry > `{model['name']}` > version `{version['name']}` > Deploy.
""")
    print(open(report.path).read())


@dsl.component(base_image=BASE_IMAGE, install_kfp_package=False)
def deploy_model(model_id: str, commit: str, name: str, source: str, location: str, task: str,
                 max_model_len: int, cores: str, omp_bind: str) -> NamedTuple("Deployment", isvc=str, uri=str, url=str,
                                                               ready_seconds=float):
    """One InferenceService (runtime vllm-cpu, RawDeployment, exposed by a Route) for one source; replaces the one
    of a previous run, then waits until it is Ready. Same runtime and arguments for every source."""
    import time
    from collections import namedtuple

    import requests
    from requests.adapters import HTTPAdapter
    from urllib3.util.retry import Retry

    ns = open("/var/run/secrets/kubernetes.io/serviceaccount/namespace").read()
    token = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read()
    k8s = requests.Session()
    k8s.headers["Authorization"] = f"Bearer {token}"
    k8s.verify = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    # The launcher of the pipeline server sets a CA bundle in the environment of the step, which requests prefers to
    # session.verify: ignore the environment for the calls to the Kubernetes API (CA of the service account, no proxy)
    k8s.trust_env = False
    # The API or a webhook of KServe can be away for a moment (a controller that restarts, a busy disk of etcd)
    k8s.mount("https://", HTTPAdapter(max_retries=Retry(total=8, backoff_factor=1, allowed_methods=None,
                                                        status_forcelist=[500, 502, 503, 504], raise_on_status=False)))
    base = f"https://kubernetes.default.svc/apis/serving.kserve.io/v1beta1/namespaces/{ns}/inferenceservices"

    isvc = f"{name}-{source}"
    if source == "hf":
        uri = f"hf://{model_id}:{commit}"
        storage = {"storageUri": uri}
    elif source == "s3":
        uri = f"s3 connection {location}"
        storage = {"storage": {"key": "s3-model-serving", "path": location}}
    else:
        uri = location
        storage = {"storageUri": uri}

    args = [f"--max-model-len={max_model_len}"]
    # bfloat16 on CPUs with AVX-512 BF16 (the node of the lab) for a generative model; float32 for an encoder
    args += ["--dtype=bfloat16"] if task == "chat" else ["--dtype=float32"]
    # On CPU this is the share of the container memory vLLM reserves for the KV cache, checked against what is free
    # once the process runs: half of 6 GiB for a chat model; an embedding model has almost no cache to keep
    args += ["--gpu-memory-utilization=0.5"] if task == "chat" else ["--gpu-memory-utilization=0.25"]
    labels = {"opendatahub.io/dashboard": "true",
              "opendatahub.io/genai-asset": "true",           # listed in Gen AI Studio > AI asset endpoints
              "networking.kserve.io/visibility": "exposed",   # a Route: reachable from outside the cluster
              "app.kubernetes.io/part-of": "model-serving-demo",
              "model-serving.lab/source": source}
    body = {
        "apiVersion": "serving.kserve.io/v1beta1", "kind": "InferenceService",
        "metadata": {"name": isvc, "namespace": ns, "labels": labels, "annotations": {
            "openshift.io/display-name": f"{model_id.split('/')[-1]} ({source})",
            "openshift.io/description": f"{model_id} at revision {commit[:12]}, from {uri}",
            "opendatahub.io/genai-use-case": f"{task} - {model_id} served from {source}",
            "serving.kserve.io/deploymentMode": "RawDeployment",
            "model-serving.lab/huggingface-model": model_id,
            "model-serving.lab/huggingface-revision": commit}},
        "spec": {"predictor": {
            "minReplicas": 1, "maxReplicas": 1,
            # One node: stop the old pod before starting the new one
            "deploymentStrategy": {"type": "Recreate"},
            "model": {"runtime": "vllm-cpu", "modelFormat": {"name": "vLLM"}, "args": args,
                      # Each deployment on its own cores: three vLLM side by side do not fight for the same ones
                      # On a cluster of several nodes the cores of the node are not known here: "nobind", 4 threads
                      "env": [{"name": "VLLM_CPU_OMP_THREADS_BIND", "value": omp_bind or cores}]
                             + ([{"name": "OMP_NUM_THREADS", "value": "4"}] if omp_bind == "nobind" else []),
                      # A chat model of a few hundred million parameters, or an embedding model (smaller, no KV
                      # cache to speak of): the requests are what it needs idle, the limits what it may burst to
                      "resources": {"requests": {"cpu": "500m", "memory": "3Gi"},
                                    "limits": {"cpu": "4", "memory": "6Gi"}} if task == "chat" else
                                   {"requests": {"cpu": "250m", "memory": "2Gi"},
                                    "limits": {"cpu": "2", "memory": "6Gi"}},
                      **storage}}}}

    # A new deployment for each run: the time until Ready is the one of a start from this source
    if k8s.get(f"{base}/{isvc}").status_code == 200:
        k8s.delete(f"{base}/{isvc}").raise_for_status()
        while k8s.get(f"{base}/{isvc}").status_code != 404:
            time.sleep(3)
        print(f"previous {isvc} deleted")
    started = time.time()
    created = k8s.post(base, json=body)
    if created.status_code != 409:      # already there: a first try did create it, its answer was lost
        created.raise_for_status()
    print(f"{isvc} created from {uri}")
    status = {}
    while time.time() - started < 1800:
        status = k8s.get(f"{base}/{isvc}").json().get("status", {})
        ready = {c["type"]: c for c in status.get("conditions", [])}.get("Ready", {})
        if ready.get("status") == "True":
            break
        time.sleep(5)
    else:
        pods = k8s.get(f"https://kubernetes.default.svc/api/v1/namespaces/{ns}/pods",
                       params={"labelSelector": f"serving.kserve.io/inferenceservice={isvc}"}).json()
        for p in pods.get("items", []):
            for c in p["status"].get("initContainerStatuses", []) + p["status"].get("containerStatuses", []):
                print(p["metadata"]["name"], c["name"], c.get("state"))
        raise SystemExit(f"{isvc} not Ready after 30 minutes: {status.get('conditions')}")
    seconds = time.time() - started
    print(f"{isvc} Ready in {seconds:.0f} s at {status.get('url')}")
    return namedtuple("Deployment", ["isvc", "uri", "url", "ready_seconds"])(isvc, uri, status.get("url", ""),
                                                                              round(seconds, 1))


@dsl.component(base_image=BASE_IMAGE, install_kfp_package=False)
def test_model(isvc: str, source: str, uri: str, url: str, ready_seconds: float, task: str, question: str,
               metrics: dsl.Output[dsl.Metrics]) -> str:
    """The OpenAI API of the endpoint: the model it serves, then one question (twice: the second is the warm
    figure) or one embedding. Returns a JSON summary for the comparison."""
    import json
    import time

    import requests
    from requests.adapters import HTTPAdapter
    from urllib3.util.retry import Retry

    # Through the Route, as a client does: OpenShift AI writes a NetworkPolicy that lets only the router reach a model with
    # a Route. The CA of the Routes is in the CA file of the service account. The router needs a moment after Ready
    web = requests.Session()
    web.verify = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    web.trust_env = False
    web.mount("https://", HTTPAdapter(max_retries=Retry(total=8, backoff_factor=1, allowed_methods=None,
                                                        status_forcelist=[502, 503, 504])))
    endpoint = f"{url}/v1"
    served = [m["id"] for m in web.get(f"{endpoint}/models", timeout=30).json()["data"]]
    result = {"source": source, "isvc": isvc, "uri": uri, "url": url, "ready_seconds": ready_seconds,
              "served": served}
    if task == "chat":
        for attempt in ("cold", "warm"):
            started = time.time()
            r = web.post(f"{endpoint}/chat/completions", timeout=300, json={
                "model": isvc, "messages": [{"role": "user", "content": question}],
                "max_tokens": 128, "temperature": 0})
            r.raise_for_status()
            seconds = time.time() - started
            body = r.json()
            tokens = body["usage"]["completion_tokens"]
            result[f"{attempt}_seconds"] = round(seconds, 2)
        result["tokens"] = tokens
        result["tokens_per_second"] = round(tokens / seconds, 1)
        result["answer"] = body["choices"][0]["message"]["content"].strip()
    else:
        started = time.time()
        r = web.post(f"{endpoint}/embeddings", timeout=120, json={"model": isvc, "input": question})
        r.raise_for_status()
        result["warm_seconds"] = round(time.time() - started, 2)
        result["answer"] = f"vector of {len(r.json()['data'][0]['embedding'])} dimensions"
    for key in ("ready_seconds", "cold_seconds", "warm_seconds", "tokens_per_second"):
        if key in result:
            metrics.log_metric(key, result[key])
    print(json.dumps(result, indent=2))
    return json.dumps(result)


@dsl.component(base_image=BASE_IMAGE, install_kfp_package=False)
def compare(model_id: str, commit: str, question: str, hf: str, s3: str, oci: str,
            report: dsl.Output[dsl.Markdown]):
    """One table for the three sources."""
    import json

    rows = [json.loads(x) for x in (hf, s3, oci)]
    names = {"hf": "Hugging Face, at each start", "s3": "bucket of the platform", "oci": "image of the registry"}
    table = "\n".join(
        f"| {names[r['source']]} | `{r['isvc']}` | `{r['uri'][:70]}{'...' if len(r['uri']) > 70 else ''}` | "
        f"{r['ready_seconds']:.0f} s | {r.get('warm_seconds', '')} s | {r.get('tokens_per_second', '')} | "
        f"{r['url']} |" for r in rows)
    answers = "\n\n".join(f"**{r['isvc']}**: {r['answer']}" for r in rows)
    with open(report.path, "w") as f:
        f.write(f"""# {model_id} served from three sources

Revision `{commit}`, runtime vLLM CPU, same arguments: only the storage differs.

| Source | Deployment | URI | Time to Ready | Answer (warm) | Tokens/s | External URL |
| --- | --- | --- | --- | --- | --- | --- |
{table}

Question: *{question}*

{answers}
""")
    print(open(report.path).read())


@dsl.pipeline(name="serve-any-model",
              description="A model of Hugging Face outside the catalog: checked, copied into the platform (S3), "
                          "packaged as an OCI image, served by vLLM from hf://, s3:// and oci://, tested, compared.")
def serve_any_model(model_id: str = "HuggingFaceTB/SmolLM2-360M-Instruct",
                    revision: str = "main",
                    name: str = "",
                    question: str = "In two sentences, what is Kubernetes?",
                    max_size_gb: float = 4.0,
                    registry_url: str = "",
                    omp_bind: str = ""):
    model = inspect_model(model_id=model_id, revision=revision, name=name, max_size_gb=max_size_gb)
    model.set_display_name("inspect-model")
    commit, short, task = model.outputs["commit"], model.outputs["name"], model.outputs["task"]
    length = model.outputs["max_model_len"]

    copy = copy_to_s3(model_id=model_id, commit=commit, name=short, files=model.outputs["files"])
    copy.set_display_name("copy-to-s3")
    package = package_oci(model_id=model_id, commit=commit, name=short, path=copy.outputs["path"])
    package.set_display_name("package-oci")
    register = register_model(model_id=model_id, commit=commit, name=short, task=task, path=copy.outputs["path"],
                              oci_uri=package.outputs["uri"], registry_url=registry_url)
    register.set_display_name("register-model")
    kubernetes.use_secret_as_env(register, secret_name=S3_SECRET, secret_key_to_env=S3_ENV)
    for task_ in (copy, package):
        kubernetes.use_secret_as_env(task_, secret_name=S3_SECRET, secret_key_to_env=S3_ENV)
        # A request as small as the work is idle most of the time (waiting for the network or the build): without
        # it the request is the limit, and these steps keep 2 CPU from the deployments
        task_.set_cpu_request("250m").set_cpu_limit("2").set_memory_request("1Gi").set_memory_limit("4Gi")

    results, steps = {}, [model, copy, package, register]
    for source, location, cores in (("hf", "", "16-19"),
                                    ("s3", copy.outputs["path"], "20-23"),
                                    ("oci", package.outputs["uri"], "24-27")):
        deploy = deploy_model(model_id=model_id, commit=commit, name=short, source=source, location=location,
                              task=task, max_model_len=length, cores=cores, omp_bind=omp_bind)
        deploy.set_display_name(f"deploy-from-{source}")
        test = test_model(isvc=deploy.outputs["isvc"], source=source, uri=deploy.outputs["uri"],
                          url=deploy.outputs["url"], ready_seconds=deploy.outputs["ready_seconds"], task=task,
                          question=question)
        test.set_display_name(f"test-{source}")
        steps += [deploy, test]
        results[source] = test.outputs["Output"]
    summary = compare(model_id=model_id, commit=commit, question=question, **results)
    summary.set_display_name("compare")

    # Every run deploys again and measures again: nothing taken from the cache of the pipeline server
    for task_ in steps + [summary]:
        task_.set_caching_options(False)


if __name__ == "__main__":
    compiler.Compiler().compile(serve_any_model, __file__.replace(".py", ".yaml"))
