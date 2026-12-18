"""Resolve a published ArchiveBox image and verify the bundled ARM64 payload."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import urllib.request


def get(url, token=None):
    headers = {"Accept": "application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json"}
    request = urllib.request.Request(url, headers=headers)
    if token:
        # Blob downloads redirect to signed storage URLs. Only the registry
        # should receive the bearer token, never the redirect destination.
        request.add_unredirected_header("Authorization", "Bearer " + token)
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response), response.headers


def latest_stable_version():
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "ArchiveBox-ServerApp"}
    if token := os.environ.get("GH_TOKEN"):
        headers["Authorization"] = "Bearer " + token
    request = urllib.request.Request("https://api.github.com/repos/ArchiveBox/ArchiveBox/releases/latest", headers=headers)
    with urllib.request.urlopen(request, timeout=30) as response:
        release = json.load(response)
    tag = release.get("tag_name", "")
    if release.get("draft") or release.get("prerelease") or not release.get("published_at") or not re.fullmatch(r"v\d+\.\d+\.\d+", tag):
        raise SystemExit(f"ArchiveBox latest published release is not a stable version: {tag}")
    return tag[1:]


def resolve(version=None, require_tip=True):
    require_tip = require_tip and version != "dev"
    ref = f"refs/tags/v{version}^{{}}" if version else "refs/heads/main"
    revision_output = subprocess.check_output(
        ["git", "ls-remote", "https://github.com/ArchiveBox/ArchiveBox.git", ref], text=True
    ).split() if require_tip else []
    revision = revision_output[0] if revision_output else None
    if version and version != "dev" and not revision:
        revision = subprocess.check_output(
            ["git", "ls-remote", "https://github.com/ArchiveBox/ArchiveBox.git", f"refs/tags/v{version}"], text=True
        ).split()[0]
    if version and version != "dev" and not revision:
        raise SystemExit(f"ArchiveBox v{version} tag is missing")
    registries = [
        ("registry-1.docker.io", "https://auth.docker.io/token?service=registry.docker.io&scope=repository:archivebox/archivebox:pull"),
        ("ghcr.io", "https://ghcr.io/token?service=ghcr.io&scope=repository:archivebox/archivebox:pull"),
    ]
    digests = []
    arm_config = None
    for host, auth in registries:
        credentials, _ = get(auth)
        token = credentials.get("token") or credentials["access_token"]
        base = f"https://{host}/v2/archivebox/archivebox"
        index, headers = get(base + "/manifests/" + (version or "latest"), token)
        digests.append(headers["Docker-Content-Digest"])
        descriptor = next(item for item in index["manifests"] if item.get("platform", {}).get("architecture") == "arm64")
        manifest, _ = get(base + "/manifests/" + descriptor["digest"], token)
        config, _ = get(base + "/blobs/" + manifest["config"]["digest"], token)
        labels = config["config"]["Labels"]
        actual = labels["org.opencontainers.image.revision"]
        if version and version != "dev" and labels.get("org.opencontainers.image.version") != version:
            raise SystemExit(f"{host}:{version} (arm64) has the wrong ArchiveBox version")
        if revision is None:
            revision = actual
        if actual != revision:
            raise SystemExit(f"{host}:{version or 'latest'} (arm64) is at {actual}, but the source ref is {revision}. Wait for the ArchiveBox image release to finish before building the app.")
        arm_config = manifest["config"]["digest"]
    if len(set(digests)) != 1:
        raise SystemExit("Docker Hub and GHCR image digests do not match; image publication is incomplete.")
    result = {"image": "archivebox/archivebox@" + digests[0], "digest": digests[0], "config": arm_config, "revision": revision}
    if version:
        result["version"] = version
    Path("payload").mkdir(exist_ok=True)
    Path("payload/resolved-image.json").write_text(json.dumps(result, indent=2) + "\n")
    if output := os.environ.get("GITHUB_OUTPUT"):
        with open(output, "a") as stream:
            for key, value in result.items():
                stream.write(f"{key}={value}\n")
    print(json.dumps(result))


def verify(path):
    expected = json.loads(Path("payload/resolved-image.json").read_text())
    with tarfile.open(path) as archive:
        def blob(digest):
            return json.load(archive.extractfile("blobs/" + digest.replace(":", "/")))
        index = json.load(archive.extractfile("index.json"))
        descriptor = next(item for item in index["manifests"] if item.get("annotations", {}).get("org.opencontainers.image.ref.name", "").endswith("archivebox/archivebox:latest"))
        manifest = blob(descriptor["digest"])
        if "manifests" in manifest:
            manifest = blob(next(item for item in manifest["manifests"] if item.get("platform", {}).get("architecture") == "arm64")["digest"])
        if manifest["config"]["digest"] != expected["config"]:
            raise SystemExit("Bundled image is stale: run ServerApp/prepare.sh to refresh it.")
        config = blob(manifest["config"]["digest"])
        if config["config"]["Labels"]["org.opencontainers.image.revision"] != expected["revision"]:
            raise SystemExit("Bundled source revision does not match the resolved image.")
    print("Verified bundled ARM64 image:", expected["revision"])


os.chdir(Path(__file__).resolve().parent)
if sys.argv[1:] == ["resolve"]:
    resolve(version=os.environ.get("ARCHIVEBOX_VERSION") or latest_stable_version())
elif sys.argv[1:] == ["resolve", "--stable"]:
    resolve(version=latest_stable_version())
elif sys.argv[1:] == ["resolve", "--published"]:
    resolve(require_tip=False)
elif len(sys.argv) == 3 and sys.argv[1] == "resolve":
    # Local gallery captures use the published dev image. Record its actual
    # revision; the branch can advance while that image is still building.
    resolve(version=sys.argv[2], require_tip=sys.argv[2] != "dev")
elif len(sys.argv) == 3 and sys.argv[1] == "verify":
    verify(sys.argv[2])
else:
    raise SystemExit("Usage: server-image.py resolve [--stable|--published|VERSION] | verify /absolute/path/images.tar")
