# Emit { "<instance>": { hides: [...], keeps: [...] }, ... } for T3 Code's
# providerModelPreferences.*.hiddenModels.
#
# Inputs:
#   .          -> models.dev catalog (or {} if offline); metadata overlay only
#   $caches    -> { "<instance>": [...slugs], ... } from ~/.t3/caches/*.json;
#                 primary slug source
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

def latest_per_family_primary($primary):
  sort_by(.template)
  | group_by(.template)
  | map(
      (map(select(.slug as $slug | $primary | index($slug) != null))) as $primary_group
      | if ($primary_group | length) > 0 then $primary_group else . end
    )
  | map((map(.version) | max) as $max | map(select(.version == $max) | .slug))
  | add // [];

def latest_per_family:
  latest_per_family_primary([]);

def with_family:
  slug_family as $f | { slug: ., template: $f.template, version: $f.version };

def latest_families($primary; $fallback; $templates):
  ($primary | map(with_family)) as $p
  | ($fallback | map(with_family)) as $f
  | [ $templates[] as $t
      | ($p | map(select(.template == $t))) as $pm
      | (if ($pm | length) > 0 then $pm else ($f | map(select(.template == $t))) end)
      | latest_per_family[] ]
  | unique;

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
    opencode:                { mode: "free", keep: [] },
    orcarouter:              { mode: "free", suffix: "-free", extra_free: [ "orcarouter/free" ], keep: [] },
    openrouter:              { mode: "free", suffix: ":free", extra_free: [ "openrouter/free" ], keep: [ "meta/muse-ember" ] }
  };

def driver_latest:
  { codex: true, antigravity: true };

def driver_latest_keeps($driver; $slugs):
  ($slugs | map(with_family)
   | map(select(
       if $driver == "codex" then
         (.version | length) > 0 and (.template | test("^gpt-\\{v\\}-[a-z]+$"))
       elif $driver == "antigravity" then
         .template as $t
         | (($t | test("^gemini-\\{v\\}-(neon|carbon|hydrogen)$"))
            or ($t | test("^claude-(opus|sonnet)-\\{v\\}$"))
            or ($t | test("^gemini-pro-orchestrator(-(v?\\{v\\}|[a-z]+))*$")))
       else false end))
   | latest_per_family);

def eval_opencode_provider($catalog; $live_slugs; $id; $rule):
  ($catalog[$id].models // {}) as $models
  | ($live_slugs | map(strings | select(startswith($id + "/")) | ltrimstr($id + "/")) | unique) as $live
  | ((($models | keys) + $live) | unique) as $all
  | ($rule.hide_families // []) as $hide_families
  | ($live | map(select(allowed($models; $hide_families)))) as $live_ok
  | ($all | map(select(allowed($models; $hide_families)))) as $all_ok
  | (if $rule.mode == "allowlist" then
       ($rule.keep // []) | unique
     elif $rule.mode == "latest" then
       latest_families($live_ok; $all_ok; $rule.keep_templates)
     elif ($rule.suffix // null) != null then
       ($rule.suffix) as $sfx
       | ($rule.extra_free // []) as $extra
       | ($all_ok | map(select(
           (endswith($sfx) or (. as $k | $extra | index($k) != null))
           and free_allowed($models)
         ))
           + ($rule.keep // []))
       | unique
     else
       ($all_ok | map(select(free_allowed($models))) | map(with_family)
        | latest_per_family_primary($live_ok))
       + ($rule.keep // [])
       | unique
     end) as $keeps_raw
  | ($keeps_raw | map(select(allowed($models; $hide_families))) | unique) as $keeps
  | {
      keeps: ($keeps | map($id + "/" + .)),
      hides: (($all - $keeps) | map($id + "/" + .))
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
