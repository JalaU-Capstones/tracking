#!/bin/sh
# Protected production rollback runner used by GitLab CI and GitHub Actions.
# It validates the confirmation gate, prepares the Vault and SSH material, and
# runs playbooks/deploy-prod-api-rollback.yml. It never prints secret values.
set -eu

require_var() {
  eval "value=\${$1:-}"
  if [ -z "$value" ]; then
    printf 'Missing required variable: %s\n' "$1" >&2
    exit 1
  fi
}

write_secret() {
  dest="$1"
  value="$2"
  if [ -f "$value" ]; then
    cp "$value" "$dest"
  else
    python3 - "$value" >"$dest" <<'PY'
import base64
import sys

value = sys.argv[1].strip()
if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
    value = value[1:-1]

value = value.replace("\\r\\n", "\n").replace("\\n", "\n").replace("\\r", "\n")

if "-----BEGIN " not in value and " " not in value and "\n" not in value:
    try:
        decoded = base64.b64decode(value, validate=True)
        text = decoded.decode("utf-8")
        if "-----BEGIN " in text:
            value = text
    except Exception:
        pass

sys.stdout.write(value.rstrip("\r\n") + "\n")
PY
  fi
  chmod 600 "$dest"
  sed 's/\r$//' "$dest" >"$dest.normalized"
  mv "$dest.normalized" "$dest"
  chmod 600 "$dest"
}

if [ "${ROLLBACK_CONFIRM:-}" != "ROLLBACK" ]; then
  printf 'Rollback refused: ROLLBACK_CONFIRM must equal ROLLBACK.\n' >&2
  exit 1
fi

require_var ROLLBACK_OPERATOR
require_var ROLLBACK_REASON
require_var PROD_TARGET_HOST_IP
require_var PROD_TARGET_SSH_USER
require_var PROD_BASTION_HOST
require_var PROD_BASTION_USER
require_var PROD_PUBLIC_HOSTNAME
require_var PROD_VAULT_PASSWORD
require_var PROD_VAULT_YML
require_var PROD_TARGET_SSH_KEY
require_var PROD_BASTION_SSH_KEY

TARGET_LTS_VERSION="${TARGET_LTS_VERSION:-}"
if [ -n "$TARGET_LTS_VERSION" ] &&
  ! printf '%s\n' "$TARGET_LTS_VERSION" | grep -Eq '^LTS-[0-9]+\.[0-9]+\.[0-9]+$'; then
  printf 'TARGET_LTS_VERSION must be LTS-X.Y.Z, got: %s\n' "$TARGET_LTS_VERSION" >&2
  exit 1
fi

WORK="$(mktemp -d)"
cleanup() {
  for sock in "$WORK/.ssh"/cm-* "$WORK/.ssh/cp"/*; do
    [ -S "$sock" ] && ssh -S "$sock" -O exit dummy >/dev/null 2>&1 || true
  done
  rm -rf "$WORK"
}
trap cleanup EXIT
umask 077

install -d -m 700 "$WORK/.ssh" "$WORK/.ssh/cp"
write_secret "$WORK/.ssh/qatu-bastion" "$PROD_BASTION_SSH_KEY"
write_secret "$WORK/.ssh/qatu-target" "$PROD_TARGET_SSH_KEY"
cat >"$WORK/.ssh/config" <<EOF
Host $PROD_BASTION_HOST
  User $PROD_BASTION_USER
  IdentityFile $WORK/.ssh/qatu-bastion
  IdentitiesOnly yes
  StrictHostKeyChecking accept-new
  ControlMaster auto
  ControlPersist 120s
  ControlPath $WORK/.ssh/cm-%C
  ServerAliveInterval 30
  ServerAliveCountMax 6
  TCPKeepAlive yes
  ConnectTimeout 30

Host *
  ServerAliveInterval 30
  ServerAliveCountMax 6
  TCPKeepAlive yes
  ConnectTimeout 30
EOF
chmod 600 "$WORK/.ssh/config"
export ANSIBLE_SSH_CONTROL_PATH_DIR="$WORK/.ssh/cp"
export ANSIBLE_SSH_ARGS="-F $WORK/.ssh/config -C -o ControlMaster=auto -o ControlPersist=120s"

write_secret "inventories/prod/group_vars/all/vault.yml" "$PROD_VAULT_YML"
if [ -f "$PROD_VAULT_PASSWORD" ]; then
  VAULT_PASS_FILE="$PROD_VAULT_PASSWORD"
else
  VAULT_PASS_FILE="$WORK/vault-pass"
  printf '%s\n' "$PROD_VAULT_PASSWORD" >"$VAULT_PASS_FILE"
  chmod 600 "$VAULT_PASS_FILE"
fi

export TARGET_HOST_IP="$PROD_TARGET_HOST_IP"
export TARGET_SSH_USER="$PROD_TARGET_SSH_USER"
export BASTION_HOST="$PROD_BASTION_HOST"
export BASTION_USER="$PROD_BASTION_USER"
export PUBLIC_HOSTNAME="$PROD_PUBLIC_HOSTNAME"
export USER_KEY_PATH="$WORK/.ssh/qatu-target"
export ROLLBACK_AUTHORIZED=true
export ROLLBACK_OPERATOR
export ROLLBACK_REASON
export TARGET_LTS_VERSION
if [ -n "${PROD_FRONTEND_URL:-${FRONTEND_URL:-}}" ]; then
  export FRONTEND_URL="${PROD_FRONTEND_URL:-${FRONTEND_URL:-}}"
fi
if [ -n "${PROD_API_URL:-${API_URL:-}}" ]; then
  export API_URL="${PROD_API_URL:-${API_URL:-}}"
fi
if [ -n "${PROD_CORS_ALLOWED_ORIGINS:-${CORS_ALLOWED_ORIGINS:-}}" ]; then
  export CORS_ALLOWED_ORIGINS="${PROD_CORS_ALLOWED_ORIGINS:-${CORS_ALLOWED_ORIGINS:-}}"
fi

ansible-galaxy collection install -r requirements.yml -p collections
export ANSIBLE_CONFIG="$PWD/ansible.cfg"
export ANSIBLE_COLLECTIONS_PATH="$PWD/collections"

umask 077
cat >.env <<EOF
TARGET_HOST_IP=$PROD_TARGET_HOST_IP
TARGET_SSH_USER=$PROD_TARGET_SSH_USER
BASTION_HOST=$PROD_BASTION_HOST
BASTION_USER=$PROD_BASTION_USER
PUBLIC_HOSTNAME=$PROD_PUBLIC_HOSTNAME
USER_KEY_PATH=$WORK/.ssh/qatu-target
EOF
chmod 600 .env

printf 'Running protected production rollback for %s\n' \
  "${TARGET_LTS_VERSION:-the retained previous release}"
bash -c '. ./scripts/load-env.sh && ansible-playbook \
  -i inventories/prod/hosts.yml playbooks/deploy-prod-api-rollback.yml \
  --vault-password-file "$1"' sh "$VAULT_PASS_FILE"
