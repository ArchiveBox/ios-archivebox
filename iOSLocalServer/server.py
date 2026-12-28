"""Initialize and serve the collection with one warm Django process."""

import os
import subprocess
import sys
from pathlib import Path


def mount_collection():
    """Reseed Linux and mount only the existing collection, never the saved root overlay."""
    import fcntl
    import re

    # This process starts in the build VM. Wait for the device to supply
    # entropy over a private pipe before generating any per-install secrets.
    print("ARCHIVEBOX_TEMPLATE_READY", flush=True)
    seed = sys.stdin.buffer.read(33)
    if len(seed) != 33:
        raise RuntimeError("Missing device entropy")
    with open("/dev/urandom", "wb", buffering=0) as rng:
        if rng.write(seed[:32]) != 32:
            raise RuntimeError("Missing device entropy")
        fcntl.ioctl(rng, 0x5207)  # RNDRESEEDCRNG

    if seed[32]:
        machine_id = os.urandom(16).hex()
    else:
        # Linux can probe an empty block device for partitions during boot.
        # Drop those buffers before reading the newly inserted ext4 volume.
        with open("/dev/wdc", "rb") as volume:
            fcntl.ioctl(volume, 0x1261)  # BLKFLSBUF
        mount = Path("/mnt/collection")
        mount.mkdir(mode=0o700)
        subprocess.run(["mount", "-t", "ext4", "-o", "nodev,nosuid,noatime,commit=1", "/dev/wdc", mount], check=True)
        upper = mount / "distros/debian/upper"
        data = upper / "home/user/data"
        if data.resolve() != data or not (data / "index.sqlite3").is_file() or not (data / ".archivebox_id").is_file():
            raise RuntimeError("Missing ArchiveBox collection")
        subprocess.run(["mount", "--bind", data, "/home/user/data"], check=True)

        # Older images have a regular D-Bus machine-id. Later images use
        # a symlink to /etc/machine-id. Preserve ArchiveBox's lookup order.
        dbus = upper / "var/lib/dbus/machine-id"
        path = dbus if not dbus.is_symlink() and dbus.is_file() else upper / "etc/machine-id"
        machine_id = path.read_text().strip() if path.is_file() else None
        if machine_id is None:
            return
        if not re.fullmatch("[a-fA-F0-9]{32}", machine_id):
            raise RuntimeError("Invalid machine identity")

    Path("/var/lib/dbus/machine-id").unlink()
    Path("/var/lib/dbus/machine-id").symlink_to("/etc/machine-id")
    with open("/etc/machine-id", "x") as identity:
        identity.write(machine_id + "\n")


if sys.argv[1] == "--mount":
    mount_collection()
    sys.exit(0)
if sys.argv[1] != "--prepare":
    raise RuntimeError("Expected the build-time collection")


def preload():
    # The first progress poll for a populated archive otherwise constructs
    # the entire capture event schema before it can show the active crawls.
    import abx_dl.events
    import archivebox.progressmonitor.collection
    from django.conf import settings
    from django.utils.module_loading import import_string
    from django.template.loader import get_template
    from django.urls import resolve, reverse

    # Middleware imports compile crawler patterns on the first ASGI startup.
    # Resolve the classes here, but instantiate them only after loading the
    # device's settings, session cookie names and signing key.
    for middleware in settings.MIDDLEWARE:
        import_string(middleware)

    # This app owns the pinned server. Check its live URL table instead
    # of generating and transferring the entire OpenAPI document.
    for route in ("/api/v1/cli/add", "/api/v1/auth/check_api_token", "/api/v1/auth/browser_session"):
        resolve(route)

    # Build the admin namespace and compile shared templates once. No
    # request, user data or rendered HTML enters these Django caches.
    reverse("admin:core_snapshot_changelist")
    for name in ("admin/base.html", "admin/change_list.html", "admin/core/snapshot/change_list.html", "add.html"):
        get_template(name)


def refresh_collection(user, **kwargs):
    # The in-memory totals start cold. Start the normal owner-scoped background
    # count at login, otherwise the first poll has to wait a whole poll interval.
    from archivebox.progressmonitor.collection import collection_summary
    collection_summary(user)


