{ den, ... }:
{
  den.aspects.ai.provides.opencode = {
    homeManager =
      {
        lib,
        pkgs,
        ...
      }:
      let
        defuddle = lib.getExe pkgs.defuddle;
      in
      {
        xdg.configFile."opencode/plugins/webfetch-defuddle.ts".text = ''
          import { execFile } from "node:child_process"
          import { promisify } from "node:util"
          import { Plugin } from "@opencode/plugin"

          const run = promisify(execFile)
          const DEFUDDLE = ${builtins.toJSON defuddle}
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
        '';
        programs.opencode = {
          enable = true;
          # T3's MCP gateway serves the shared MCPs from ~/.config/mcp/mcp.json.
          enableMcpIntegration = false;
          mutableSettings = true;
          settings = {
            disabled_providers = [ "opencode-go" ];
            small_model = "opencode/muse-spark-1.3-contributor-free";
            # GitHub Student/Free Copilot plans only allow Auto model
            # selection; this plugin adds the github-copilot/auto router
            # models so the Copilot provider lists anything at all.
            plugins = [
              "@klconsultancy/opencode-copilot-auto@1.0.1"
            ];
            permission = {
              "*" = {
                "*" = "allow";
              };
              "browse_*" = {
                "*" = "ask";
              };
            };
          };
        };
      };
  };
  perSystem = { config, pkgs, ... }: {
    packages.opencode = pkgs.opencode;
  };
}
