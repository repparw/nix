#!/usr/bin/env bash
set -euo pipefail

: "${CHANGES_RESULT:?CHANGES_RESULT must be set}"
: "${CHECKS_RESULT:?CHECKS_RESULT must be set}"
: "${PERSISTENCE_ENABLED:?PERSISTENCE_ENABLED must be set}"
: "${PERSISTENCE_RESULT:?PERSISTENCE_RESULT must be set}"
: "${EXTRA_RESULT:?EXTRA_RESULT must be set}"

test "$CHANGES_RESULT" = success || exit 1
test "$CHECKS_RESULT" = success || exit 1
case "$PERSISTENCE_ENABLED" in
  true) test "$PERSISTENCE_RESULT" = success || exit 1 ;;
  false) test "$PERSISTENCE_RESULT" = skipped || exit 1 ;;
  *) exit 1 ;;
esac
case "${EXTRA_BUILDS:?EXTRA_BUILDS must be set}" in
  '[]') test "$EXTRA_RESULT" = skipped || exit 1 ;;
  *) test "$EXTRA_RESULT" = success || exit 1 ;;
esac
