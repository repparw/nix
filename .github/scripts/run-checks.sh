#!/usr/bin/env bash
set -euo pipefail

: "${CI_CHECKS:?CI_CHECKS must name at least one check}"
: "${GITHUB_STEP_SUMMARY:?GITHUB_STEP_SUMMARY must name the job summary file}"
if [[ "$CI_CHECKS" == '@rest' || "$CI_CHECKS" == @rest\ * ]]; then
  excluded=" ${CI_CHECKS#@rest} "
  all_checks=$(nix eval --no-update-lock-file --raw '.#checks.x86_64-linux' --apply 'c: builtins.concatStringsSep "\n" (builtins.attrNames c)')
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

checks=()
IFS=$' \t\n' read -r -d '' -a checks < <(printf '%s\0' "$CI_CHECKS")
if [[ ${#checks[@]} -eq 0 ]]; then
  echo 'CI_CHECKS must name at least one check' >&2
  exit 1
fi
for check in "${checks[@]}"; do
  if [[ ! "$check" =~ ^[a-z0-9-]+$ ]]; then
    echo 'Invalid CI check name' >&2
    exit 1
  fi
done

mkdir -p ci-logs
run_check() {
  nix build ".#checks.x86_64-linux.$1" --no-update-lock-file --no-link --print-build-logs
}

run_individual_checks() {
  local failed=0 check started result
  for check in "${checks[@]}"; do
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
  return "$failed"
}

if [[ ${#checks[@]} -eq 1 ]]; then
  failed=0
  run_individual_checks || failed=$?
  exit "$failed"
fi

installables=()
for check in "${checks[@]}"; do
  installables+=(".#checks.x86_64-linux.$check")
done

echo "::group::batch (${#checks[@]} checks)"
started=$SECONDS
if nix build "${installables[@]}" --no-update-lock-file --no-link --keep-going --print-build-logs 2>&1 | tee ci-logs/batch.log; then
  echo '::endgroup::'
  elapsed=$((SECONDS - started))
  for check in "${checks[@]}"; do
    printf '%s: success (batch %ss)\n' "$check" "$elapsed" >> "$GITHUB_STEP_SUMMARY"
  done
  exit 0
fi
echo '::endgroup::'

failed=0
run_individual_checks || failed=$?
if [[ "$failed" -eq 0 ]]; then
  echo "::error title=batch build failed::See batch.log in this job's artifacts"
fi
exit 1
