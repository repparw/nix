# Emit { "<instance>": { hides: [...], keeps: [...] }, ... } for T3 Code's
# providerModelPreferences.*.hiddenModels.
#
# Inputs:
#   .          -> models.dev catalog (or {} if offline)
#   $caches    -> { "<instance>": [...slugs], ... } from ~/.t3/caches/*.json
#   $drivers   -> { "<instance>": "<driver>", ... } from providerInstances
#
# Two primitives:
#   allowlist: hide every known model for the provider/driver except `keep`
#   free:      keep only free models (matching `suffix` or `extra_free` when
#              configured, or latest non-deprecated per family otherwise),
#              plus explicit `keep` overrides; hide everything else

def is_free:
  (.cost == null) or ((.cost.input // 0) == 0 and (.cost.output // 0) == 0);

def is_deprecated: .status == "deprecated";

# Latest non-deprecated model(s) per family (plus family-less non-deprecated).
def latest_ids:
  to_entries
  | map(select(.value | is_deprecated | not) | .value + { __id: .key }) as $live
  | ($live | map(select((.family // "") == "") | .__id)) as $nofamily
  | ($live | map(select((.family // "") != "")) | group_by(.family) | map(
      (map(select(.__id | endswith("-latest")) | .__id)) as $alias
      | if ($alias | length) > 0 then
          $alias
        else
          (map(.release_date // "") | max) as $newest
          | map(select((.release_date // "") == $newest) | .__id)
        end
    ) | add // []) as $family_keeps
  | ($nofamily + $family_keeps) | unique;

def opencode_rules:
  {
    google:                  { mode: "allowlist", keep: [ "gemini-4-neon" ] },
    mistral:                 { mode: "allowlist", keep: [ "mistral-large-latest" ] },
    "cloudflare-workers-ai": { mode: "allowlist", keep: [ "@cf/thinkingmachines/inkling-2-small" ] },
    nvidia:                  { mode: "allowlist", keep: [
                                 "stepfun-ai/step-5-preview",
                                 "z-ai/glm-5.3-flash",
                                 "minimaxai/minimax-m3.1-flash"
                               ] },
    groq:                    { mode: "allowlist", keep: [] },
    huggingface:             { mode: "allowlist", keep: [] },
    "opencode-go":           { mode: "allowlist", keep: [] },
    opencode:                { mode: "free", keep: [] },
    orcarouter:              { mode: "free", suffix: "-free", extra_free: [ "orcarouter/free" ], keep: [] },
    openrouter:              { mode: "free", suffix: ":free", extra_free: [ "openrouter/free" ], keep: [ "meta/muse-ember" ] }
  };

def driver_allowlists:
  {
    codex: [
      "gpt-6.2-sol",
      "gpt-6.2-astra",
      "gpt-6.1-terra",
      "gpt-6-luna"
    ],
    antigravity: [
      "gemini-4-neon",
      "gemini-4-carbon",
      "gemini-4-hydrogen",
      "claude-opus-5-5",
      "claude-sonnet-5-5",
      "gemini-pro-orchestrator",
      "gemini-pro-orchestrator-argon"
    ]
  };

def eval_opencode_provider($catalog; $live_slugs; $id; $rule):
  ($catalog[$id].models // {}) as $models
  | ($live_slugs | map(strings | select(startswith($id + "/")) | ltrimstr($id + "/"))) as $live
  | ((($models | keys) + $live) | unique) as $all
  | if $rule.mode == "free" and ($rule.suffix // null) == null and ($models | length) == 0 then
      {
        keeps: (($rule.keep // []) | unique | map($id + "/" + .)),
        hides: []
      }
    else
      (if $rule.mode == "allowlist" then
         ($rule.keep // []) | unique
       else
         ($rule.suffix // null) as $sfx
         | ($rule.extra_free // []) as $extra
         | (if $sfx != null then
              $all | map(select(
                (endswith($sfx) or (. as $k | $extra | index($k) != null))
                and (($models[.] // null) as $m | ($m == null) or (($m | is_deprecated | not) and ($m | is_free)))
              ))
            else
              ($models | latest_ids) | map(select($models[.] | is_free))
            end)
         | (. + ($rule.keep // [])) | unique
       end) as $keeps
      | {
          keeps: ($keeps | map($id + "/" + .)),
          hides: (($all - $keeps) | map($id + "/" + .))
        }
    end;

. as $catalog
| ($drivers | to_entries | map(
    .key as $instance
    | .value as $driver
    | if $driver == "opencode" then
        { ($instance): (
            [ opencode_rules | to_entries[]
              | eval_opencode_provider($catalog; ($caches[$instance] // []); .key; .value) ]
            | { hides: (map(.hides) | add // [] | unique), keeps: (map(.keeps) | add // [] | unique) }
          ) }
      elif driver_allowlists[$driver] != null then
        (driver_allowlists[$driver]) as $keeps
        | ($caches[$instance] // [] | map(strings)) as $all
        | { ($instance): { keeps: $keeps, hides: (($all - $keeps) | unique) } }
      else
        empty
      end
  ) | add // {})
