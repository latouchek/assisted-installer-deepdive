#!/usr/bin/env python3
"""Can an S3 service carry the applications of the lab? 23 checks (names, multipart, signed links, copy, rights, speed), about 15 to 40 s.

Run it in a pod of the cluster (python-312 and `pip install boto3 requests`), from environment variables fed by a Secret, never typed:
  EP  http://192.168.8.81:9000     B  a bucket made for the test     AK, SK  its key
It writes under the prefix t/ only, 1.1 GB at most, and deletes it at the end. Results of the filer: docs/18-compact-three-hosts.md.
"""
import os, sys, time, hashlib, io, concurrent.futures as cf, requests, boto3
from botocore.config import Config
from botocore.exceptions import ClientError
ep, b = os.environ["EP"], os.environ["B"]
C = lambda **k: Config(s3={"addressing_style": "path"}, retries={"max_attempts": 2}, max_pool_connections=32, **k)
def cl(ak=None, sk=None, **k): return boto3.client("s3", endpoint_url=ep, region_name="us-east-1", aws_access_key_id=ak or os.environ["AK"], aws_secret_access_key=sk or os.environ["SK"], config=C(**k))
s = cl(); P = "t/"
def T(n, f):
    t = time.time()
    try: r = f(); print(f"OK  {n} {r if r not in (None, True) else ''} [{time.time()-t:.2f}s]", flush=True)
    except Exception as e: print(f"KO  {n}: {type(e).__name__} {str(e)[:170]}", flush=True)
def eq(a, c): assert a == c, f"{str(a)[:80]} != {str(c)[:80]}"
def deny(f, *codes):
    try: f()
    except ClientError as e: return e.response["Error"]["Code"]
    raise AssertionError("accepted")
big = os.urandom(1 << 26); N = 16
def basic():
    s.put_object(Bucket=b, Key=P+"a.txt", Body=b"hello", Metadata={"m": "1"}, ContentType="text/plain"); r = s.get_object(Bucket=b, Key=P+"a.txt"); eq(r["Body"].read(), b"hello"); eq(r["Metadata"], {"m": "1"}); eq(r["ContentType"], "text/plain"); s.head_object(Bucket=b, Key=P+"a.txt"); s.head_bucket(Bucket=b)
def names():
    for k in ("é à ü.txt", "a b+c&d=e.txt", "x//y", "dir/", "deep/" * 30 + "f", "k" * 250):
        s.put_object(Bucket=b, Key=P+"n/"+k, Body=k.encode()[:20]); eq(s.get_object(Bucket=b, Key=P+"n/"+k)["Body"].read(), k.encode()[:20])
def conflict():
    s.put_object(Bucket=b, Key=P+"c/x", Body=b"1"); s.put_object(Bucket=b, Key=P+"c/x/y", Body=b"2"); eq(s.get_object(Bucket=b, Key=P+"c/x")["Body"].read(), b"1")
def longname(): s.put_object(Bucket=b, Key=P+"L"*600, Body=b"1")
def small():
    with cf.ThreadPoolExecutor(16) as p: list(p.map(lambda i: s.put_object(Bucket=b, Key=f"{P}s/{i:05d}", Body=b"x"*4096), range(1200)))
def listing():
    n = sum(len(x.get("Contents", [])) for x in s.get_paginator("list_objects_v2").paginate(Bucket=b, Prefix=P+"s/", PaginationConfig={"PageSize": 500})); eq(n, 1200)
    r = s.list_objects_v2(Bucket=b, Prefix=P, Delimiter="/"); assert {"Prefix": P+"s/"} in r["CommonPrefixes"]; s.list_objects(Bucket=b, Prefix=P+"s/", MaxKeys=5)
def sget():
    with cf.ThreadPoolExecutor(16) as p: list(p.map(lambda i: s.get_object(Bucket=b, Key=f"{P}s/{i:05d}")["Body"].read(), range(1200)))
def mput():
    t = time.time(); u = s.create_multipart_upload(Bucket=b, Key=P+"big")["UploadId"]
    with cf.ThreadPoolExecutor(4) as p: parts = list(p.map(lambda i: {"PartNumber": i, "ETag": s.upload_part(Bucket=b, Key=P+"big", UploadId=u, PartNumber=i, Body=big)["ETag"]}, range(1, N+1)))
    s.complete_multipart_upload(Bucket=b, Key=P+"big", UploadId=u, MultipartUpload={"Parts": parts}); return f"{N*len(big)/1e6/(time.time()-t):.0f} MB/s"
