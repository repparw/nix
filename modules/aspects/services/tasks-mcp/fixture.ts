// The deployed pilot and the sandbox check both start from an empty, private DAV store.
export async function startFixture() {
  const listener = Deno.listen({ hostname: "127.0.0.1", port: 0 })
  const address = "127.0.0.1:" + listener.addr.port
  listener.close()
  const serverUrl = "http://" + address
  const home = await Deno.makeTempDir({ prefix: "tasks-mcp-" })
  const auth = { username: "pilot", password: crypto.randomUUID() }
  const other = { username: "other", password: crypto.randomUUID() }
  let child: Deno.ChildProcess | undefined
  async function close() {
    try {
      if (child) {
        try {
          child.kill("SIGTERM")
        } catch (e) {
          if (!(e instanceof Deno.errors.NotFound)) throw e
        }
        await child.status
      }
    } finally {
      await Deno.remove(home, { recursive: true })
    }
  }

  async function dav(who: typeof auth, method: string, path: string, body?: string) {
    const response = await fetch(serverUrl + "/" + who.username + "/" + path, {
      method,
      body,
      redirect: "error",
      signal: AbortSignal.timeout(5000),
      headers: {
        authorization: "Basic " + btoa(who.username + ":" + who.password),
        depth: "0",
        "content-type": method === "PUT" ? "text/calendar" : "application/xml",
      },
    })
    const text = await response.text()
    if (!response.ok) throw new Error("Fixture " + method + " failed (" + response.status + ")")
    return text
  }

  async function seed(who: typeof auth, list: string, marker: string, component = "VTODO") {
    await dav(
      who,
      "MKCALENDAR",
      list + "/",
      '<C:mkcalendar xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">' +
        "<D:set><D:prop><D:displayname>" + list + "</D:displayname>" +
        '<C:supported-calendar-component-set><C:comp name="' + component + '"/>' +
        "</C:supported-calendar-component-set></D:prop></D:set></C:mkcalendar>",
    )
    await dav(
      who,
      "PUT",
      list + "/sample.ics",
      [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//fixture//EN",
        "BEGIN:" + component,
        "UID:" + list,
        "SUMMARY:" + marker,
        component === "VTODO" ? "STATUS:NEEDS-ACTION" : "DTSTART:20261220T100000Z",
        "END:" + component,
        "END:VCALENDAR",
        "",
      ].join("\r\n"),
    )
  }

  try {
    await Deno.writeTextFile(
      home + "/users",
      [auth, other].map(
        (user) => user.username + ":" + user.password + "\n",
      ).join(""),
      { mode: 0o600 },
    )
    await Deno.writeTextFile(
      home + "/config",
      [
        "[server]",
        "hosts = " + address,
        "[auth]",
        "type = htpasswd",
        "htpasswd_filename = " + home + "/users",
        "htpasswd_encryption = plain",
        "[rights]",
        "type = owner_only",
        "[storage]",
        "filesystem_folder = " + home + "/storage",
        "[logging]",
        "level = error",
        "",
      ].join("\n"),
    )
    child = new Deno.Command(Deno.env.get("RADICALE_BIN")!, {
      args: ["--config", home + "/config"],
      clearEnv: true,
      env: { HOME: home },
    }).spawn()
    for (let attempt = 0;; attempt++) {
      try {
        const socket = await Deno.connect({ hostname: "127.0.0.1", port: listener.addr.port })
        socket.close()
        break
      } catch (e) {
        if (attempt >= 100) throw e
        await new Promise((resolve) => setTimeout(resolve, 100))
      }
    }
    for (const who of [auth, other]) await dav(who, "PROPFIND", "")
    await seed(auth, "tasks", "PILOT-FIXTURE-TASK")
    await seed(auth, "excluded", "EXCLUDED-LIST-MARKER")
    await seed(auth, "events", "EVENT-MARKER", "VEVENT")
    await seed(other, "tasks", "OTHER-IDENTITY-MARKER")
    const list = { url: serverUrl + "/pilot/tasks/", auth, disposable: true }
    return { list, serverUrl, auth, other, dav, close, status: child.status, home }
  } catch (error) {
    await close()
    throw error
  }
}
