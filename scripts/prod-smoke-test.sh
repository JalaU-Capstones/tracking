#!/bin/sh
# Read-only production smoke suite for the Qatu API and frontend.
# It never mutates production data. Retries and timeouts are configurable.
#
# Required:
#   API_URL       Public API origin, for example https://api.example.com
#   FRONTEND_URL  Public frontend origin, for example https://example.com
#
# Optional:
#   SMOKE_RETRIES      Attempts per check (default 8)
#   SMOKE_RETRY_DELAY  Seconds between attempts (default 3)
#   SMOKE_TIMEOUT      curl timeout in seconds (default 5)
#   ENV_FILE_PATH      API env file to inspect for RUN_SEEDS=false
#   SMOKE_LOCAL=1      Inspect /opt/qatu/.env locally
#   SMOKE_ENV_FILE     Override the local env path
#   SMOKE_SSH_HOST     Inspect /opt/qatu/.env through SSH
set -eu

require_var() {
  eval "value=\${$1:-}"
  if [ -z "$value" ]; then
    printf 'Missing required variable: %s\n' "$1" >&2
    exit 1
  fi
}

require_var API_URL
require_var FRONTEND_URL

API_URL="${API_URL%/}"
FRONTEND_URL="${FRONTEND_URL%/}"
SMOKE_RETRIES="${SMOKE_RETRIES:-8}"
SMOKE_RETRY_DELAY="${SMOKE_RETRY_DELAY:-3}"
SMOKE_TIMEOUT="${SMOKE_TIMEOUT:-5}"

case "$SMOKE_RETRIES" in ''|*[!0-9]*) printf 'SMOKE_RETRIES must be a positive integer.\n' >&2; exit 1 ;; esac
case "$SMOKE_RETRY_DELAY" in ''|*[!0-9]*) printf 'SMOKE_RETRY_DELAY must be a non-negative integer.\n' >&2; exit 1 ;; esac
case "$SMOKE_TIMEOUT" in ''|*[!0-9]*) printf 'SMOKE_TIMEOUT must be a positive integer.\n' >&2; exit 1 ;; esac
if [ "$SMOKE_RETRIES" -lt 1 ] || [ "$SMOKE_TIMEOUT" -lt 1 ]; then
  printf 'SMOKE_RETRIES and SMOKE_TIMEOUT must be at least 1.\n' >&2
  exit 1
fi

TMP="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP"
}
on_signal() {
  cleanup
  exit 1
}
trap cleanup EXIT
trap on_signal HUP INT TERM

BODY="$TMP/body"
HEADERS="$TMP/headers"
CURL_ERR="$TMP/curl.err"

fetch() {
  url="$1"
  code="$(curl -sS -L --max-time "$SMOKE_TIMEOUT" \
    -o "$BODY" -D "$HEADERS" -w '%{http_code}' "$url" 2>"$CURL_ERR" || true)"
  printf '%s' "${code:-000}"
}

expect_status() {
  label="$1"
  url="$2"
  expected="$3"
  attempt=1
  code=000
  while [ "$attempt" -le "$SMOKE_RETRIES" ]; do
    code="$(fetch "$url")"
    if [ "$code" = "$expected" ]; then
      printf 'PASS  %-45s HTTP %s\n' "$label" "$code"
      return 0
    fi
    printf 'retry %-45s attempt %s/%s (HTTP %s)\n' \
      "$label" "$attempt" "$SMOKE_RETRIES" "$code"
    if [ "$attempt" -lt "$SMOKE_RETRIES" ]; then
      sleep "$SMOKE_RETRY_DELAY"
    fi
    attempt=$((attempt + 1))
  done
  printf 'FAIL  %-45s expected HTTP %s, got %s\n' "$label" "$expected" "$code" >&2
  return 1
}

failures=0

printf '== API ==\n'
expect_status "API /health" "$API_URL/health" 200 || failures=$((failures + 1))
expect_status "API /v1/products?page=1&limit=1" \
  "$API_URL/v1/products?page=1&limit=1" 200 || failures=$((failures + 1))
expect_status "API /v1/categories" "$API_URL/v1/categories" 200 || failures=$((failures + 1))
expect_status "API /v1/cart unauthenticated" "$API_URL/v1/cart" 401 || failures=$((failures + 1))

