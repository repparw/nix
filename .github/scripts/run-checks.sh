#!/usr/bin/env bash
set -euo pipefail

: "${CI_CHECKS:?CI_CHECKS must name at least one check}"
: "${GITHUB_STEP_SUMMARY:?GITHUB_STEP_SUMMARY must name the job summary file}"
if [[ "$CI_CHECKS" == '@rest' || "$CI_CHECKS" == @rest\ * ]]; then
  excluded=" ${CI_CHECKS#@rest} "
  all_checks=$(nix eval --no-update-lock-file --raw '.#checks.x86_64-linux' --apply 'c: builtins.concatStringsSep "\n" (builtins.attrNames c)')
  checks=()
  while IFS= read -r name; do
    [[ -z "$name" || "$excluded" == *" !$name "* ]] && continue
    checks+=("$name")
  done <<< "$all_checks"
else
  read -r -a checks <<< "${CI_CHECKS//$'\n'/ }"
fi

if (( ${#checks[@]} == 0 )); then
  echo 'No checks selected' >&2
  exit 1
fi

targets=()
for check in "${checks[@]}"; do
  if [[ ! "$check" =~ ^[a-z0-9-]+$ ]]; then
    echo 'Invalid CI check name' >&2
    exit 1
  fi
  targets+=(".#checks.x86_64-linux.$check")
done

mkdir -p ci-logs
build=(nix build --no-update-lock-file --no-link --print-build-logs)
failed=0
if (( ${#checks[@]} > 1 )); then
  batch_started=$SECONDS
  if "${build[@]}" --keep-going "${targets[@]}" 2>&1 | tee ci-logs/batch.log; then
    printf '%s: success\n' "${checks[@]}" >> "$GITHUB_STEP_SUMMARY"
    printf 'batch: success (%ss)\n' "$((SECONDS - batch_started))" >> "$GITHUB_STEP_SUMMARY"
    exit 0
  fi
  printf 'batch: failure (%ss)\n' "$((SECONDS - batch_started))" >> "$GITHUB_STEP_SUMMARY"
  # Individual builds diagnose the failure. A successful retry cannot clear it.
  echo "::error title=batch build failed::See batch.log in this job's artifacts"
  failed=1
fi

for check in "${checks[@]}"; do
  echo "::group::$check"
  started=$SECONDS
  if "${build[@]}" ".#checks.x86_64-linux.$check" 2>&1 | tee "ci-logs/$check.log"; then
    result=success
  else
    result=failure
    failed=1
    if [[ "$check" == check-flake-file ]] && grep -qE -- '--- [^[:space:]]*/flake\.nix[[:space:]]' "ci-logs/$check.log"; then
      echo '::error file=flake.nix,title=Generated flake is stale::Run nix run --no-update-lock-file .#write-flake and commit the updated flake.nix.'
    else
      echo "::error title=$check failed::See $check.log in this job's artifacts"
    fi
  fi
  echo '::endgroup::'
  printf '%s: %s (%ss)\n' "$check" "$result" "$((SECONDS - started))" >> "$GITHUB_STEP_SUMMARY"
done
exit "$failed"
