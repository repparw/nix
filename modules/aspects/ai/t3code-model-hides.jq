# Emit { "<instance>": { hides: [...], keeps: [...] }, ... } for T3 Code's
# providerModelPreferences.*.hiddenModels.
#
# Inputs:
#   .          -> models.dev catalog (or {} if offline)
#   $caches    -> { "<instance>": [...slugs], ... } from ~/.t3/caches/*.json
#   $drivers   -> { "<instance>": "<driver>", ... } from providerInstances
#
# Three primitives:
#   allowlist: hide every known model for the provider/driver except `keep`
#   latest:    keep only the newest version per configured family template
#              (see `slug_family`), hide older versions of those families and
#              everything else; new releases are kept automatically
#   free:      keep only free models (matching `suffix` or `extra_free` when
#              configured, or latest non-deprecated per family otherwise),
#              plus explicit `keep` overrides; hide everything else
#
# Drivers `codex` and `antigravity` use `latest` over their cache slugs with
# family predicates in `driver_latest_keeps`.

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

# Parse a slug into {template, version} by replacing its first numeric run
# with "{v}". Handles dotted (6.2), dashed (5-5), single (4) and
# letter-prefixed (m3.1) versions; following pure-numeric components belong
# to the version (claude-opus-5-5 -> [5, 5], template "claude-opus-{v}").
# Slugs without digits are their own family with version [].
def slug_family:
  split("-") as $parts
  | ([range(0; $parts | length)
      | select($parts[.] | test("^[A-Za-z/@]*[0-9]+(\\.[0-9]+)*[A-Za-z]*$"))] | first // null) as $start
  | if $start == null then
      { template: ., version: [] }
    else
      ($parts[$start] | capture("^(?<pre>[A-Za-z/@]*)(?<ver>[0-9]+(?:\\.[0-9]+)*)(?<suf>[A-Za-z]*)$")) as $cap
      | (if ($cap.ver | contains(".")) then $start
         else
           reduce range($start + 1; $parts | length) as $i ($start;
             if . == $i - 1 and ($parts[$i] | test("^[0-9]+$")) then $i else . end)
         end) as $end
      | {
          template: (($parts[:$start] + [($cap.pre + "{v}" + $cap.suf)] + $parts[$end + 1:]) | join("-")),
          version: ((($cap.ver | split(".")) + [range($start + 1; $end + 1) | $parts[.]]) | map(tonumber))
        }
    end;

# Input: [{slug, template, version}]. Output: slug(s) at the maximum numeric
# version per template (jq compares version arrays numerically element-wise,
# so [6, 10] > [6, 2] and [6, 1] > [6]).
def latest_per_family:
  sort_by(.template)
  | group_by(.template)
  | map((map(.version) | max) as $max | map(select(.version == $max) | .slug))
  | add // [];

def with_family:
  slug_family as $f | { slug: ., template: $f.template, version: $f.version };

# Newest slug(s) per exact family template among $slugs.
def latest_families($slugs; $templates):
  ($slugs | map(with_family)
   | map(select(.template as $t | $templates | index($t) != null))
   | latest_per_family);

def opencode_rules:
  {
    google:                  { mode: "latest", keep_templates: [ "gemini-{v}-neon" ] },
    mistral:                 { mode: "allowlist", keep: [ "mistral-large-latest" ] },
    "cloudflare-workers-ai": { mode: "latest", keep_templates: [ "@cf/thinkingmachines/inkling-{v}-small" ] },
    nvidia:                  { mode: "latest", keep_templates: [
                                 "stepfun-ai/step-{v}-preview",
                                 "z-ai/glm-{v}-flash",
                                 "minimaxai/minimax-m{v}-flash"
                               ] },
    opencode:                { mode: "free", keep: [] },
    orcarouter:              { mode: "free", suffix: "-free", extra_free: [ "orcarouter/free" ], keep: [] },
    openrouter:              { mode: "free", suffix: ":free", extra_free: [ "openrouter/free" ], keep: [ "meta/muse-ember" ] }
  };

# Drivers whose caches use latest-per-family keeps. The predicate selects
# the intended families; `latest_per_family` then keeps only the newest
# version of each and hides superseded versions automatically.
def driver_latest:
  { codex: true, antigravity: true };

def driver_latest_keeps($driver; $slugs):
  ($slugs | map(with_family)
   | map(select(
       if $driver == "codex" then
         # Versioned GPT families only (sol/astra/terra/luna/...): unversioned
         # slugs such as gpt-reserve or codex-auto-review stay hidden.
         (.version | length) > 0 and (.template | test("^gpt-\\{v\\}-[a-z][a-z0-9-]*$"))
       elif $driver == "antigravity" then
         .template as $t
         | (($t | test("^gemini-\\{v\\}-(neon|carbon|hydrogen)$"))
            or ($t | test("^claude-(opus|sonnet)-\\{v\\}$"))
            or ($t | test("^gemini-pro-orchestrator(-[a-z0-9-]+)?$")))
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
         latest_families($all; $rule.keep_templates)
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
