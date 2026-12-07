#!/usr/bin/env bash
set -euo pipefail

: "${CI_CHECKS:?CI_CHECKS must name at least one check}"
: "${GITHUB_STEP_SUMMARY:?GITHUB_STEP_SUMMARY must name the job summary file}"
if [[ "$CI_CHECKS" == '@rest' || "$CI_CHECKS" == @rest\ * ]]; then
  excluded=" ${CI_CHECKS#@rest} "
  eval_args=(--no-update-lock-file --raw)
  if [[ ${CI_OFFLINE_EVAL:-0} == 1 ]]; then
    eval_args=(--offline "${eval_args[@]}")
  fi
  all_checks=$(nix eval "${eval_args[@]}" '.#checks.x86_64-linux' --apply 'c: builtins.concatStringsSep "\n" (builtins.attrNames c)')
  discovered=()
  while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    if [[ "$excluded" != *" !$name "* ]]; then
      discovered+=("$name")
    fi
  done <<< "$all_checks"
  if [[ ${#discovered[@]} -eq 0 ]]; then
    echo 'No checks discovered for @rest' >&2
    exit 1
  fi
  CI_CHECKS="${discovered[*]}"
elif [[ ! "$CI_CHECKS" =~ [a-z0-9] ]]; then
  echo 'CI_CHECKS must name at least one check' >&2
  exit 1
fi

mkdir -p ci-logs
run_check() {
  local target=".#checks.x86_64-linux.$1"
  if [[ ${CI_OFFLINE_EVAL:-0} == 1 ]]; then
    local drv
    drv=$(nix eval --offline --no-update-lock-file --raw "$target.drvPath") || return 1
    target="$drv^*"
  fi
  nix build "$target" --no-update-lock-file --no-link --print-build-logs
}

failed=0
for check in $CI_CHECKS; do
  if [[ ! "$check" =~ ^[a-z0-9-]+$ ]]; then
    echo 'Invalid CI check name' >&2
    exit 1
  fi
  echo "::group::$check"
  started=$SECONDS
  if run_check "$check" 2>&1 | tee "ci-logs/$check.log"; then
    result=success
  else
    result=failure
    failed=1
    echo "::error title=$check failed::See $check.log in this job's artifacts"
  fi
  echo '::endgroup::'
  printf '%s: %s (%ss)\n' "$check" "$result" "$((SECONDS - started))" >> "$GITHUB_STEP_SUMMARY"
done
exit "$failed"
