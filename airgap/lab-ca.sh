#!/usr/bin/env bash
# CA of the air-gapped lab and the certificate of the mirror registry, in $AIRGAP_DIR/ca:
#   lab-ca.pem / lab-ca.key     CA (10 years) trusted by the hosts and the clusters
#   registry.crt / registry.key certificate of $REGISTRY_HOST signed by it (825 days)
# The CA that mirror-registry generates has no subjectKeyIdentifier and its server certificate no
# authorityKeyIdentifier: strict X.509 clients (Python 3.14+, others) refuse them. Idempotent: an existing CA is
# kept, the server certificate is only issued again with --renew.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ -f "$HERE/../config/local.env" ] && source "$HERE/../config/local.env"
source "$HERE/airgap.env"
D=$AIRGAP_DIR/ca
mkdir -p "$D" && cd "$D" && umask 077
if [ ! -s lab-ca.key ]; then
  openssl req -x509 -newkey rsa:4096 -sha256 -days 3650 -nodes -keyout lab-ca.key -out lab-ca.pem \
    -subj "/O=Lab/CN=Lab air-gap CA" -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" -addext "subjectKeyIdentifier=hash" 2>/dev/null
  echo "CA created: $D/lab-ca.pem"
else
  echo "CA kept: $D/lab-ca.pem"
fi
if [ ! -s registry.crt ] || [ "${1:-}" = --renew ]; then
  openssl req -newkey rsa:4096 -sha256 -nodes -keyout registry.key -out registry.csr -subj "/O=Lab/CN=$REGISTRY_HOST" 2>/dev/null
  printf '%s\n' "basicConstraints=critical,CA:FALSE" "keyUsage=critical,digitalSignature,keyEncipherment" \
    "extendedKeyUsage=serverAuth" "subjectAltName=DNS:$REGISTRY_HOST" "subjectKeyIdentifier=hash" \
    "authorityKeyIdentifier=keyid" > registry.ext
  openssl x509 -req -in registry.csr -CA lab-ca.pem -CAkey lab-ca.key -CAcreateserial -days 825 -sha256 \
    -extfile registry.ext -out registry.crt 2>/dev/null
  echo "certificate of $REGISTRY_HOST issued"
fi
chmod 644 lab-ca.pem registry.crt
openssl verify -x509_strict -CAfile lab-ca.pem registry.crt
# Trusted by this host (podman, skopeo, oc-mirror, curl)
if ! cmp -s lab-ca.pem /etc/pki/ca-trust/source/anchors/lab-airgap-ca.pem; then
  cp lab-ca.pem /etc/pki/ca-trust/source/anchors/lab-airgap-ca.pem && update-ca-trust
  echo "CA added to the trust store of this host"
fi
