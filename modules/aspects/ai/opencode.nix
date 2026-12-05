{ den, ... }:
{
  den.aspects.ai.provides.opencode = {
    homeManager =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        json5 = pkgs.python3Packages.toPythonApplication pkgs.python3Packages.json5;
        defuddle = lib.getExe pkgs.defuddle;
      in
      {
        home.activation.t3codeModelHides = lib.hm.dag.entryAfter [ "t3codeSettingsActivation" ] (
          let
            jq = lib.getExe pkgs.jq;
            curl = lib.getExe pkgs.curl;
            json5Exe = lib.getExe json5;
            modelHidesJq = pkgs.writeText "opencode-model-hides.jq" (
              builtins.readFile ./opencode-model-hides.jq
            );
          in
          ''
            settings="${config.home.homeDirectory}/.t3/userdata/settings.json"
            caches_dir="${config.home.homeDirectory}/.t3/caches"
            if [ ! -e "$settings" ]; then
              echo '{}' > "$settings"
            fi
            cache_files=()
            for h in opencode codex codex_2 antigravity; do
              [ -f "$caches_dir/$h.json" ] && cache_files+=("$caches_dir/$h.json")
            done
            if [ "''${#cache_files[@]}" -gt 0 ]; then
              caches=$(${jq} -n '
                reduce inputs as $in ({};
                  .[input_filename | split("/")[-1] | rtrimstr(".json")] = [($in.models // [])[].slug | strings]
                )
              ' "''${cache_files[@]}" 2>/dev/null) || caches='{}'
            else
              caches='{}'
            fi
            result=$(({ ${curl} -fsS -m 60 https://models.dev/api.json 2>/dev/null || echo '{}'; }) \
              | ${jq} -c --argjson caches "$caches" -f ${modelHidesJq} 2>/dev/null) || result=
            if [ -n "''${result:-}" ]; then
              tmp=$(mktemp "$settings.XXXXXX")
              if ${json5Exe} --as-json "$settings" \
                | ${jq} --argjson result "$result" \
                  'reduce ($result | to_entries[]) as $entry (.;
                    .providerModelPreferences[$entry.key].hiddenModels = (
                      (((.providerModelPreferences[$entry.key].hiddenModels // []) - $entry.value.keeps) + $entry.value.hides)
                      | unique
                    )
                  )' > "$tmp"; then
                mv "$tmp" "$settings"
              else
                rm -f "$tmp"
                exit 1
              fi
            fi
          ''
        );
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
          enableMcpIntegration = true;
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
