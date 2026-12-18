#!/usr/bin/env bash
set -euo pipefail

# :dev is promoted before the matching Unkernel guest is built and served.
# Follow the deployed pair so that every released client can download its disk.
runtime=https://vm.archivebox.io/runtime
pin=iOSLocalServer/core-image.json
expected=${ARCHIVEBOX_DEV_DIGEST:-}
[[ -z "$expected" || "$expected" =~ ^sha256:[0-9a-f]{64}$ ]]
dev_digest() {
    docker buildx imagetools inspect ghcr.io/archivebox/archivebox:dev --raw |
        jq -er '.manifests[] | select(.platform.os == "linux" and .platform.architecture == "arm64") | .digest'
}

# Only a promotion notification promises a pending build. Pushes and the
# scheduled reconciliation can use the latest guest already available.
while true; do
    plan=$(curl -fsSL "$runtime/startup-ranges.json")
    version=$(jq -er .version <<<"$plan")
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(rc[0-9]+)?-[0-9a-f]{12}$ ]]
    if [[ -z "$expected" || "${version##*-}" == "${expected:7:12}" ]]; then
        break
    fi
    promoted=$(dev_digest)
    if [[ "$promoted" != "$expected" ]]; then
        echo "Superseded by $promoted"
        exit 0
    fi
    echo "Waiting for Unkernel to serve $expected (currently $version)"
    sleep 30
done
if [[ "$version" == "$(jq -er .version "$pin")" ]]; then
    echo "Already using ArchiveBox $version"
    exit 0
fi

# Only trust hashes from ArchiveBox's published OCI bundle. A web server
# response alone must never select executable content for the signed app.
source=$(curl -fsSL "$runtime/artifacts/$version/version.json" | jq -er .image)
[[ "$source" =~ ^archivebox/archivebox:dev@sha256:([0-9a-f]{64})$ ]]
digest=${BASH_REMATCH[1]}
[[ "${version##*-}" == "${digest:0:12}" ]]
# Ignore an older deployment while Live is catching up to the promoted tag.
promoted=$(dev_digest)
if [[ -n "$expected" && "$promoted" != "$expected" ]]; then
    echo "Superseded by $promoted"
    exit 0
fi
if [[ "$promoted" != "sha256:$digest" ]]; then
    echo "Waiting for the Unkernel image for $promoted"
    exit 0
fi
work=$(mktemp -d)
container=$(docker create --platform linux/amd64 "ghcr.io/archivebox/archivebox-unkernel:live-$digest" /bin/true)
trap 'docker rm "$container" >/dev/null; rm -rf "$work"' EXIT
docker cp "$container:/guest" "$work/guest"
cd "$work/guest"
jq -e --arg source "$source" --arg version "${version%-*}" '.image == $source and .version == $version' version.json
size=$(wc -c < archivebox.erofs)
jq -e --argjson size "$size" '.imageSize == $size' <<<"$plan"
image_sha=$(sha256sum archivebox.erofs | cut -d' ' -f1)
index_sha=$(sha256sum archivebox-index.sqlite3.gz | cut -d' ' -f1)
cd - >/dev/null
jq -n --arg version "$version" --argjson imageSize "$size" --arg digest "$image_sha" --arg indexDigest "$index_sha" \
    '{version:$version, imageSize:$imageSize, digest:$digest, indexDigest:$indexDigest}' > "$pin"

# Build against the actual download URLs before reserving an app version.
node iOSLocalServer/prepare.mjs
promoted=$(dev_digest)
published=$(curl -fsSL "$runtime/startup-ranges.json" | jq -er .version)
if [[ "$promoted" != "sha256:$digest" || "$published" != "$version" ]]; then
    echo "Superseded by a newer Unkernel image"
    exit 0
fi
git config user.name 'ArchiveBox Release Bot'
git config user.email 'release-bot@archivebox.io'
git add "$pin"
git commit -m "Update iOS Unkernel image to $version" -- "$pin"
git push origin HEAD:refs/heads/main
echo "RELEASE_SOURCE_SHA=$(git rev-parse HEAD)" >> "$GITHUB_ENV"
echo "changed=true" >> "$GITHUB_OUTPUT"
