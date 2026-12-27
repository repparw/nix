import { deepStrictEqual as equal, ok } from "node:assert/strict"
import { createRemoteJWKSet, exportJWK, generateKeyPair, SignJWT } from "../jose/dist/webapi/index.js"
import { startFixture } from "../fixture.ts"
import { handler, personalList } from "../gate.ts"

const access = {
  owner: "owner@example.invalid",
  issuer: "https://fixture.cloudflareaccess.com",
  audience: "fixture-app",
}
const { publicKey, privateKey } = await generateKeyPair("RS256")
const jwk = { ...await exportJWK(publicKey), kid: "fixture", alg: "RS256" }
const now = Math.floor(Date.now() / 1000)
function sign(claims: Record<string, unknown> = {}, key = privateKey) {
  return new SignJWT({
    email: access.owner,
    iss: access.issuer,
    aud: [access.audience],
    exp: now + 300,
    ...claims,
  })
    .setProtectedHeader({ alg: "RS256", kid: jwk.kid }).sign(key)
}

const loopback = { hostname: "127.0.0.1", port: 0, onListen() {} }
function url(server: Deno.HttpServer<Deno.NetAddr>) {
  return "http://127.0.0.1:" + server.addr.port
}

Deno.test("packaged Tasks MCP with disposable Radicale identities", async (t) => {
  const fixture = await startFixture()
  const jwks = Deno.serve(loopback, () => Response.json({ keys: [jwk] }))
  const keys = createRemoteJWKSet(new URL(url(jwks) + "/cdn-cgi/access/certs"))
  const gate = Deno.serve(loopback, handler(access, fixture.list, keys))
  const readonly = Deno.serve(loopback, handler(access, { ...fixture.list, disposable: false }, keys))
  const writable = Deno.serve(
    loopback,
    handler(access, { ...fixture.list, disposable: false, allowWrites: true }, keys),
  )
  let endpoint = url(gate) + "/tasks/mcp"
  const assertion = await sign()
  const opaque = "oauth:" + crypto.randomUUID()
  let id = 0

  async function request(method: string, params: unknown, jwt: string | null, bearer = opaque) {
    const headers = new Headers({
      authorization: "Bearer " + bearer,
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
    })
    if (method !== "initialize") headers.set("MCP-Protocol-Version", "2025-11-25")
    if (jwt !== null) headers.set("Cf-Access-Jwt-Assertion", jwt)
    const response = await fetch(endpoint, {
      method: "POST",
      headers,
      body: JSON.stringify({
        jsonrpc: "2.0",
        id: method.startsWith("notifications/") ? undefined : ++id,
        method,
        params,
      }),
    })
    const text = await response.text()
    const wire = JSON.stringify([...response.headers]) + text
    for (
      const forbidden of [
        assertion,
        opaque,
        fixture.auth.password,
        fixture.other.password,
        fixture.serverUrl,
        fixture.home,
        access.owner,
        access.issuer,
        access.audience,
        "EVENT-MARKER",
        "OTHER-IDENTITY-MARKER",
        "EXCLUDED-LIST-MARKER",
        "/pilot/",
        "/other/",
      ]
    ) {
      ok(!wire.includes(forbidden), "private data in MCP response")
    }
    return { status: response.status, body: text ? JSON.parse(text) : null }
  }
  async function rpc(method: string, params: unknown = {}) {
    const response = await request(method, params, assertion)
    equal(response.status, 200)
    return response.body
  }
  function call(name: string, args: Record<string, unknown> = {}) {
    return rpc("tools/call", { name, arguments: args })
  }
  async function value(name: string, args: Record<string, unknown>) {
    const reply = await call(name, args)
    ok(reply.result && !reply.result.isError, name + " failed")
    return JSON.parse(reply.result.content[0].text)
  }
  try {
    await t.step(
      "missing, bearer-only, malformed, wrong audience/issuer, expired, future and forged assertions fail",
      async () => {
        const anonymous = await fetch(endpoint, { method: "POST" })
        equal(anonymous.status, 401)
        await anonymous.body?.cancel()
        equal((await request("tools/list", {}, null, assertion)).status, 401)
        equal(
          (await request("tools/list", {}, await sign({ email: "another@example.invalid" }))).status,
          403,
        )
        for (
          const jwt of [
            "bad",
            await sign({ aud: ["different"] }),
            await sign({ iss: "https://wrong.invalid" }),
            await sign({ exp: now - 1 }),
            await sign({ exp: undefined }),
            await sign({ email: undefined }),
            await sign({ nbf: now + 300 }),
            await sign({}, (await generateKeyPair("RS256")).privateKey),
          ]
        ) {
          equal(await request("tools/list", {}, jwt), { status: 401, body: null })
        }
      },
    )
    await t.step("only the Tasks path and its own audience are accepted", async () => {
      for (const path of ["/mcp", "/tasks", "/tasks/mcp/", "/paperless/mcp", "/tasks%2Fmcp"]) {
        const response = await fetch(url(gate) + path, {
          method: "POST",
          headers: { "Cf-Access-Jwt-Assertion": assertion },
        })
        equal(response.status, 404)
        await response.body?.cancel()
      }
      for (const aud of [["shared-host"], ["paperless"], [access.audience, "paperless"]]) {
        equal(await request("tools/list", {}, await sign({ aud })), {
          status: 401,
          body: null,
        })
      }
    })
    await t.step("initialize negotiates 2025-11-25 and lists exactly four fixture tools", async () => {
      const hello = await rpc("initialize", {
        protocolVersion: "2025-11-25",
        capabilities: {},
        clientInfo: { name: "fixture", version: "1" },
      })
      equal(hello.result.protocolVersion, "2025-11-25")
      equal((await request("notifications/initialized", {}, assertion)).status, 202)
      const tools = (await rpc("tools/list")).result.tools
      equal(tools.map((tool: { name: string }) => tool.name), [
        "query_todos",
        "get_todo",
        "create_todo",
        "update_todo",
      ])
      for (const tool of tools) {
        equal(tool.annotations.readOnlyHint, ["query_todos", "get_todo"].includes(tool.name))
        ok(
          !("calendarUrl" in tool.inputSchema.properties ||
            "calendarUrls" in tool.inputSchema.properties),
        )
      }
    })
    await t.step("query and get return the seeded task in text and structured results", async () => {
      for (const detail of [false, true]) {
        const result = (await call("query_todos", { includeCompleted: true, detail })).result
        equal(JSON.parse(result.content[0].text), result.structuredContent)
        equal(result.structuredContent.total, 1)
        const task = result.structuredContent.todos[0]
        equal(task.summary, "PILOT-FIXTURE-TASK")
        equal(task.url, "task:sample.ics")
        const single = await call("get_todo", { url: task.url })
        equal(JSON.parse(single.result.content[0].text).summary, task.summary)
      }
    })
    await t.step("calendar, event and delete tools are unknown, including direct calls", async () => {
      for (
        const name of [
          "list_calendars",
          "query_events",
          "get_event",
          "delete_todo",
          "create_event",
          "update_event",
          "delete_event",
          "make_calendar",
          "delete_calendar",
        ]
      ) {
        const answer = await call(name, { url: "task:sample.ics", summary: "WRITE-ATTEMPT" })
        equal(answer.error, { code: -32602, message: "Unknown tool: " + name })
      }
      const item = await fixture.dav(fixture.auth, "GET", "tasks/sample.ics")
      ok(item.includes("PILOT-FIXTURE-TASK") && !item.includes("WRITE-ATTEMPT"))
    })
    await t.step(
      "second identity, sibling task list and event exist but cannot be selected or read",
      async () => {
        for (
          const [account, list, marker] of [
            [fixture.auth, "excluded", "EXCLUDED-LIST-MARKER"],
            [fixture.auth, "events", "EVENT-MARKER"],
            [fixture.other, "tasks", "OTHER-IDENTITY-MARKER"],
          ] as const
        ) {
          ok((await fixture.dav(account, "GET", list + "/sample.ics")).includes(marker))
          const target = fixture.serverUrl + "/" + account.username + "/" + list + "/"
          equal((await call("query_todos", { text: marker })).result.structuredContent.total, 0)
          for (const args of [{ calendarUrl: target }, { calendarUrls: [target] }]) {
            equal((await call("query_todos", args)).result.isError, true)
          }
          equal(
            (await call("create_todo", { calendarUrl: target, summary: "denied" })).result.isError,
            true,
          )
          for (
            const url of [
              target + "sample.ics",
              "task:../" + list + "/sample.ics",
              "task:%2fsecret.ics",
              "task:missing.ics",
            ]
          ) {
            equal((await call("get_todo", { url })).result.isError, true)
            equal(
              (await call("update_todo", { url, etag: '"test"', summary: "denied" })).result.isError,
              true,
            )
          }
        }
      },
    )
    await t.step(
      "create, edit, reject a stale etag, complete and read back a disposable task",
      async () => {
        const created = await value("create_todo", { summary: "DOT-FIXTURE-NEW" })
        const { url, etag } = created
        ok(url.startsWith("task:") && etag)
        const edited = await value("update_todo", { url, etag, summary: "DOT-FIXTURE-EDITED" })
        ok(edited.etag && edited.etag !== etag)
        equal((await call("update_todo", { url, etag, summary: "stale" })).result.isError, true)
        const completed = await value("update_todo", { url, etag: edited.etag, status: "COMPLETED" })
        equal(completed.completion, "completed")
        const task = await value("get_todo", { url })
        equal(task.summary, "DOT-FIXTURE-EDITED")
        equal(task.status, "COMPLETED")
        const filtered = await value("query_todos", { text: "DOT-FIXTURE-EDITED" })
        equal(filtered.total, 0)
        const all = await value("query_todos", { text: "DOT-FIXTURE-EDITED", includeCompleted: true })
        equal(all.total, 1)
        equal(all.todos[0].status, "COMPLETED")
      },
    )
    await t.step("personal mode defaults to the owner path and only readers", async () => {
      const personal = personalList(access.owner, {
        origin: "https://dav.example.invalid",
        password: fixture.auth.password,
      })
      equal(
        personal.url,
        "https://dav.example.invalid/remote.php/dav/calendars/owner%40example.invalid/personal/",
      )
      equal(personal.disposable, false)
      endpoint = url(readonly) + "/tasks/mcp"
      equal((await rpc("tools/list")).result.tools.map((tool: { name: string }) => tool.name), [
        "query_todos",
        "get_todo",
      ])
      for (
        const name of [
          "create_todo",
          "update_todo",
          "delete_todo",
          "query_events",
          "get_event",
          "list_calendars",
        ]
      ) {
        equal((await call(name)).error.code, -32602)
      }
      for (const file of ["import@example.invalid.ics", "legacy%3D42%40example.invalid"]) {
        const body = (await fixture.dav(fixture.auth, "GET", "tasks/sample.ics"))
          .replace("UID:tasks", "UID:" + crypto.randomUUID())
          .replace("PILOT-FIXTURE-TASK", "IMPORTED-TASK")
        await fixture.dav(fixture.auth, "PUT", "tasks/" + file, body)
        equal((await call("get_todo", { url: "task:" + file })).result.isError, true)
      }
      const imported = (await call("query_todos", { text: "IMPORTED-TASK" })).result.structuredContent
      equal(imported.total, 2)
      for (const task of imported.todos) {
        ok(/^task:[a-f0-9-]{36}$/.test(task.url))
        const read = await call("get_todo", { url: task.url })
        equal(JSON.parse(read.result.content[0].text).url, task.url)
      }
      const query = await call("query_todos", { text: "PILOT-FIXTURE-TASK" })
      const ref = query.result.structuredContent.todos[0].url
      const read = await call("get_todo", { url: ref })
      equal(JSON.parse(read.result.content[0].text).summary, "PILOT-FIXTURE-TASK")
    })
    await t.step(
      "opted-in personal mode supports guarded writes using opaque task URLs",
      async () => {
        endpoint = url(writable) + "/tasks/mcp"
        const tools = (await rpc("tools/list")).result.tools
        equal(tools.map((tool: { name: string }) => tool.name), [
          "query_todos",
          "get_todo",
          "create_todo",
          "update_todo",
        ])
        for (const tool of tools) {
          equal(tool.annotations.destructiveHint, tool.name === "update_todo")
        }
        for (
          const name of [
            "delete_todo",
            "query_events",
            "get_event",
            "create_event",
            "list_calendars",
          ]
        ) {
          equal((await call(name)).error.code, -32602)
        }
        const created = await value("create_todo", { summary: "WRITABLE-TASK" })
        const ref = created.url
        ok(/^task:[a-f0-9-]{36}$/.test(ref))
        for (const [url, etag] of [["task:sample.ics", created.etag], [ref, "*"], [ref, ""]]) {
          equal((await call("update_todo", { url, etag, summary: "denied" })).result.isError, true)
        }
        const edit = await value("update_todo", { url: ref, etag: created.etag, summary: "EDITED" })
        equal(
          (await call("update_todo", { url: ref, etag: created.etag, summary: "stale" })).result
            .isError,
          true,
        )
        await value("update_todo", { url: ref, etag: edit.etag, status: "COMPLETED" })
        const read = await value("get_todo", { url: ref })
        equal(read.status, "COMPLETED")
        equal(read.summary, "EDITED")
        const imported = await value("query_todos", { text: "IMPORTED-TASK" })
        equal(imported.total, 2)
        for (const task of imported.todos) {
          await value("update_todo", { url: task.url, etag: task.etag, summary: "EDITED-IMPORT" })
          equal((await value("get_todo", { url: task.url })).summary, "EDITED-IMPORT")
        }
      },
    )
  } finally {
    await Promise.all([
      gate.shutdown(),
      readonly.shutdown(),
      writable.shutdown(),
      jwks.shutdown(),
      fixture.close(),
    ])
  }
  await t.step(
    "fixture is reaped, its private store removed and all five listeners closed",
    async () => {
      await fixture.status
      for (const uri of [url(gate), url(readonly), url(writable), url(jwks), fixture.serverUrl]) {
        const conn = await Deno.connect({ hostname: "127.0.0.1", port: Number(new URL(uri).port) })
          .catch(() => null)
        conn?.close()
        equal(conn, null)
      }
      equal(await Deno.stat(fixture.home).catch((e) => e instanceof Deno.errors.NotFound), true)
    },
  )
})
