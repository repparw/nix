import {
  createCalDavClient,
  createMcpHttpHandler,
  createMcpServer,
  QueryEngine,
  registerTodoTools,
} from "./readers.ts"
import { createRemoteJWKSet, jwtVerify } from "./jose/dist/webapi/index.js"
import { startFixture } from "./fixture.ts"
import { sameResource } from "@spy4x/caldav/url"

interface Access {
  issuer: string
  audience: string
  owner: string
}

interface List {
  url: string
  auth: { username: string; password: string }
  disposable: boolean
  allowWrites?: boolean
}

export function personalList(owner: string, personal: { origin: string; password: string }): List {
  if (
    !personal || typeof personal.origin !== "string" ||
    !/^https:\/\/[a-z0-9.-]+$/.test(personal.origin) ||
    typeof personal.password !== "string" || !personal.password.trim()
  ) {
    throw new Error("Invalid Nextcloud configuration")
  }
  return {
    url: personal.origin + "/remote.php/dav/calendars/" + encodeURIComponent(owner) + "/personal/",
    auth: { username: owner, password: personal.password },
    disposable: false,
  }
}

function taskServer({ url: list, auth, disposable, allowWrites = false }: List) {
  const writable = disposable || allowWrites
  if (disposable && !/^http:\/\/127\.0\.0\.1:\d+\/pilot\/tasks\/$/.test(list)) {
    throw new Error("Invalid disposable fixture URL")
  }
  // Imported Nextcloud tasks can use a UID as the filename, without an .ics suffix.
  // Accept only a single segment, including literal or escaped @ and =.
  function taskFile(file: string) {
    if (disposable) return /^[\w.-]+\.ics$/.test(file)
    return file !== "." && file !== ".." && /^(?:[\w.@=-]|%40|%3[dD])+$/.test(file)
  }
  const references = new Map<string, string>()
  const client = createCalDavClient({
    serverUrl: list,
    auth,
    allowHttp: list.startsWith("http://127.0.0.1:"),
    maxRedirects: 0,
    fetch(input, init) {
      const url = String(input)
      const method = init?.method
      const file = url.slice(list.length)
      const item = url.startsWith(list) && taskFile(file)
      if ((url === list && method === "REPORT") || (item && method === "GET")) {
        return fetch(input, init)
      }
      if (item && writable && method === "PUT") {
        const headers = new Headers(init?.headers)
        const create = headers.get("if-none-match") === "*"
        const edit = references.has(file) && headers.has("if-match")
        if (create || edit) return fetch(input, init)
      }
      throw new Error("Outside task scope")
    },
  })
  // The configured list is the entire DAV inventory. Never enumerate account homes.
  const engine = new QueryEngine({
    ...client,
    discover: () =>
      Promise.resolve({
        success: true,
        output: { principalUrl: list, homeUrls: [list] },
        error: null,
      }),
    listCalendars: () =>
      Promise.resolve({
        success: true,
        output: [{ url: list, displayName: "Tasks", components: ["VTODO"] }],
        error: null,
      }),
  }, { zone: "America/Argentina/Buenos_Aires" })
  const mcp = createMcpServer({ name: "tasks-mcp", version: "3.1.0" })

  // Only issue references to tasks seen in this process. DAV paths stay private.
  const issued = new Map<string, string>()
  function publicTask(task: unknown) {
    if (
      !task || typeof task !== "object" || !("url" in task) ||
      typeof task.url !== "string" || !sameResource(new URL(".", task.url), list)
    ) throw new Error()
    const file = task.url.slice(task.url.lastIndexOf("/") + 1)
    if (!taskFile(file)) throw new Error()
    const url = references.get(file) ?? "task:" + (disposable ? file : crypto.randomUUID())
    references.set(file, url)
    issued.set(url, file)
    const item = { ...task, url }
    if ("calendarUrl" in item) delete item.calendarUrl
    if ("todo" in item) delete item.todo
    return item
  }

  const descriptions: Record<string, string> = {
    query_todos: "Search the owner's task list. Returns open tasks unless includeCompleted is set.",
    get_todo: "Read one task using the task URL returned by query_todos.",
  }
  if (writable) {
    descriptions.create_todo = "Create a task in this list. Returns its task URL and etag."
    descriptions.update_todo =
      "Edit a task using its current etag. COMPLETED advances a repeating task or completes a one-off task."
  }
  registerTodoTools({
    registerTool(definition, invoke) {
      const name = definition.name
      if (!Object.hasOwn(descriptions, name)) return
      const inputSchema = {
        ...definition.inputSchema,
        properties: { ...definition.inputSchema.properties },
      }
      delete inputSchema.properties.calendarUrl
      delete inputSchema.properties.calendarUrls
      delete inputSchema.properties.uid
      if (inputSchema.required) {
        inputSchema.required = inputSchema.required.filter((key) => key !== "calendarUrl")
      }
      const annotations = definition.annotations?.readOnlyHint
        ? { ...definition.annotations, destructiveHint: false }
        : definition.annotations
      const tool = { ...definition, annotations, description: descriptions[name]!, inputSchema }
      mcp.tool(tool, async (args) => {
        try {
          if (name === "query_todos" || name === "create_todo") {
            const result = await invoke({ ...args, calendarUrl: list })
            if (name === "create_todo") return publicTask(result)
            if (
              result && typeof result === "object" && "todos" in result && Array.isArray(result.todos) &&
              !("failedCalendars" in result)
            ) return { ...result, todos: result.todos.map(publicTask) }
          } else if (typeof args.url === "string" && issued.has(args.url)) {
            return publicTask(await invoke({ ...args, url: list + issued.get(args.url)! }))
          }
        } catch {
          // Upstream diagnostics can contain the private collection URL.
        }
        throw new Error("Task operation failed. Query again for the current task URL and etag.")
      })
    },
  }, engine)
  return createMcpHttpHandler(mcp)
}