def mget():
    t = time.time(); L = len(big)
    def g(i): eq(s.get_object(Bucket=b, Key=P+"big", Range=f"bytes={i*L}-{(i+1)*L-1}")["Body"].read() == big, True)
    with cf.ThreadPoolExecutor(4) as p: list(p.map(g, range(N)))
    return f"{N*L/1e6/(time.time()-t):.0f} MB/s, content identical"
def abort():
    u = s.create_multipart_upload(Bucket=b, Key=P+"ab")["UploadId"]; s.upload_part(Bucket=b, Key=P+"ab", UploadId=u, PartNumber=1, Body=b"z"*6000000); eq(len(s.list_parts(Bucket=b, Key=P+"ab", UploadId=u)["Parts"]), 1)
    assert any(x["UploadId"] == u for x in s.list_multipart_uploads(Bucket=b).get("Uploads", [])); s.abort_multipart_upload(Bucket=b, Key=P+"ab", UploadId=u)
def managed(): s.upload_fileobj(io.BytesIO(big), b, P+"mg"); o = io.BytesIO(); s.download_fileobj(b, P+"mg", o); eq(o.getvalue() == big, True)
def copy(): s.copy_object(Bucket=b, Key=P+"a2", CopySource={"Bucket": b, "Key": P+"a.txt"}); eq(s.get_object(Bucket=b, Key=P+"a2")["Body"].read(), b"hello")
def presign():
    v = cl(signature_version="s3v4"); u = v.generate_presigned_url("get_object", {"Bucket": b, "Key": P+"a.txt"}, 60); r = requests.get(u); eq((r.status_code, r.content), (200, b"hello"))
    u = v.generate_presigned_url("put_object", {"Bucket": b, "Key": P+"pp"}, 60); eq(requests.put(u, data=b"p").status_code, 200)
    u = v.generate_presigned_url("get_object", {"Bucket": b, "Key": P+"a.txt", "ResponseContentDisposition": "attachment; filename=z"}, 1); time.sleep(3); eq(requests.get(u).status_code, 403)
def tag(): s.put_object_tagging(Bucket=b, Key=P+"a.txt", Tagging={"TagSet": [{"Key": "k", "Value": "v"}]}); eq(s.get_object_tagging(Bucket=b, Key=P+"a.txt")["TagSet"], [{"Key": "k", "Value": "v"}])
def cond(): return deny(lambda: s.put_object(Bucket=b, Key=P+"a.txt", Body=b"no", IfNoneMatch="*"))
def notfound(): eq(deny(lambda: s.get_object(Bucket=b, Key=P+"nope")), "NoSuchKey")
def lifecycle(): s.put_bucket_lifecycle_configuration(Bucket=b, LifecycleConfiguration={"Rules": [{"ID": "x", "Status": "Enabled", "Filter": {"Prefix": "zz/"}, "Expiration": {"Days": 1}}]}); s.delete_bucket_lifecycle(Bucket=b)
def cors(): s.put_bucket_cors(Bucket=b, CORSConfiguration={"CORSRules": [{"AllowedMethods": ["GET"], "AllowedOrigins": ["*"]}]}); s.delete_bucket_cors(Bucket=b)
def policy(): return deny(lambda: s.get_bucket_policy(Bucket=b))
def anon(): eq(requests.get(f"{ep}/{b}/{P}a.txt", verify=False).status_code, 403)
def badkey(): return deny(lambda: cl(sk="x"*40).list_objects_v2(Bucket=b))
def mk(): return deny(lambda: s.create_bucket(Bucket="lab-s3-test-2"))
def clean():
    n = 0
    for x in s.get_paginator("list_objects_v2").paginate(Bucket=b, Prefix=P):
        k = [{"Key": o["Key"]} for o in x.get("Contents", [])]
        if k: r = s.delete_objects(Bucket=b, Delete={"Objects": k}); n += len(r.get("Deleted", [])); eq(r.get("Errors", []), [])
    eq(s.list_objects_v2(Bucket=b, Prefix=P)["KeyCount"], 0); return f"{n} deleted"
for n, f in [("put, get, head, metadata", basic), ("unusual names", names), ("a key and a key under it (x, x/y)", conflict), ("name of 600 characters", longname), ("1200 small writes", small), ("listing, pages, delimiter", listing), ("1200 small reads", sget), ("multipart write 1 GB", mput), ("range reads 1 GB", mget), ("multipart list and abort", abort), ("managed upload and download", managed), ("copy", copy), ("signed links GET, PUT, expiry", presign), ("tags", tag), ("write only if absent", cond), ("missing object", notfound), ("lifecycle rules", lifecycle), ("CORS", cors), ("bucket policy read", policy), ("without key refused", anon), ("wrong secret refused", badkey), ("bucket creation by client refused", mk), ("bulk delete", clean)]: T(n, f)
