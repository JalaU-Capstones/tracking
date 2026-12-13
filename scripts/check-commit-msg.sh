#!/bin/sh
# Reject Co-authored-by commit trailers in a commit message file, or in the
# commit range under validation when called without arguments from CI.
#
# Usage:
#   sh scripts/check-commit-msg.sh <commit-msg-file>
#   sh scripts/check-commit-msg.sh            # CI mode
#
# Any identity is rejected, including Copilot, Cursor, Claude, ChatGPT, and
# generic co-authors. Matching is case-insensitive.
set -eu

TEXT_FILE=""
TEMP_FILE=""

cleanup() {
  if [ -n "$TEMP_FILE" ] && [ -f "$TEMP_FILE" ]; then
    rm -f "$TEMP_FILE"
  fi
}
trap cleanup EXIT HUP INT TERM

if [ "${1:-}" != "" ]; then
  TEXT_FILE=$1
  if [ ! -f "$TEXT_FILE" ]; then
    echo "ERROR: commit message file not found: $TEXT_FILE" >&2
    exit 2
  fi
else
  TEXT_FILE=$(mktemp)
  TEMP_FILE=$TEXT_FILE

  base="${CI_MERGE_REQUEST_DIFF_BASE_SHA:-}"
  if [ -z "$base" ]; then
    base="${CI_COMMIT_BEFORE_SHA:-}"
  fi

  if [ -n "$base" ] &&
    [ "$base" != "0000000000000000000000000000000000000000" ] &&
    git cat-file -e "${base}^{commit}" 2>/dev/null; then
    git log --format=%B "${base}..${CI_COMMIT_SHA:-HEAD}" >"$TEXT_FILE"
  elif [ -n "${CI_COMMIT_SHA:-}" ] &&
    git cat-file -e "${CI_COMMIT_SHA}^{commit}" 2>/dev/null; then
    git log -1 --format=%B "$CI_COMMIT_SHA" >"$TEXT_FILE"
  elif [ -n "${CI_COMMIT_MESSAGE:-}" ]; then
    printf '%s\n' "$CI_COMMIT_MESSAGE" >"$TEXT_FILE"
  elif git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git log -1 --format=%B HEAD >"$TEXT_FILE" 2>/dev/null || : >"$TEXT_FILE"
  else
    : >"$TEXT_FILE"
  fi
fi

# Reject any Co-authored-by trailer, whatever the identity.
if grep -qiE '^[[:space:]]*Co-authored-by:[[:space:]]*.+$' "$TEXT_FILE"; then
  echo "ERROR: Co-authored-by trailers are not allowed." >&2
  echo "Remove the trailer before committing." >&2
  grep -niE '^[[:space:]]*Co-authored-by:[[:space:]]*.+$' "$TEXT_FILE" |
    sed 's/^/  /' >&2 || true
  exit 1
fi

exit 0