export function handler(
  { issuer, audience, owner }: Access,
  list: List,
  keys = createRemoteJWKSet(new URL(issuer + "/cdn-cgi/access/certs")),
) {
  if (
    typeof issuer !== "string" || !/^https:\/\/[a-z0-9-]+\.cloudflareaccess\.com$/.test(issuer) ||
    typeof audience !== "string" || !audience.trim() || typeof owner !== "string" ||
    !/^[^@\s/]+@[^@\s/]+$/.test(owner)
  ) throw new Error("Invalid Access configuration")
  const serve = taskServer(list)
  return async (req: Request) => {
    if (new URL(req.url).pathname !== "/tasks/mcp") return new Response(null, { status: 404 })
    // The OAuth bearer is opaque. Only Access's signed assertion identifies the caller.
    try {
      const { payload } = await jwtVerify(req.headers.get("cf-access-jwt-assertion") ?? "", keys, {
        issuer,
        audience,
        algorithms: ["RS256"],
        requiredClaims: ["exp", "email"],
      })
      // jose accepts a matching member of a list. Reject grants shared with another app.
      if (Array.isArray(payload.aud) && payload.aud.length !== 1) {
        return new Response(null, { status: 401 })
      }
      if (payload.email !== owner) return new Response(null, { status: 403 })
    } catch {
      return new Response(null, { status: 401 })
    }
    return serve(req)
  }
}

if (import.meta.main) {
  let access
  try {
    access = JSON.parse(
      await Deno.readTextFile(Deno.env.get("CREDENTIALS_DIRECTORY") + "/access.json"),
    )
  } catch {
    throw new Error("Cannot read Tasks MCP credentials")
  }
  const fixture = "personal" in access ? null : await startFixture()
  try {
    const list = fixture ? fixture.list : {
      ...personalList(access.owner, access.personal),
      allowWrites: Deno.args[1] === "--allow-writes",
    }
    const controller = new AbortController()
    Deno.addSignalListener("SIGTERM", () => controller.abort())
    Deno.addSignalListener("SIGINT", () => controller.abort())
    const server = Deno.serve({
      hostname: "127.0.0.1",
      port: Number(Deno.args[0]),
      signal: controller.signal,
    }, handler(access, list))
    if (fixture && await Promise.race([server.finished, fixture.status])) {
      await server.shutdown()
      throw new Error("DAV fixture exited")
    }
    await server.finished
  } finally {
    await fixture?.close()
  }
}
