# Emit { "<instance>": { hides: [...], keeps: [...] }, ... } for T3 Code's
# providerModelPreferences.*.hiddenModels.
#
# Inputs:
#   .          -> models.dev catalog (or {} if offline); metadata overlay only
#   $caches    -> { "<instance>": [...slugs], ... } from ~/.t3/caches/*.json;
#                 sole slug source
#   $drivers   -> { "<instance>": "<driver>", ... } from providerInstances

def is_free:
  (.cost == null) or ((.cost.input // 0) == 0 and (.cost.output // 0) == 0);

def is_deprecated: .status == "deprecated";

def supports_tools: .tool_call == true;

def allowed($models; $hide_families):
  ($models[.] // null) as $m
  | ($m == null)
    or (
      ($m | is_deprecated | not)
      and ($m | supports_tools)
      and ((($hide_families // []) | index($m.family // "")) == null)
    );

def free_allowed($models):
  ($models[.] // null) as $m
  | ($m == null) or ($m | is_free);

def slug_family:
  split("-") as $parts
  | ([range(0; $parts | length)
      | select($parts[.] | test("^[A-Za-z/@]*[0-9]+(\\.[0-9]+)*[A-Za-z]*$"))] | first // null) as $start
  | if $start == null then
      { template: ., version: [] }
    else
      ($parts[$start] | capture("^(?<pre>[A-Za-z/@]*)(?<ver>[0-9]+(?:\\.[0-9]+)*)(?<suf>[A-Za-z]*)$")) as $cap
      | (if ($cap.ver | contains(".")) or ($cap.suf != "") then $start
         else
           reduce range($start + 1; $parts | length) as $i ($start;
             if . == $i - 1 and ($parts[$i] | test("^(0|[1-9][0-9]?)$")) then $i else . end)
         end) as $end_idx
      | {
          template: (($parts[:$start] + [($cap.pre + "{v}" + $cap.suf)] + $parts[$end_idx + 1:]) | join("-")),
          version: ((($cap.ver | split(".")) + [range($start + 1; $end_idx + 1) | $parts[.]]) | map(tonumber))
        }
    end;

def latest_per_family:
  group_by(.template)
  | map((map(.version) | max) as $max | map(select(.version == $max) | .slug))
  | add // [];

def with_family:
  slug_family as $f | { slug: ., template: $f.template, version: $f.version };

def opencode_rules:
  {
    google:                  { mode: "latest", keep_templates: [ "gemini-{v}-neon" ] },
    mistral:                 { mode: "allowlist", keep: [ "mistral-large-latest" ] },
    "cloudflare-workers-ai": { mode: "latest", keep_templates: [ "@cf/thinkingmachines/inkling-{v}-small" ] },
    nvidia:                  { mode: "free", hide_families: [
                                 "nemotron-bolt",
                                 "nemotron-nano",
                                 "nemotron-lightning",
                                 "laguna-xs",
                                 "inkling-mini",
                                 "inkling-small"
                               ] },
    opencode:                { mode: "free" },
    orcarouter:              { mode: "free", suffix: "-free", extra_free: [ "orcarouter/free" ] },
    openrouter:              { mode: "free", suffix: ":free", extra_free: [ "openrouter/free" ], keep: [ "meta/muse-ember" ] }
  };

def driver_latest:
  { codex: true, antigravity: true };

def driver_latest_keeps($driver; $slugs):
  ($slugs | map(with_family)) as $models
  | (if $driver == "codex" then
       $models
       | map(select((.version | length) > 0 and (.template | test("^gpt-\\{v\\}-[a-z]+$"))))
       | latest_per_family
     elif $driver == "antigravity" then
       ($models | map(select(.template == "gemini-{v}-helium")) | latest_per_family) as $versioned_helium
       | (if $slugs | index("gemini-helium") != null then ["gemini-helium"]
          else $versioned_helium end) as $helium
       | ($models
          | map(select(
              .template == "gemini-{v}-neon"
              or (.template | test("^claude-(opus|sonnet)-\\{v\\}$"))
              or (($helium | length) == 0 and .template == "gemini-{v}-hydrogen")
            ))
          | latest_per_family) + $helium
     else [] end);

def eval_opencode_provider($catalog; $live_slugs; $id; $rule):
  ($catalog[$id].models // {}) as $models
  | ($live_slugs | map(strings | select(startswith($id + "/")) | ltrimstr($id + "/")) | unique) as $live
  | ($live | map(select(allowed($models; $rule.hide_families)))) as $eligible
  | (if $rule.mode == "allowlist" then
       $eligible | map(select(IN($rule.keep[])))
     elif $rule.mode == "latest" then
       $eligible | map(with_family | select(.template | IN($rule.keep_templates[]))) | latest_per_family
     elif $rule.suffix != null then
       $eligible | map(select(
         IN($rule.keep[]?) or
         ((endswith($rule.suffix) or IN($rule.extra_free[])) and free_allowed($models))
       ))
     else
       $eligible | map(select(free_allowed($models)) | with_family) | latest_per_family
     end) as $keeps
  | {
      keeps: ($keeps | map($id + "/" + .)),
      hides: (($live - $keeps) | map($id + "/" + .))
    };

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
      elif driver_latest[$driver] != null then
        ($caches[$instance] // [] | map(strings)) as $all
        | (driver_latest_keeps($driver; $all)) as $keeps
        | { ($instance): { keeps: $keeps, hides: (($all - $keeps) | unique) } }
      else
        empty
      end
  ) | add // {})
