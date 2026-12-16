#!/usr/bin/env bash
set -euo pipefail

root=${1:-.}
base_ref=${2:-${CHECKS_FREEZE_BASE:-}}
checks_file="$root/modules/checks.nix"
status=0

if [ -z "$base_ref" ] && git -C "$root" rev-parse --verify HEAD >/dev/null 2>&1; then
	base_ref=HEAD
fi

extract_checks() {
	awk '
		/^      checks[[:space:]]*=/ { want = 1; next }
		want && /^        in[[:space:]]*$/ { inchecks = 1; next }
		inchecks && /^        \}/ { exit }
		inchecks && /^          [A-Za-z0-9_-]+[[:space:]]*=/ {
			line = $0
			sub(/^          /, "", line)
			sub(/[[:space:]]*=.*/, "", line)
			print line
			next
		}
		inchecks && /^          "[A-Za-z0-9_-]+"[[:space:]]*=/ {
			line = $0
			sub(/^          "/, "", line)
			sub(/".*/, "", line)
			print line
		}
	'
}

if [ ! -f "$checks_file" ]; then
	printf 'checks-freeze: missing %s\n' "$checks_file" >&2
	exit 1
fi

if [ -d "$root/modules/aspects" ] && [ "${GITHUB_ACTIONS:-}" = "true" ]; then
	while IFS= read -r file; do
		rel=${file#"$root"/}
		awk -v rel="$rel" '
			function indent(line) { match(line, /^ */); return RLENGTH }
			function flush() {
				if (!inblock) return
				if (buf ~ /(^|[^A-Za-z0-9_-])assert([^A-Za-z0-9_-]|$)/ &&
				    (buf ~ /writeText/ || buf ~ /touch/) &&
				    buf !~ /(\.py|\.mjs|\.sh|\.js|_tests\/|test[-_.]|python|node|nixosTest|runTest|testScript|make-test|virtualisation|getExe|\/bin\/|unittest)/) {
					printf "%s:%d:%s\n", rel, start, name
				}
			}
			{
				line = $0
				i = indent(line)
				if (match(line, /checks\.[A-Za-z0-9_-]+[[:space:]]*=/)) {
					flush()
					rest = substr(line, RSTART + 7)
					sub(/[[:space:]]*=.*/, "", rest)
					gsub(/"/, "", rest)
					name = rest
					start = NR
					ind = i
					buf = line
					inblock = 1
					next
				}
				if (inblock) {
					if ((line ~ /[^[:space:]]/ && i < ind) || line ~ /^[[:space:]]*(packages|devShells|formatter|apps)\./) {
						flush()
						inblock = 0
						buf = ""
					} else {
						buf = buf "\n" line
					}
				}
			}
			END { flush() }
		' "$file"
	done < <(find "$root/modules/aspects" -type f -name '*.nix' | sort) |
		while IFS=: read -r file line name; do
			printf '::warning file=%s,line=%s::checks.%s looks like an assert-only option-wiring check (no script, fixture, or VM); prefer ad-hoc nix eval, see .agents/skills/verify-fleet-change/SKILL.md\n' "$file" "$line" "$name"
		done
fi

if [ -n "$base_ref" ] && git -C "$root" cat-file -e "$base_ref:modules/checks.nix" 2>/dev/null; then
	base_checks=$(git -C "$root" show "$base_ref:modules/checks.nix" | extract_checks)
	current_checks=$(extract_checks <"$checks_file")

	new_checks=
	while IFS= read -r name <&3; do
		[ -n "$name" ] || continue
		found=0
		while IFS= read -r base_name <&4; do
			if [ "$base_name" = "$name" ]; then
				found=1
				break
			fi
		done 4<<<"$base_checks"
		if [ "$found" -eq 0 ]; then
			new_checks="${new_checks:+$new_checks }$name"
		fi
	done 3<<<"$current_checks"

	if [ -n "$new_checks" ]; then
		printf 'checks-freeze: new top-level check(s) in modules/checks.nix: %s\n' "$new_checks" >&2
		printf 'checks-freeze: modules/checks.nix is frozen; use ad-hoc nix eval for one-off verification, co-locate permanent checks in the owning aspect. See .agents/skills/verify-fleet-change/SKILL.md\n' >&2
		status=1
	fi
fi

exit "$status"
