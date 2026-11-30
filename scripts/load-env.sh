#!/usr/bin/env bash
# Usage: source scripts/load-env.sh && ansible-playbook ...

if [ -f .env ]; then
  set -a
  # shellcheck disable=SC1091
  if ! source .env; then
    set +a
    echo "Error: .env could not be loaded; use shell-compatible KEY=value entries"
    return 1 2>/dev/null || exit 1
  fi
  set +a
  echo "Environment variables loaded from .env"
else
  echo "Error: .env file not found - copy .env.example to .env and configure it"
  return 1 2>/dev/null || exit 1
fi
