"""Initialize and serve the collection with one warm Django process."""

import os
import sys
from pathlib import Path

encoded = sys.stdin.readline().rstrip("\n")
version = Path("/opt/archivebox/version").read_text().strip()
stamp = Path(".archivebox_version")
if encoded or not stamp.exists() or stamp.read_text().strip() != version:
    print("ARCHIVEBOX_STARTUP Preparing your collection…")
    from archivebox.cli.archivebox_init import init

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
    from django.db import connections

    connections.close_all()
    stamp.write_text(version + "\n")
del encoded

print("ARCHIVEBOX_STARTUP Starting ArchiveBox…")
print("ARCHIVEBOX_SERVER_START")
progress = os.fdopen(os.dup(1), "w", buffering=1)
with open("logs/worker_uvicorn.log", "a") as log:
    os.dup2(log.fileno(), 1)
    os.dup2(log.fileno(), 2)

import asyncio
import mimetypes
import uvicorn
from archivebox.workers.http_server import WorkerApplication


class LocalServer(WorkerApplication):
    def __init__(self):
        super().__init__()
        self.rendering = {}

    @staticmethod
    def load():
        print("ARCHIVEBOX_STARTUP Loading settings…", file=progress)
        from archivebox.config.django import setup_django

        print("ARCHIVEBOX_STARTUP Opening the database…", file=progress)
        setup_django(check_db=True)
        print("ARCHIVEBOX_STARTUP Loading ArchiveBox…", file=progress)
        app = WorkerApplication.load()
        from django.template.loader import get_template
        from django.urls import resolve, reverse

        # This app owns the pinned server. Check its live URL table instead
        # of generating and transferring the entire OpenAPI document.
        print("ARCHIVEBOX_STARTUP Checking the API…", file=progress)
        for route in ("/api/v1/cli/add", "/api/v1/auth/check_api_token", "/api/v1/auth/browser_session"):
            resolve(route)

        # Build the admin namespace and compile shared templates once. No
        # request, user data or rendered HTML enters these Django caches.
        print("ARCHIVEBOX_STARTUP Loading templates…", file=progress)
        reverse("admin:core_snapshot_changelist")
        for name in ("admin/base.html", "admin/change_list.html", "admin/core/snapshot/change_list.html", "add.html"):
            get_template(name)
        progress.close()
        return app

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


uvicorn.run(LocalServer(), host="127.0.0.1", port=5797, lifespan="on", proxy_headers=False,
            ws_max_size=1048576, reset_contextvars=True)
