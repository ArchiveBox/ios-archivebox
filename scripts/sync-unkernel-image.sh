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

# A push can release the app even when the pin hasn't changed. Resolve :dev
# before the no-op check, and follow it if it moves during verification.
previous=$(cat "$pin")
while true; do
    promoted=$(dev_digest)
    [[ "$promoted" =~ ^sha256:[0-9a-f]{64}$ ]]
    if [[ -n "$expected" && "$promoted" != "$expected" ]]; then
        echo "Superseded by $promoted"
        exit 0
    fi
    plan=$(curl -fsSL "$runtime/startup-ranges.json")
    version=$(jq -er .version <<<"$plan")
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(rc[0-9]+)?-[0-9a-f]{12}$ ]]
    if [[ "${version##*-}" != "${promoted:7:12}" ]]; then
        echo "Waiting for Unkernel to serve $promoted (currently $version)"
        # Scheduled checks have no pending release and must yield the queue.
        if [[ -z "$expected" && "${GITHUB_EVENT_NAME:-}" != push ]]; then exit 0; fi
        sleep 30
        continue
    fi
    # Only trust hashes from the published OCI bundle. A web server response
    # alone must never select executable content for the signed app.
    source=$(curl -fsSL "$runtime/artifacts/$version/version.json" | jq -er .image)
    [[ "$source" == "archivebox/archivebox:dev@$promoted" ]]
    digest=${promoted#sha256:}
    # Live keeps only the active disk. Pin its immutable OCI layer so that
    # another promotion cannot remove the input of an in-flight app build.
    registry=ghcr.io/archivebox/archivebox-unkernel
    manifest=$(docker buildx imagetools inspect "$registry:live-$digest" --raw |
        jq -er '.manifests[] | select(.platform.os == "linux" and .platform.architecture == "amd64") | .digest')
    layer=$(docker buildx imagetools inspect "$registry@$manifest" --raw |
        jq -er '.layers | select(length == 1 and .[0].mediaType == "application/vnd.oci.image.layer.v1.tar+gzip") | .[0].digest')
    [[ "$layer" =~ ^sha256:[0-9a-f]{64}$ ]]
    # The short version in the startup plan alone does not prove a match.
    # Check the full promoted digest and the registry layer on no-op runs too.
    if jq -e --arg version "$version" --arg layer "$layer" --argjson size "$(jq -er .imageSize <<<"$plan")" \
        '.version == $version and .layerDigest == $layer and .imageSize == $size' <<<"$previous" >/dev/null; then
        echo "Already using ArchiveBox $version ($layer)"
        exit 0
    fi
    # Release the extracted disk before checking for another promotion.
    (
        work=$(mktemp -d)
        container=$(docker create --platform linux/amd64 "$registry@$manifest" /bin/true)
        trap 'docker rm "$container" >/dev/null; rm -rf "$work"' EXIT
        docker cp "$container:/guest" "$work/guest"
        cd "$work/guest"
        jq -e --arg source "$source" --arg version "${version%-*}" '.image == $source and .version == $version' version.json >/dev/null
        size=$(wc -c < archivebox.erofs)
        jq -e --argjson size "$size" '.imageSize == $size' <<<"$plan" >/dev/null
        image_sha=$(sha256sum archivebox.erofs | cut -d' ' -f1)
        index_sha=$(sha256sum archivebox-index.sqlite3.gz | cut -d' ' -f1)
        cd - >/dev/null
        jq -n --arg version "$version" --argjson imageSize "$size" --arg digest "$image_sha" --arg indexDigest "$index_sha" --arg layerDigest "$layer" \
            '{version:$version, imageSize:$imageSize, digest:$digest, indexDigest:$indexDigest, layerDigest:$layerDigest}' > "$pin"
    )

    node iOSLocalServer/prepare.mjs
    published=$(curl -fsSL "$runtime/startup-ranges.json" | jq -er .version)
    current=$(dev_digest)
    if [[ "$current" == "$promoted" && "$published" == "$version" ]]; then break; fi
    echo "Superseded while preparing $version"
    printf '%s\n' "$previous" > "$pin"
done
# The guest can take minutes to publish after :dev moves. A newer app push
# owns its own verification and release. Pages-only changes don't queue one,
# so include those in the fast-forward before committing the verified pin.
git fetch origin main
changed=$(git diff --name-only HEAD origin/main -- . \
    ':!.github/pages' ':!README.md' ':!docs/screenshots' ':!docs/site' ':!.github/workflows/pages.yml')
if [[ -n "$changed" ]]; then
    echo 'A newer push will release the app.'
    echo 'SUPERSEDED=true' >> "$GITHUB_ENV"
    exit 0
fi
git merge --ff-only origin/main
git config user.name 'ArchiveBox Release Bot'
git config user.email 'release-bot@archivebox.io'
git add "$pin"
git commit -m "Update iOS Unkernel image to $version" -- "$pin"
git push origin HEAD:refs/heads/main
echo "RELEASE_SOURCE_SHA=$(git rev-parse HEAD)" >> "$GITHUB_ENV"
echo "changed=true" >> "$GITHUB_OUTPUT"
