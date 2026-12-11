#!/bin/sh
set -eu

REF="${1:?usage: verify-release-parity.sh <tag-or-commit>}"

GITLAB_SHA="$(git ls-remote origin "refs/tags/$REF" "refs/heads/$REF" | awk 'NR==1 {print $1}')"
GITHUB_SHA="$(git ls-remote github "refs/tags/$REF" "refs/heads/$REF" | awk 'NR==1 {print $1}')"

if [ -z "$GITLAB_SHA" ] || [ -z "$GITHUB_SHA" ]; then
  echo "Unable to resolve $REF on both remotes" >&2
  exit 1
fi
if [ "$GITLAB_SHA" != "$GITHUB_SHA" ]; then
  echo "SHA mismatch for $REF: GitLab=$GITLAB_SHA GitHub=$GITHUB_SHA" >&2
  exit 1
fi

printf 'Same-SHA parity: %s %s\n' "$REF" "$GITLAB_SHA"