def personalize():
    import base64
    import hashlib
    import random
    from archivebox.config import paths
    from archivebox.config.constants import CONSTANTS, CONSTANTS_CONFIG
    from archivebox.config import django
    from archivebox.config.common import get_config
    from archivebox.misc.db import load_db_machine_configs, load_db_secret
    from django.conf import settings
    from archivebox.config.schema import ArchiveBoxConfig

    # The privileged helper is already waiting at the snapshot point.
    # Only the entropy and disk selection cross its pipe, never credentials.
    with subprocess.Popen(["sudo", "-n", "/venv/bin/python", __file__, "--mount"], stdin=subprocess.PIPE) as helper:
        seed, origin, addresses, password = sys.stdin.readline().rstrip("\n").split(" ", 3)
        helper.communicate(bytes.fromhex(seed) + bytes([bool(password)]))
        if helper.returncode:
            raise RuntimeError("Failed to open collection")

    # A bind mount changes path lookups, not the process's current directory.
    os.chdir(os.environ["DATA_DIR"])
    random.seed(os.urandom(32))
    paths.get_native_machine_guid.cache_clear()
    paths._get_machine_guid.cache_clear()
    paths.get_collection_id.cache_clear()
    CONSTANTS.MACHINE_ID = paths.get_machine_id()
    CONSTANTS.COLLECTION_ID = paths._get_collection_id(force_create=bool(password))
    CONSTANTS_CONFIG.update(MACHINE_ID=CONSTANTS.MACHINE_ID, COLLECTION_ID=CONSTANTS.COLLECTION_ID)
    # The server has one HTTP worker. Share totals between its request and
    # refresh threads without persisting the refresh lock across VM kills.
    # An interrupted file-cache write can otherwise break every progress poll.
    from django.contrib.auth.signals import user_logged_in
    settings.CACHES["progress"] = {
        "BACKEND": "django.core.cache.backends.locmem.LocMemCache",
        "LOCATION": "progress",
    }
    user_logged_in.connect(refresh_collection)
    settings.SESSION_COOKIE_NAME = f"archivebox_sessionid_{CONSTANTS.COLLECTION_ID}"
    settings.CSRF_COOKIE_NAME = f"archivebox_csrftoken_{CONSTANTS.COLLECTION_ID}"
    # A pinned loopback URL would send a second device back to itself.
    # Only the native app can open listeners. Keep Django’s host allowlist
    # exact and let same-origin CSRF checks run for each distinct address.
    from ipaddress import ip_address
    # ArchiveBox checks the parsed hostname. Django checks the IPv6 Host
    # header with its brackets, so both forms must be allowed.
    hosts = []
    for literal in filter(None, addresses.split(",")):
        ip = ip_address(literal)
        hosts.append(str(ip))
        if ip.version == 6:
            hosts.append(f"[{ip}]")
    settings.ALLOWED_HOSTS = ["127.0.0.1", *hosts]
    os.environ["ALLOWED_HOSTS"] = ",".join(settings.ALLOWED_HOSTS)
    os.environ["BASE_URL"] = "" if hosts else origin
    os.environ["CSRF_TRUSTED_ORIGINS"] = "" if hosts else origin
    settings.CSRF_TRUSTED_ORIGINS = [] if hosts else [origin]
    print("ARCHIVEBOX_STARTUP Loading settings…")
    config = get_config(include_machine=False)
    machines = []
    if password:
        key = ArchiveBoxConfig.model_fields["SECRET_KEY"].get_default(call_default_factory=True)
    else:
        # Never silently rotate the signing key or accept the build VM's
        # bootstrap defaults if an existing collection cannot be read.
        from archivebox.config.configset import BaseConfigSet
        print("ARCHIVEBOX_STARTUP Opening the database…")
        machines = load_db_machine_configs(config, required=True)
        key = load_db_secret(config, configs=machines) or BaseConfigSet.load_from_file(CONSTANTS.CONFIG_FILE).get("SECRET_KEY")
        # Earlier iOS boots mirrored the key during init, before Machine.current
        # could mark it as adopted. Only recover that device's existing key on
        # a completed, single-machine install. Never choose between DB keys.
        if not key and Path(".archivebox_version").is_file() and len(machines) == 1 and "_SECRET_KEY_DB" not in machines[0]:
            from archivebox.machine.models import Machine

            machine = Machine.current_readonly(fields=["config"])
            if machine:
                key = machine.config.get("SECRET_KEY")
        if not key:
            raise RuntimeError("Missing collection signing key")
    # Discard the build VM's public identity. Machine.current creates a
    # per-collection ID when this device first opens a new or older database.
    settings.ARCHIVEBOX_COLLECTION_ID = next((row["_COLLECTION_ID"] for row in machines if row.get("_COLLECTION_ID")), None)
    settings.SECRET_KEY = config.SECRET_KEY = key
    settings.CONFIG = django.CONFIG = config
    cipher = hashlib.sha256(f"archivebox.webhooks:{settings.SECRET_KEY}".encode()).digest()
    settings.SIGNAL_WEBHOOKS["CIPHER_KEY"] = base64.b64encode(cipher).decode()
    return password


import asyncio
import mimetypes
import uvicorn
from archivebox.workers.http_server import WorkerApplication
from archivebox.config.django import setup_django
from django.db import connections

# Imports and migration planning are expensive under WebAssembly.
# Load the pinned CLI here, but run init on the device after reseeding.
from archivebox.cli.archivebox_init import init

