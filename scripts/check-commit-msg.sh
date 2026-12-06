#!/bin/sh
# Reject AI co-author trailers in a commit message file, or in the
# current CI commit when called with no argument.
set -eu

if [ "${1:-}" != "" ]; then
  text_file=$1
else
  text_file=$(mktemp)
  base="${CI_MERGE_REQUEST_DIFF_BASE_SHA:-}"
  if [ -n "$base" ] && git cat-file -e "${base}^{commit}" 2>/dev/null; then
    git log --format=%B "${base}..${CI_COMMIT_SHA}" > "$text_file"
  else
    printf '%s\n' "${CI_COMMIT_MESSAGE:-}" > "$text_file"
  fi
fi

if grep -qE 'Co-authored-by:.*(Copilot|Cursor|Claude|ChatGPT)' "$text_file"; then
  echo "ERROR: AI co-author signature detected. Remove it before committing."
  exit 1
fi
