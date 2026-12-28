"""Manual Hex Annotate delivery to the local T3 server (anomalyco/hex#1401)."""

import asyncio
import base64
import json
import os
import secrets
import shutil
import uuid
from datetime import datetime
from pathlib import Path
from urllib.parse import urlsplit

import httpx2
from aiohttp import web
from mcp import ClientSession
from mcp.client.auth import OAuthClientProvider
from mcp.client.streamable_http import streamable_http_client
from mcp.shared.auth import AuthorizationCodeResult, OAuthClientMetadata


class Memory:
    tokens = client = None

    async def get_tokens(self):
        return self.tokens

    async def set_tokens(self, tokens):
        self.tokens = tokens

    async def get_client_info(self):
        return self.client

    async def set_client_info(self, client):
        self.client = client


def selectable(thread):
    return not (
        thread.get("archivedAt")
        or thread.get("readOnly")
        or thread.get("waitingForInput")
        or thread.get("relationshipToParent") == "subagent"
    )


class Bridge:
    def __init__(self, call, upload):
        self.call = call
        self.upload = upload
        self.offered = set()
        self.token = secrets.token_urlsafe(32)
        self.instance = uuid.uuid4().hex

    def authorize(self, request):
        if not secrets.compare_digest(
            request.headers.get("Authorization", "").encode(),
            f"Bearer {self.token}".encode(),
        ):
            raise web.HTTPUnauthorized()

    async def pages(self, tool, key, **args):
        cursor = 0
        while cursor is not None and cursor < 1000:
            page = await self.call(tool, dict(args, cursor=cursor, limit=100))
            for item in page[key]:
                yield item
            cursor = page.get("nextCursor")

    async def selectable_threads(self):
        projects = {
            p["id"]: p
            async for p in self.pages("t3_project_list", "projects")
            if not p.get("archivedAt") and not p.get("deletedAt")
        }
        async for t in self.pages(
            "t3_thread_list",
            "threads",
            allProjects=True,
            includeSubagents=False,
        ):
            project = projects.get(t["projectId"])
            if project and selectable(t):
                yield t, project

    async def targets(self, request):
        self.authorize(request)
        rows = {}
        async for t, project in self.selectable_threads():
            key = t["threadId"]
            rows[key] = {
                "id": key,
                "title": f"{project['title']} / {t['title']}"[:240],
                "directory": project.get("workspaceRoot"),
                "updatedMs": int(
                    datetime.fromisoformat(t["updatedAt"]).timestamp() * 1000
                ),
            }
        self.offered = set(rows)
        return web.json_response(list(rows.values()))

    async def capture(self, request):
        self.authorize(request)
        body = await request.json()
        target = body["target"]
        if target not in self.offered:
            raise web.HTTPConflict()
        async for thread, _ in self.selectable_threads():
            if thread["threadId"] == target:
                break
        else:
            raise web.HTTPConflict()
        args = {
            "threadId": target,
            "message": body["text"],
            "clientRequestId": str(uuid.uuid4()),
        }
        files = body["files"]
        if not files:
            await self.call("t3_thread_send", args)
        else:
            [file] = files
            mime = file["mime"]
            prefix = f"data:{mime};base64,"
            if mime not in ("image/png", "image/webp") or not file["uri"].startswith(
                prefix
            ):
                raise web.HTTPBadRequest()
            data = base64.b64decode(file["uri"][len(prefix) :], validate=True)
            meta = {
                "type": "image",
                "name": Path(file["name"]).name,
                "mimeType": mime,
                "sizeBytes": len(data),
            }
            prepared = await self.call("t3_attachment_prepare_upload", {"upload": meta})
            await self.upload(prepared["relativeUrl"], data, mime)
            args["attachments"] = [dict(meta, id=prepared["attachmentId"])]
            await self.call("t3_thread_send_attachments", args)
        return web.json_response({"accepted": True})


async def listen(app):
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    await web.TCPSite(runner, "127.0.0.1", 0).start()
    return runner, runner.addresses[0][1]


