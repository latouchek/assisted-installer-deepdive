#!/usr/bin/env bash
# Image server of the lab: nginx (UBI image, Quadlet airgap-images) on port 80 of this host, serving
# $AIRGAP_DIR/images with the tree of mirror.openshift.com: http://$IMAGES_HOST/pub/openshift-v4/x86_64/dependencies/rhcos/...
# Downloads the RHCOS live ISOs of RHCOS_ISOS and checks them against sha256sum.txt. Idempotent.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ -f "$HERE/../config/local.env" ] && source "$HERE/../config/local.env"
source "$HERE/airgap.env"
R=$AIRGAP_DIR/images/pub/openshift-v4/x86_64/dependencies/rhcos
for rel in $RHCOS_ISOS; do
  d=$R/$rel; f=rhcos-${rel#*/}-x86_64-live-iso.x86_64.iso; mkdir -p "$d"
  ( cd "$d"
    curl -fsSL --retry 5 -o sha256sum.txt "https://mirror.openshift.com/pub/openshift-v4/x86_64/dependencies/rhcos/$rel/sha256sum.txt"
    if [ -s "$f" ] && grep " $f\$" sha256sum.txt | sha256sum -c --quiet - 2>/dev/null; then echo "$rel: $f present"
    else
      echo "$rel: downloading $f"
      curl -fsSL --retry 5 --connect-timeout 60 -o "$f" "https://mirror.openshift.com/pub/openshift-v4/x86_64/dependencies/rhcos/$rel/$f"
      grep " $f\$" sha256sum.txt | sha256sum -c -
    fi )
done
# SCOS (OKD): same tree as rhcos.mirror.openshift.com, checked against the meta.json of the build
for b in ${SCOS_ISOS:-}; do
  d=$AIRGAP_DIR/images/art/storage/prod/streams/c10s/builds/$b/x86_64; f=scos-$b-live-iso.x86_64.iso; mkdir -p "$d"
  ( cd "$d"
    u=https://rhcos.mirror.openshift.com/art/storage/prod/streams/c10s/builds/$b/x86_64
    curl -fsSL --retry 5 -o meta.json "$u/meta.json"
    sum=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["images"]["live-iso"]["sha256"])' meta.json)
    if [ -s "$f" ] && echo "$sum  $f" | sha256sum -c --quiet - 2>/dev/null; then echo "SCOS $b: $f present"
    else
      echo "SCOS $b: downloading $f"
      curl -fsSL --retry 5 --connect-timeout 60 -o "$f" "$u/$f"
      echo "$sum  $f" | sha256sum -c -
    fi )
done
chmod -R a+rX "$AIRGAP_DIR/images"
U=/etc/containers/systemd/airgap-images.container
cat > "$U.new" <<UNIT
# RHCOS images of the air-gapped lab, served at http://$IMAGES_HOST/pub/openshift-v4/... (airgap/setup-images.sh)
[Unit]
Description=Air-gapped lab: RHCOS image server (nginx)
Wants=network-online.target
After=network-online.target

[Container]
ContainerName=airgap-images
Image=registry.access.redhat.com/ubi9/nginx-124:latest
PublishPort=80:8080
Volume=$AIRGAP_DIR/images:/opt/app-root/src:ro,Z
Exec=nginx -g "daemon off;"

[Service]
Restart=always

[Install]
WantedBy=multi-user.target
UNIT
if cmp -s "$U.new" "$U"; then rm -f "$U.new"; else mv "$U.new" "$U"; systemctl daemon-reload; systemctl restart airgap-images.service; fi
systemctl start airgap-images.service
echo ok > "$AIRGAP_DIR/images/healthz"
for _ in $(seq 1 12); do [ "$(curl -s -m 5 "http://$AIRGAP_HOST_IP/healthz" || true)" = ok ] && break; sleep 5; done
echo "Image server: http://$IMAGES_HOST ($(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$AIRGAP_HOST_IP/healthz" || true))"
