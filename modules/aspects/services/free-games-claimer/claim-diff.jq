($previous // {}) as $previous
| [
    ($gog // {})
    | if type == "object" then to_entries[] else empty end
    | .key as $user
    | .value | select(type == "object")
    | to_entries[]
    | {
        key: ("gog|" + $user + "|" + .key),
        title: (.value.title // .key),
        url: (.value.url // ""),
        status: (.value.status // "unknown"),
      }
    | select((.status | type) == "string" and .status != "existed" and .status != "unknown")
  ]
| {
    lines: [
      .[]
      | select(.status != $previous[.key])
      | if .status == "claimed" then
          "✅ gog: \(.title) — \(.url)"
        else
          "⚠️ gog: \(.title) (\(.status)) — \(.url)"
        end
    ],
    state: (reduce .[] as $e ($previous; .[$e.key] = $e.status)),
  }
