#!/usr/bin/env bash
# Runs on a disposable Ubuntu 24.04 GCE builder. No registry credentials here.
set -euo pipefail
if ! mkdir /var/lib/rattle-first-boot; then
    echo "The builder already started. Skipping duplicate bootstrap."
    exit 0
fi
mkdir -p /opt/rattle-toolchain
cd /opt/rattle-toolchain
log=/var/log/rattle-build.log
exec > >(tee -a "$log") 2>&1

metadata() {
    curl --retry 5 -fsS -H 'Metadata-Flavor: Google' \
        "http://metadata.google.internal/computeMetadata/v1/instance/$1"
}
bucket=$(metadata attributes/rattle-bucket)
upload() {
    local header
    header=$(metadata service-accounts/default/token | python3 -c \
        'import json,sys; print("Authorization: Bearer " + json.load(sys.stdin)["access_token"])')
    curl --fail --silent --show-error --retry 4 --max-time 900 \
        --header @- --header 'Content-Type: application/octet-stream' \
        --request POST --upload-file "$1" "https://storage.googleapis.com/upload/storage/v1/b/$bucket/o?uploadType=media&ifGenerationMatch=0&name=$2" \
        <<< "$header" > /dev/null
}
# shellcheck disable=SC2329 # Invoked by the EXIT trap.
finish() {
    local rc=$?
    trap - EXIT
    echo "RATTLE exit $rc at $(date -u)"
    cp "$log" /tmp/rattle-final.log
    upload /tmp/rattle-final.log build.log || echo "Log upload failed"
    printf '%d\n' "$rc" > /tmp/rattle-status
    upload /tmp/rattle-status status || echo "Status upload failed"
    exit "$rc"
}
trap finish EXIT
echo "RATTLE preparing builder $(date -u)"
grep -qw avx2 /proc/cpuinfo
metadata attributes/rattle-source | base64 -d | tar xz
export DEBIAN_FRONTEND=noninteractive
apt-get -o Acquire::Retries=4 update
apt-get -o Acquire::Retries=4 install -y --no-install-recommends \
    ca-certificates docker.io docker-buildx git iptables python3
systemctl start docker
# Containers need the internet to fetch source and dependencies, never GCE tokens.
# The same address also serves guest DNS on port 53.
iptables -I DOCKER-USER 1 -d 169.254.169.254/32 -p tcp -m multiport --dports 80,443 -j REJECT
docker buildx version
echo "RATTLE bootstrapping $(date -u)"
SOURCE_REVISION=$(cat REVISION)
export SOURCE_REVISION
result=0
./scripts/build || result=$?
# Keep the expensive candidate even when a downstream proof or replay fails.
if [[ -s artifacts/candidate-id ]]; then
    id=$(cat artifacts/candidate-id)
    test "$(docker image inspect --format '{{.Id}}' rattle-candidate:0.1)" = "$id"
    docker save rattle-candidate:0.1 | gzip -1 > artifacts/image.tar.gz
    (cd artifacts && sha256sum image.tar.gz > image.sha256)
    upload artifacts/image.tar.gz image.tar.gz
    upload artifacts/image.sha256 image.sha256
    upload artifacts/candidate-id candidate-id
fi
if [[ $result == 0 ]]; then
    cmp artifacts/verified-image artifacts/candidate-id
    upload artifacts/verified-image verified-image
    echo "RATTLE verified and archived"
fi
exit "$result"