async def serve(bridge, path):
    app = web.Application(client_max_size=16 << 20)
    app.router.add_get("/targets", bridge.targets)
    app.router.add_post("/capture", bridge.capture)
    runner, port = await listen(app)
    try:
        pending = path.with_suffix(".tmp")
        with pending.open("x") as out:
            os.fchmod(out.fileno(), 0o600)
            json.dump(
                {"port": port, "token": bridge.token, "instance": bridge.instance}, out
            )
        pending.replace(path)
        await asyncio.Event().wait()
    finally:
        path.unlink(missing_ok=True)
        await runner.cleanup()


async def authorize(origin, link):
    if not link.startswith(origin + "/"):
        raise ValueError("Expected local T3 sign-in")
    # Don't switch windows or record a sign-in page when Ctrl+Print starts a capture.
    notice = await asyncio.create_subprocess_exec(
        "notify-send",
        "--app-name=Hex",
        "--action=open=Connect to T3",
        "--expire-time=60000",
        "Connect Hex Annotate to T3",
        "Approve access to list threads in Send to…",
        stdout=asyncio.subprocess.PIPE,
    )
    action, _ = await notice.communicate()
    if action.strip() != b"open":
        raise RuntimeError("T3 authorization dismissed")
    # A browser started here may outlive the adapter. Do not wait for it to close.
    browser = await asyncio.create_subprocess_exec(
        "systemd-run",
        "--user",
        "--quiet",
        "--collect",
        "--description=Hex Annotate authorization",
        shutil.which("firefox"),
        "--new-window",
        link,
        stdout=asyncio.subprocess.DEVNULL,
        stderr=asyncio.subprocess.DEVNULL,
    )
    if await browser.wait():
        raise RuntimeError("Could not open T3 authorization")


async def live(path):
    runtime = (
        Path(os.getenv("T3CODE_HOME", Path.home() / ".t3"))
        / "userdata/server-runtime.json"
    )
    port = int(json.loads(runtime.read_text())["port"])
    origin = f"http://127.0.0.1:{port}"
    url = origin + "/mcp"
    callback = asyncio.get_running_loop().create_future()

    async def receive(request):
        if callback.done() or not request.query.get("code"):
            raise web.HTTPBadRequest()
        callback.set_result(
            AuthorizationCodeResult(
                code=request.query["code"],
                state=request.query.get("state"),
                iss=request.query.get("iss"),
            )
        )
        return web.Response(text="You can close this tab and return to Hex.")

    app = web.Application()
    app.router.add_get("/callback", receive)
    runner, port = await listen(app)
    auth = OAuthClientProvider(
        url,
        OAuthClientMetadata(
            client_name="Hex Annotate",
            redirect_uris=[f"http://127.0.0.1:{port}/callback"],
            token_endpoint_auth_method="none",
            grant_types=["authorization_code"],
        ),
        Memory(),
        lambda link: authorize(origin, link),
        lambda: asyncio.wait_for(callback, 300),
    )
    try:
        async with (
            httpx2.AsyncClient(auth=auth, trust_env=False, timeout=20) as http,
            streamable_http_client(url, http_client=http) as streams,
            ClientSession(*streams) as session,
        ):
            await session.initialize()

            async def call(name, args):
                result = await session.call_tool(name, args)
                if result.is_error:
                    raise RuntimeError(f"{name} refused")
                if result.structured_content is not None:
                    return result.structured_content
                return json.loads(result.content[0].text)

            async def upload(relative, data, mime):
                if not relative.startswith("/") or urlsplit(relative).netloc:
                    raise ValueError("Expected local upload path")
                async with httpx2.AsyncClient(trust_env=False) as client:
                    response = await client.post(
                        origin + relative, content=data, headers={"Content-Type": mime}
                    )
                    response.raise_for_status()

            bridge = Bridge(call, upload)
            await serve(bridge, path)
    finally:
        await runner.cleanup()


if __name__ == "__main__":
    os.umask(0o077)
    asyncio.run(live(Path(os.environ["RUNTIME_DIRECTORY"]) / "endpoint.json"))
