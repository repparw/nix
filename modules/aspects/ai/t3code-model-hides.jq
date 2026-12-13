# Emit { "<instance>": { hides: [...], keeps: [...] }, ... } for T3 Code's
# providerModelPreferences.*.hiddenModels.
#
# Inputs:
#   .          -> models.dev catalog (or {} if offline)
#   $caches    -> { "<instance>": [...slugs], ... } from ~/.t3/caches/*.json
#   $drivers   -> { "<instance>": "<driver>", ... } from providerInstances

def is_free:
  (.cost == null) or ((.cost.input // 0) == 0 and (.cost.output // 0) == 0);

def is_deprecated: .status == "deprecated";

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
  sort_by(.template)
  | group_by(.template)
  | map((map(.version) | max) as $max | map(select(.version == $max) | .slug))
  | add // [];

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
    nvidia:                  { mode: "latest", keep_templates: [
                                 "stepfun-ai/step-{v}-preview",
                                 "stepfun-ai/step-{v}",
                                 "z-ai/glm-{v}-flash",
                                 "minimaxai/minimax-m{v}-flash"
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
       elif $rule.mode == "latest" then
         ($live | map(select(($models[.] // null) as $m | ($m == null) or ($m | is_deprecated | not)))) as $live_ok
         | ($all | map(select(($models[.] // null) as $m | ($m == null) or ($m | is_deprecated | not)))) as $all_ok
         | latest_families($live_ok; $all_ok; $rule.keep_templates)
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
      elif driver_latest[$driver] != null then
        ($caches[$instance] // [] | map(strings)) as $all
        | (driver_latest_keeps($driver; $all)) as $keeps
        | { ($instance): { keeps: $keeps, hides: (($all - $keeps) | unique) } }
      else
        empty
      end
  ) | add // {})