class LocalServer(WorkerApplication):
    def __init__(self):
        super().__init__()
        self.rendering = {}

    @staticmethod
    def load():
        print("ARCHIVEBOX_STARTUP Loading ArchiveBox…", file=progress)
        return WorkerApplication.load()

    async def __call__(self, scope, receive, send):
        if scope["type"] == "http" and scope["method"] == "GET" and scope["path"].startswith("/static/v/"):
            from archivebox.core.staticfiles import StaticAssetCache, _VALIDATED_STATIC_SOURCE

            # Only serve small, versioned public UI files accepted by the
            # server's own resolver. Custom templates, replay hooks, ranges
            # and all user data still require the full request pipeline.
            path = StaticAssetCache.cold_asset_path(scope)
            if path and path[1].endswith((".css", ".js", ".mjs", ".woff2", ".png")):
                checked = await StaticAssetCache.installed_asset_scope(scope, *path)
                if checked and _VALIDATED_STATIC_SOURCE in checked:
                    name, source = checked[_VALIDATED_STATIC_SOURCE]
                    body = await asyncio.to_thread(Path(source).read_bytes)
                    headers = [
                        (b"content-type", mimetypes.guess_type(name)[0].encode()),
                        (b"content-length", str(len(body)).encode()),
                        (b"cache-control", b"public, max-age=31536000, immutable"),
                        (b"x-content-type-options", b"nosniff"),
                        (b"cross-origin-resource-policy", b"same-origin"),
                    ]
                    await send({"type": "http.response.start", "status": 200, "headers": headers})
                    await send({"type": "http.response.body", "body": body})
                    return
        if (scope["type"] == "http" and scope["method"] == "GET" and not scope["query_string"]
                and scope["raw_path"] in (b"/add/", b"/admin/core/snapshot/grid/")):
            headers = dict(scope["headers"])
            if (headers.get(b"x-request-id") and headers.get(b"cookie")
                    and b"transfer-encoding" not in headers and headers.get(b"content-length", b"0") == b"0"):
                return await self.render(scope, receive, send)
        await super().__call__(scope, receive, send)

    async def render(self, scope, receive, send):
        # CFNetwork can replace a loopback connection while Django is still
        # rendering. Share only concurrent copies of the same navigation,
        # including its request ID, cookies and all other request headers.
        key = scope["raw_path"], tuple(scope["headers"])
        pending = self.rendering.get(key)
        if pending:
            response = await asyncio.shield(pending)
            if response:
                for message in response:
                    await send(message)
                return
            return await super().__call__(scope, receive, send)

        pending = self.rendering[key] = asyncio.get_running_loop().create_future()
        messages = []
        size = 0

        async def forward(message):
            nonlocal size
            size += len(message.get("body", b""))
            if size <= 1024 * 1024:
                messages.append(message)
            await send(message)

        try:
            await super().__call__(scope, receive, forward)
        finally:
            del self.rendering[key]
            complete = (messages and messages[0].get("status") == 200
                        and messages[-1]["type"] == "http.response.body"
                        and not messages[-1].get("more_body", False))
            pending.set_result(messages if complete else None)


class Server(uvicorn.Server):
    async def startup(self, sockets=None):
        await super().startup(sockets=sockets)
        # Signal only once the listener is bound. The host can now perform
        # one real health check without polling a closed port during boot.
        if self.started:
            print("ARCHIVEBOX_SERVER_START", file=progress)
            progress.close()


# Compile the HTTP protocol and middleware before the build snapshot.
# Uvicorn's event loop, sockets and worker registration still start on device.
config = uvicorn.Config(LocalServer(), host="127.0.0.1", port=5797, lifespan="on", proxy_headers=False,
                        ws_max_size=1048576, reset_contextvars=True)
config.load()
setup_django()
preload()
connections.close_all()
# setup_django persists bootstrap defaults. Remove them only on the
# build machine so init() writes the new device's configuration.
Path("ArchiveBox.conf").unlink()
Path(".archivebox_id").unlink()
encoded = personalize()

if encoded:
    # The template is already migrated. Register the device before init's
    # file mirror enters its recursion guard, so startup persists the new
    # collection signing key in Machine.config with its adoption marker.
    from archivebox.machine.models import Machine

    Machine.current()

version = Path("/opt/archivebox/version").read_text().strip()
stamp = Path(".archivebox_version")
if encoded or not stamp.exists() or stamp.read_text().strip() != version:
    print("ARCHIVEBOX_STARTUP Preparing your collection…")
    init()
    if encoded:
        print("ARCHIVEBOX_STARTUP Creating administrator…")
        from django.contrib.auth.hashers import get_hasher
        from django.contrib.auth.models import User
        from archivebox.api.auth import get_or_create_api_token

        # WebCrypto derives the Django password on the host. Fail closed if
        # this image changes its password algorithm or increases its work factor.
        hasher = get_hasher()
        if hasher.algorithm != "pbkdf2_sha256" or hasher.must_update(encoded):
            raise ValueError("Unexpected password hash settings")
        admin = User(username="admin", is_staff=True, is_superuser=True, password=encoded)
        admin.save(force_insert=True)
        # Issue the normal expiring key only to the creator of this new disk.
        # The private stdout pipe closes to the host before Uvicorn starts.
        print("ARCHIVEBOX_TOKEN " + get_or_create_api_token(admin).token)
        del admin
    connections.close_all()
    stamp.write_text(version + "\n")
del encoded

print("ARCHIVEBOX_STARTUP Starting ArchiveBox…")
progress = os.fdopen(os.dup(1), "w", buffering=1)
with open("logs/worker_uvicorn.log", "a") as log:
    os.dup2(log.fileno(), 1)
    os.dup2(log.fileno(), 2)

Server(config).run()
