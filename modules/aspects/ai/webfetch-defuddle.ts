import { execFile } from "node:child_process"
import { promisify } from "node:util"
import { Plugin } from "@opencode/plugin"

const run = promisify(execFile)
const DEFUDDLE = "@defuddle@"
const MAX_CHARS = 50_000

export default Plugin.define({
  id: "local.webfetch-defuddle",
  async setup(ctx) {
    await ctx.tool.transform((editor) => {
      editor.add({
        name: "webfetch",
        description: "Fetch a web page as clean Markdown using defuddle.",
        input: {
          type: "object",
          properties: { url: { type: "string" } },
          required: ["url"],
          additionalProperties: false,
        },
        execute: async (input, { signal }) => {
          const { url } = input as { url: string }
          const { stdout } = await run(DEFUDDLE, ["parse", url, "--md"], {
            signal,
            timeout: 30_000,
          })
          const text = stdout.trim()
          if (!text) throw new Error("defuddle returned empty output")
          return { content: text.slice(0, MAX_CHARS) }
        },
      })
    })
  },
})
