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
  # CI and CD scripts export all inventory lookups directly. In that mode,
  # a local .env file is optional.
  if [ -n "${TARGET_HOST_IP:-}" ] ||
     [ -n "${TARGET_SSH_USER:-}" ] ||
     [ -n "${PUBLIC_HOSTNAME:-}" ]; then
    echo "Environment variables loaded from exported CI/CD variables"
  else
    echo "Error: .env file not found and required environment variables are not exported"
    echo "Copy .env.example to .env or export TARGET_HOST_IP, TARGET_SSH_USER, and PUBLIC_HOSTNAME"
    return 1 2>/dev/null || exit 1
  fi
fi