printf '\n== Frontend ==\n'
expect_status "Frontend /" "$FRONTEND_URL/" 200 || failures=$((failures + 1))
expect_status "Frontend /healthz" "$FRONTEND_URL/healthz" 200 || failures=$((failures + 1))

printf '\n== Frontend /config.js ==\n'
if expect_status "Frontend /config.js" "$FRONTEND_URL/config.js" 200; then
  if grep -qiE '^cache-control:.*no-store' "$HEADERS"; then
    printf 'PASS  %-45s Cache-Control contains no-store\n' "config.js cache"
  else
    printf 'FAIL  %-45s Cache-Control must contain no-store\n' "config.js cache" >&2
    failures=$((failures + 1))
  fi

  if grep -qiE 'SERVICE_ROLE|JWT_SECRET|DATABASE_URL|CHANGEME' "$BODY"; then
    printf 'FAIL  %-45s sensitive pattern detected in config.js\n' "config.js secrets" >&2
    failures=$((failures + 1))
  else
    printf 'PASS  %-45s no sensitive patterns\n' "config.js secrets"
  fi

  if python3 - "$BODY" <<'PY'
import json
import re
import sys

raw = open(sys.argv[1], encoding="utf-8").read()
match = re.search(r"window\.APP_CONFIG\s*=\s*(\{.*\})\s*;?", raw, re.S)
if not match:
    print("FAIL  window.APP_CONFIG assignment missing", file=sys.stderr)
    sys.exit(1)
try:
    data = json.loads(match.group(1))
except json.JSONDecodeError as error:
    print(f"FAIL  window.APP_CONFIG is not valid JSON: {error}", file=sys.stderr)
    sys.exit(1)
missing = [key for key in ("VITE_API_BASE_URL", "VITE_SUPABASE_URL", "VITE_SUPABASE_ANON_KEY") if key not in data]
if missing:
    print(f"FAIL  window.APP_CONFIG missing keys: {', '.join(missing)}", file=sys.stderr)
    sys.exit(1)
print("PASS  window.APP_CONFIG JSON contains the public VITE_* keys")
PY
  then
    :
  else
    failures=$((failures + 1))
  fi
else
  failures=$((failures + 1))
fi

printf '\n== RUN_SEEDS guard ==\n'
check_env_file() {
  env_file="$1"
  if [ ! -f "$env_file" ]; then
    printf 'FAIL  %-45s env file not found\n' "RUN_SEEDS=false" >&2
    return 1
  fi
  if grep -qE '^[[:space:]]*RUN_SEEDS=false[[:space:]]*$' "$env_file"; then
    printf 'PASS  %-45s RUN_SEEDS=false present\n' "RUN_SEEDS=false"
    return 0
  fi
  printf 'FAIL  %-45s RUN_SEEDS=false missing\n' "RUN_SEEDS=false" >&2
  return 1
}

if [ -n "${ENV_FILE_PATH:-}" ]; then
  check_env_file "$ENV_FILE_PATH" || failures=$((failures + 1))
elif [ "${SMOKE_LOCAL:-0}" = "1" ]; then
  check_env_file "${SMOKE_ENV_FILE:-/opt/qatu/.env}" || failures=$((failures + 1))
elif [ -n "${SMOKE_SSH_HOST:-}" ]; then
  if ssh -o BatchMode=yes -o ConnectTimeout=10 "$SMOKE_SSH_HOST" \
    "grep -qE '^[[:space:]]*RUN_SEEDS=false[[:space:]]*$' '${SMOKE_ENV_FILE:-/opt/qatu/.env}'"; then
    printf 'PASS  %-45s RUN_SEEDS=false present over SSH\n' "RUN_SEEDS=false"
  else
    printf 'FAIL  %-45s RUN_SEEDS=false missing over SSH\n' "RUN_SEEDS=false" >&2
    failures=$((failures + 1))
  fi
else
  printf 'SKIP  %-45s no local/SSH env file requested\n' "RUN_SEEDS=false"
fi

printf '\n'
if [ "$failures" -ne 0 ]; then
  printf 'Smoke suite failed with %s problem(s).\n' "$failures" >&2
  exit 1
fi
printf 'Smoke suite passed.\n'
