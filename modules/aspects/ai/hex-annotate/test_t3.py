import base64
import unittest
from unittest.mock import AsyncMock

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer
from t3 import Bridge


class Handoff(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.thread = {
            "threadId": "one",
            "projectId": "project",
            "title": "Same name",
            "updatedAt": "2026-12-01T00:00:00Z",
        }
        self.project = {"id": "project", "title": "Example"}
        self.thread_cursors = []
        self.sent = []

        async def call(tool, args):
            if tool == "t3_project_list":
                return {"projects": [self.project]}
            if tool == "t3_thread_list":
                self.thread_cursors.append(args["cursor"])
                if args["cursor"]:
                    return {"threads": [dict(self.thread, threadId="two")]}
                return {
                    "nextCursor": 1,
                    "threads": [
                        self.thread,
                        dict(self.thread, threadId="question", waitingForInput=True),
                        dict(self.thread, threadId="readonly", readOnly=True),
                        dict(
                            self.thread,
                            threadId="child",
                            relationshipToParent="subagent",
                        ),
                        dict(self.thread, threadId="old", archivedAt="yesterday"),
                    ],
                }
            if tool == "t3_attachment_prepare_upload":
                self.assertEqual(args["upload"]["sizeBytes"], 3)
                return {"attachmentId": "image-id", "relativeUrl": "/upload"}
            self.sent.append((tool, args))
            return {}

        self.bridge = Bridge(call, AsyncMock())
        app = web.Application()
        app.router.add_get("/targets", self.bridge.targets)
        app.router.add_post("/capture", self.bridge.capture)
        self.client = TestClient(TestServer(app))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)
        self.headers = {"Authorization": "Bearer " + self.bridge.token}
        self.body = {"target": "two", "text": "synthetic", "files": []}

    async def post(self):
        return await self.client.post("/capture", headers=self.headers, json=self.body)

    async def test_auth_and_explicit_selection(self):
        self.assertEqual((await self.client.get("/targets")).status, 401)
        self.assertEqual(
            (await self.client.post("/capture", json=self.body)).status, 401
        )
        self.assertEqual((await self.post()).status, 409)
        response = await self.client.get("/targets", headers=self.headers)
        self.assertEqual([row["id"] for row in await response.json()], ["one", "two"])
        self.assertFalse(self.sent)
        self.body["files"] = [
            {
                "mime": "image/png",
                "name": "sheet.png",
                "uri": "data:image/png;base64," + base64.b64encode(b"png").decode(),
            }
        ]
        self.assertEqual((await self.post()).status, 200)
        self.bridge.upload.assert_awaited_once_with("/upload", b"png", "image/png")
        [(tool, args)] = self.sent
        self.assertEqual(tool, "t3_thread_send_attachments")
        self.assertEqual(args["attachments"][0]["id"], "image-id")
        self.assertEqual(args["threadId"], "two")
        self.assertEqual(args["message"], "synthetic")

    async def test_capture_stops_at_selected_page(self):
        await self.client.get("/targets", headers=self.headers)
        self.assertEqual(self.thread_cursors, [0, 1])
        self.thread_cursors.clear()
        self.body["target"] = "one"
        self.assertEqual((await self.post()).status, 200)
        self.assertEqual(self.thread_cursors, [0])
        self.assertEqual(self.sent[0][1]["threadId"], "one")

    async def test_capture_rechecks_project_and_missing_thread(self):
        await self.client.get("/targets", headers=self.headers)
        self.body["target"] = "one"
        self.project["archivedAt"] = "today"
        self.assertEqual((await self.post()).status, 409)
        del self.project["archivedAt"]
        self.thread["threadId"] = "replacement"
        self.assertEqual((await self.post()).status, 409)
        self.assertFalse(self.sent)

    async def test_recheck_and_text_only(self):
        await self.client.get("/targets", headers=self.headers)
        self.thread["waitingForInput"] = True
        self.assertEqual((await self.post()).status, 409)
        self.assertFalse(self.sent)
        self.thread["waitingForInput"] = False
        self.assertEqual((await self.post()).status, 200)
        self.assertEqual(self.sent[0][0], "t3_thread_send")
        self.bridge.upload.assert_not_awaited()


class AdapterLifecycle(unittest.IsolatedAsyncioTestCase):
    async def test_private_registration_and_shutdown(self):
        import asyncio
        import json
        from pathlib import Path
        import tempfile
        from aiohttp import ClientSession
        from t3 import serve

        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "endpoint.json"
            bridge = Bridge(
                AsyncMock(return_value={"projects": [], "threads": []}), AsyncMock()
            )
            server = asyncio.create_task(serve(bridge, path))
            try:
                async with asyncio.timeout(3):
                    while not path.exists():
                        await asyncio.sleep(0.01)
                registration = json.loads(path.read_text())
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)
                self.assertEqual(registration["instance"], bridge.instance)
                async with ClientSession() as http:
                    response = await http.get(
                        f"http://127.0.0.1:{registration['port']}/targets",
                        headers={"Authorization": "Bearer " + registration["token"]},
                    )
                    self.assertEqual(await response.json(), [])
            finally:
                server.cancel()
                with self.assertRaises(asyncio.CancelledError):
                    await server
            self.assertFalse(path.exists())

    async def test_only_open_local_approval_on_notification_action(self):
        from unittest.mock import patch
        from t3 import authorize

        origin = "http://127.0.0.1:1234"
        link = origin + "/oauth/mcp/authorize"
        with (
            patch("t3.asyncio.create_subprocess_exec") as spawn,
            patch("t3.shutil.which", return_value="/bin/firefox"),
        ):
            with self.assertRaises(ValueError):
                await authorize(origin, "https://example.org/")
            spawn.assert_not_called()
            spawn.return_value.communicate.return_value = (b"", None)
            with self.assertRaisesRegex(RuntimeError, "dismissed"):
                await authorize(origin, link)
            self.assertEqual(spawn.await_count, 1)
            spawn.return_value.communicate.return_value = (b"open\n", None)
            spawn.return_value.wait.return_value = 0
            await authorize(origin, link)
            self.assertEqual(
                spawn.await_args.args[-3:], ("/bin/firefox", "--new-window", link)
            )
