# Qatu Marketplace — DevOps Tracking

Release engineering, CI/CD, and infrastructure-as-code for the
api and client repositories. Ansible playbooks deploy both
applications and a shared reverse proxy to dev and prod.
SonarQube is deployed only in dev.

## Contents

- [Prerequisites](#prerequisites)
- [Bastion access and operator workstation setup](#bastion-access-and-operator-workstation-setup)
- [Dual-CI](#dual-ci)
- [Vault setup (first time only)](#vault-setup-first-time-only)
- [Pre-deployment verification checklist](#pre-deployment-verification-checklist)
- [Deploy](#deploy)
- [Client runtime configuration](#client-runtime-configuration)
- [Verify](#verify)
- [Idempotency proof](#idempotency-proof)
- [Rollback](#rollback)
- [Troubleshooting](#troubleshooting)
- [Repository layout](#repository-layout)
- [References](#references)

---

## Prerequisites

Workstation (operator):

- ansible-core >= 2.15 (verify: `ansible --version`)
- ansible-lint >= 24 (`ansible-lint --version`)
- yamllint >= 1.32 (`yamllint --version`)
- The two PEM-format SSH private keys for bastion and target
  (`-----BEGIN <TYPE> PRIVATE KEY----- ... -----END <TYPE> PRIVATE KEY-----`)

Server:

- Ubuntu 22.04, 24.04, or 26.04 LTS (Docker apt repo codename is
  overridden to noble for 26.04 — see `docker_apt_distro_codename`
  in `inventories/dev/group_vars/all/vars.yml`)
- The provisioning user has passwordless sudo
- SSH (TCP 22) reachable from the bastion; gateway L4 traffic can reach
  TCP 80 and 5000 as required for the selected environment. Port 9000
  is for the dev-only SonarQube service and is not required in prod.

SonarQube (`qatu-sonarqube`, `qatu-sonarqube-db`, and port 9000) is
development-only. Production does not require SonarQube provisioning,
credentials, access, or firewall rules.

---

## Environment setup

Create the operator environment file once. Load it in a command subshell
when running Ansible so its values are scoped to that command:

```bash

## Environment and port topology

Switch `.env` explicitly before each deployment:

```bash
cp ../dev.env .env
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu'

cp ../prod.env .env
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/prod/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu'
```

Development topology:

| Service | Host mapping | Network placement |
| --- | --- | --- |
| `qatu-sonarqube` | `0.0.0.0:9000->9000/tcp` | `qatu-edge`, `qatu-sonarqube-net` |
| `qatu-sonarqube-db` | Internal `5432/tcp` only | `qatu-sonarqube-net` |
| `qatu-client` | Expose `8080`, no host port | `qatu-edge`, `qatu-net` |
| `qatu-api` | `0.0.0.0:5000->3000/tcp` | `qatu-net`, `qatu-backend` |
| `qatu-rabbitmq` | Expose `5672,15672`, no host port | `qatu-backend` |
| `qatu-lb` | `0.0.0.0:80->80/tcp` | `qatu-edge`, `qatu-net` |

Production topology:

| Service | Host mapping | Network placement |
| --- | --- | --- |
| `qatu-client` | Expose `8080`, no host port | `qatu-edge`, `qatu-net` |
| `qatu-api-blue` | `0.0.0.0:5000->3000/tcp` canonical slot | `qatu-net`, `qatu-backend` |
| `qatu-api-green` | `0.0.0.0:5001->3000/tcp` temporary staging | `qatu-net`, `qatu-backend` |
| `qatu-rabbitmq` | Expose `5672,15672`, no host port | `qatu-backend` |
| `qatu-lb` | `0.0.0.0:80->80/tcp` | `qatu-edge`, `qatu-net` |

Production SonarQube is prohibited. No SonarQube container, volume, or network
may exist on `qatu-prod`.bash
cp .env.example .env
# Edit .env and set the target, bastion, domain, and image values.
```

Use the `bash -c 'source scripts/load-env.sh && ...'` pattern shown for
the dev and prod playbook commands below; do not rely on a separately
sourced shell retaining values in another terminal.

`.env` is gitignored and must never be committed. Secrets remain in the
environment-specific Ansible Vault file:

```text
inventories/dev/group_vars/all/vault.yml
inventories/prod/group_vars/all/vault.yml
```

Use `source scripts/load-env.sh` rather than sourcing `.env` directly:
the helper exports assignments for Ansible's environment lookups. Quote
values containing spaces, for example `SONARQUBE_QUALITY_GATE_NAME="Qatu Way"`.
Set `TARGET_HOST_IP`, `TARGET_SSH_USER`, and any URL values to the
environment selected by the inventory; use `<DEV_TARGET_IP>` for dev or
`<PROD_TARGET_IP>` for prod. Do not deploy one inventory using another
environment's target or vault.
GHCR authentication is disabled by default for public images; set
`GHCR_REGISTRY_REQUIRED=true` and provide registry credentials in Ansible
Vault only when the configured images are private.

`FRONTEND_URL` and `API_URL` should be set in `.env` when the selected
environment's live hostnames differ from its inventory defaults.
`SONAR_HOST_URL` is dev-only: a non-empty value overrides
`https://sonar.<PUBLIC_HOSTNAME>/`; when blank, that default is used.
Do not configure or require a SonarQube URL for prod.
`VITE_API_BASE_URL` defaults to `/v1`, which is appropriate
when the client and reverse proxy serve the API on the same origin.
`VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY` may be set as runtime
overrides; if blank, the deployment uses `vault_supabase_url` and
`vault_supabase_anon_key` from that environment's vault. Exact hostnames
and local overrides belong in the gitignored `.env`.

Run deployment commands in a subshell so `scripts/load-env.sh` exports
the `.env` values only for that command. Configure `.env` for dev first:

```bash
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu'
```

For production, update `.env` for prod, then use the production inventory
and production vault. See [Production safety](#production-safety).
This deployment does not run SonarQube tasks:

```bash
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/prod/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu'
```

## Production safety

Production API deployments use Blue/Green slots:

- `qatu-api-blue` and `qatu-api-green` are two explicit Docker containers.
- `qatu-api-blue` permanently owns host port `5000:3000`; `qatu-api-green`
  temporarily stages on `5001:3000`.
- The release is validated on Green, LB is switched to Green, old Blue is
  recreated on port 5000 with the exact validated image, LB switches back to
  Blue, and Green is removed.
- The active slot is retained in `{{ qatu_base_dir }}/api/blue-green-state/active-slot`.
- The prior slot and release are retained in `previous-slot`, `previous-release.json`, and `active-release.json`.
- The candidate is deployed without changing `qatu-lb`, then container state and `/health` are retried.
- Only after validation succeeds are the active slot and release metadata switched and `qatu-lb` reloaded.
- A failed candidate leaves both traffic routing and the active slot unchanged.

Production client deployments use two SPA slots behind the same load balancer:

- `qatu-client-blue` and `qatu-client-green` expose port `8080` and do not publish a host port.
- The inactive slot is started from an `LTS-X.Y.Z` image and must pass `/healthz` and `/config.js` before `qatu-lb` changes.
- A failed check does not reload Nginx, so the live slot keeps the traffic.
- After a successful reload, the previous slot stays up for rollback.
- State lives in `{{ qatu_base_dir }}/client/blue-green-state/`.
- `playbooks/deploy-prod-client.yml` performs the switch. `playbooks/deploy-prod-client-rollback.yml` restores the retained slot.

See [Blue/Green production guide](.docs/BLUE-GREEN-PRODUCTION.md) for state,
validation, rollback, image pin, and troubleshooting procedures.

Both environments use `playbooks/deploy.yml`. The inventory selects
the target. CI does not run that full playbook and does not deploy
production. An operator still deploys production manually.

A `vX.Y.Z` tag on the API repository runs
`playbooks/deploy-dev-api.yml` against the dev inventory after the
image is published. That play recreates only `qatu-api` from
`DEV-X.Y.Z` and fails unless `/health` answers. It does not deploy
the client or production.

### Inventory

| Path | What it stores |
| --- | --- |
| `inventories/prod/hosts.yml` | Host name `qatu-prod-server` only. No IP and no DNS name. |
| `inventories/prod/group_vars/all/vars.yml` | Non-secret pins, including the LTS image tags. |
| `inventories/prod/group_vars/all/vault.yml` | Encrypted secrets. Gitignored. Copy from `vault.yml.example`. |
| `.env` | Gitignored operator values: target IP, SSH user, bastion, hostname. |

`ansible_host` is `TARGET_HOST_IP`. The bastion is `BASTION_HOST` and
`BASTION_USER`. Leave `API_IMAGE` and `CLIENT_IMAGE` empty in `.env`
to use the inventory resolution/fallback.

### Images

Production deploys resolve the latest published `LTS-X.Y.Z` tag from
GHCR at deploy time. `scripts/deploy-prod-client.sh` exports
`CLIENT_IMAGE` and `CLIENT_IMAGE_VERSION`, and the production inventory
reads them through `lookup('env', ...)`, overriding the static fallback.
Leave `PROD_CLIENT_IMAGE` and `PROD_CLIENT_IMAGE_VERSION` unset in GitHub
repository variables so this dynamic resolution is used.

The client static fallback in
`inventories/prod/group_vars/all/vars.yml` is `LTS-3.3.0` (the next
planned production release) and is used only for manual runs without
those environment variables. The API role resolves the latest published
LTS tag when its pin is omitted. The play fails unless both the image
tag and `*_IMAGE_VERSION` are `LTS-X.Y.Z`. `latest`, `DEV-X.Y.Z`, and
`vX.Y.Z` are refused. `vX.Y.Z` is the git tag and the registry tag
published before promotion. Production uses the LTS tag created after
acceptance.

To pin a manual deployment, set the four image lines in
`inventories/prod/group_vars/all/vars.yml` to the new LTS tag, review
that change, then run the production command below again.

GHCR images are public. `GHCR_PAT` is not required for this deploy.
The registry token in the vault is only needed if
`GHCR_REGISTRY_REQUIRED` is true.

### Seeding

`RUN_SEEDS=false` in the rendered API env, so the container does not
run every seeder. When `seed_reference_data` is true, Ansible runs
only these two files:

| Seeder | Production |
| --- | --- |
| `20261010000023-seed-roles.js` | Automatic, after `/health` |
| `20261010000024-seed-categories.js` | Automatic, after `/health` |
| `20261010000025-seed-admin-user.js` | Never |
| `20261010000026-seed-sample-products.js` | Never |
| `20261117000000-seed-profiles-for-seeded-users.js` | Never |

Dev does not set `seed_reference_data`, so this task does not run there.

### Admin user

The playbook does not create the admin and does not change an existing
password. After roles exist, run this once from an API checkout, with
the production Supabase variables in the environment:

```bash
pnpm create-admin
```

If that auth user already exists, the script assigns the admin role and
leaves the password as it is. See `api/.docs/PRODUCTION-BOOTSTRAP.md`
for the one-time Supabase project setup, including the
`handle_new_user` SQL. That SQL is not applied by Ansible.

### Required operator values

| Name | Where it lives | Purpose |
| --- | --- | --- |
| `TARGET_HOST_IP`, `TARGET_SSH_USER` | `.env` | Production SSH target |
| `BASTION_HOST`, `BASTION_USER` | `.env` | Jump host |
| `USER_KEY_PATH` | `.env` | Private key path, not the key |
| `PUBLIC_HOSTNAME` | `.env` | Public site name |
| Vault password file | `~/.vault-pass-qatu`, outside git | Decrypts `vault.yml` |
| `vault_database_url`, Supabase URL and keys, JWT, RabbitMQ | Encrypted vault | API runtime |
| `ADMIN_EMAIL`, `ADMIN_PASSWORD` | Shell environment for `pnpm create-admin` only | First admin, once |

Rotate a secret by editing the local vault and redeploying. Do not
print the vault password or the service-role key. Do not commit
`vault.yml` or `.env`.

### Manual production command

```bash
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/prod/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu'
```

### Dual-CI

GitHub Actions and GitLab CI both lint YAML and Ansible, validate the
playbooks and dev/prod inventories, and run the mock apply playbook.
Pipelines run for pushes to `main` and merge requests/pull requests
targeting `main`. GitLab CI uses the project runner; if no active runner
is assigned, a GitLab project maintainer must enable or register one in
the project's CI/CD runner settings. The project currently has shared
runners enabled, including online Linux runners.

Commit messages are validated by `scripts/check-commit-msg.sh`, which rejects
any `Co-authored-by:` trailer. Enable the hook once per clone with
`git config core.hooksPath .githooks`; both CI platforms run the same script,
so `git commit --no-verify` does not bypass enforcement. See ADR-037.

---

## Bastion access and operator workstation setup

SSH access to either target goes through the bastion at `<BASTION_HOST>`.
The dev and prod targets use their respective internal addresses,
`<DEV_TARGET_IP>` and `<PROD_TARGET_IP>`.

### Place the PEM keys

You need two private keys in PEM format
(each begins with `-----BEGIN <TYPE> PRIVATE KEY-----` and ends
with `-----END <TYPE> PRIVATE KEY-----`). Save each key verbatim
to the paths referenced by `~/.ssh/config`:

```bash
mkdir -p ~/.ssh
# Write ~/.ssh/qatu-bastion with the bastion PEM key
# Write ~/.ssh/qatu-target with the target PEM key
chmod 600 ~/.ssh/qatu-bastion ~/.ssh/qatu-target
ssh-keyscan -H <BASTION_HOST> >> ~/.ssh/known_hosts
```

Do NOT base64-encode the keys for workstation use — they are
already PEM. Base64 is only required when the keys are stored
as CI/CD secrets.

### SSH config for the bastion hop

Add to `~/.ssh/config` (create if missing):

```text
Host <BASTION_HOST>
    User <BASTION_USER>
    IdentityFile ~/.ssh/qatu-bastion
    IdentitiesOnly yes

Host qatu-dev
    HostName <DEV_TARGET_IP>
    User <TARGET_SSH_USER>
    IdentityFile ~/.ssh/qatu-target
    ProxyJump <BASTION_HOST>

Host qatu-prod
    HostName <PROD_TARGET_IP>
    User <TARGET_SSH_USER>
    IdentityFile ~/.ssh/qatu-target
    ProxyJump <BASTION_HOST>
```

For a one-off connection without these host aliases, use the same
ProxyJump pattern with the appropriate environment's target:

```bash
ssh -i "<user-key>" \
  -J "<bastion-user>@<bastion-host>" \
  "<target-user>@<target-ip>" "hostname && whoami"
```

### Smoke test

```bash
# Run the command matching the selected environment.
ssh qatu-dev "hostname && whoami"
ssh qatu-prod "hostname && whoami"
```

Run the command for the environment being deployed. Expected: that
target's hostname, then `<TARGET_SSH_USER>`.

Note: connecting directly to the bastion with a login shell
may print "This account is currently not available." — the bastion
is typically jump-only. ProxyJump works without a bastion shell.
Use `ssh qatu-dev` or `ssh qatu-prod`; never shell into the bastion directly.

### Environment variable for Ansible

The inventory reads the target key path from `USER_KEY_PATH`:

```bash
export USER_KEY_PATH="$HOME/.ssh/qatu-target"
```

Add this to `~/.bashrc` (or `~/.zshrc`) if you run Ansible often.

---

## Vault setup (first time only)

Application secrets (Supabase keys, JWT secret, database URL, and
RabbitMQ password) live in separate encrypted `ansible-vault` files
for dev and prod. The SonarQube DB password is required only in the
dev vault; SonarQube is not deployed to production.

The encrypted vault is **NOT committed to git** — each operator
maintains their own copy on their workstation. The repository
ships `vault.yml.example` as the template.
Each operator maintains their own `vault.yml` on their own
workstation; the file is gitignored (`inventories/*/group_vars/all/vault.yml`)
so it can never be accidentally committed.
Coordinate the vault password with your teammates via the team
password manager — do not commit it anywhere.

### Create the master password

```bash
openssl rand -base64 32 > ~/.vault-pass-qatu
chmod 600 ~/.vault-pass-qatu
```

Store this password in your team's password manager (Bitwarden,
KeePassXC, or similar) — losing it means re-encrypting all
secrets.

### Create and encrypt the vault

Create separate vault files for development and production from their
corresponding examples. Keep each file local and gitignored:

```bash
cp inventories/dev/group_vars/all/vault.yml.example \
   inventories/dev/group_vars/all/vault.yml
cp inventories/prod/group_vars/all/vault.yml.example \
   inventories/prod/group_vars/all/vault.yml
# Edit each file and replace every CHANGEME value with the matching
# environment's credentials.
${EDITOR:-vi} inventories/dev/group_vars/all/vault.yml
${EDITOR:-vi} inventories/prod/group_vars/all/vault.yml

ansible-vault encrypt \
  inventories/dev/group_vars/all/vault.yml \
  --vault-password-file ~/.vault-pass-qatu
ansible-vault encrypt \
  inventories/prod/group_vars/all/vault.yml \
  --vault-password-file ~/.vault-pass-qatu
```

SonarQube provisioning and maintenance use the dev inventory and dev
vault only:

```bash
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy-sonarqube.yml --vault-password-file ~/.vault-pass-qatu'
```

Do not provision SonarQube, its database password, or access to port 9000
in production. The SonarQube-only playbook is guarded by
`sonarqube_enabled`; it skips all deployment tasks when the selected
inventory disables the service.

Verify both vaults are readable and do not contain placeholders before
deployment:

```bash
for env in dev prod; do
  ansible-vault view "inventories/${env}/group_vars/all/vault.yml" \
    --vault-password-file ~/.vault-pass-qatu >/dev/null
  if ansible-vault view "inventories/${env}/group_vars/all/vault.yml" \
    --vault-password-file ~/.vault-pass-qatu | grep -Eq 'CHANGEME|REPLACE'; then
    echo "Unfilled vault placeholders found in ${env}" >&2
    exit 1
  fi
done
```

Edit a vault later with the same password:

```bash
ansible-vault edit inventories/dev/group_vars/all/vault.yml \
  --vault-password-file ~/.vault-pass-qatu
ansible-vault edit inventories/prod/group_vars/all/vault.yml \
  --vault-password-file ~/.vault-pass-qatu
```

### Optional registry credentials

The deployed GHCR images are public, so registry credentials can remain
unset. If package visibility changes, use a GHCR **Personal Access Token**
(read:packages scope) and set:

- `vault_registry_username` — your GitHub username or org bot account
- `vault_registry_token` — the token value (classic PAT or fine-grained)

---

## Pre-deployment verification checklist

Run ALL of these checks from the operator workstation BEFORE
running any ansible-playbook. Each failure has a specific
fix in the Troubleshooting section below.

### 0. DNS resolves to the selected environment (informational)

```bash
dig +short <PUBLIC_HOSTNAME>
```

Expected: the selected environment's `<TARGET_HOST_IP>`. If empty,
the DNS A record has not been configured yet. Containers can start,
but public application endpoints will not be reachable until DNS resolves.
The SonarQube hostname is relevant only to dev.

### 1. Bastion + ProxyJump chain for the selected environment

```bash
ssh qatu-dev "hostname && whoami"
ssh qatu-prod "hostname && whoami"
```

Run the command for the selected environment. Expected: its server
hostname, then `<TARGET_SSH_USER>`. The bastion itself is jump-only and
will reject a direct shell; that is not an error.

### 2. Passwordless sudo

```bash
# Run the command matching the selected environment.
ssh qatu-dev "sudo -n true && echo SUDO_OK"
ssh qatu-prod "sudo -n true && echo SUDO_OK"
```

Expected: `SUDO_OK` for the selected environment. If this fails,
passwordless sudo has not been provisioned for `<TARGET_SSH_USER>` —
request it before proceeding.

### 3. Target OS

```bash
# Run the command matching the selected environment.
ssh qatu-dev "lsb_release -ds"
ssh qatu-prod "lsb_release -ds"
```

Expected: `Ubuntu 22.04 LTS`, `Ubuntu 24.04 LTS`, or `Ubuntu 26.04.1 LTS`.
Other versions are not supported.

### 4. Target resource budget

```bash
# Run the command matching the selected environment.
ssh qatu-dev "free -h && nproc && df -h /"
ssh qatu-prod "free -h && nproc && df -h /"
```

Expected: at least 2 CPUs and at least 20 GB free on `/`. Dev should
have at least 4 GB RAM because SonarQube's JVM and Elasticsearch need
about 2 GB; production does not run SonarQube.

### 5. Firewall ingress (informational)

From your workstation:

```bash
curl -sI --connect-timeout 3 --max-time 5 \
  http://<TARGET_HOST_IP> | head -1
```

Before deployment, this will time out (nginx not installed yet).
After deployment, `http://<TARGET_HOST_IP>` should return an HTTP response
from `qatu-lb` on port 80 (TLS termination is handled externally by
the gateway). If it still times out after deployment, the
firewall may be blocking gateway traffic. Also verify the gateway can
reach host port 5000 (API). Only dev requires the gateway path to port 9000
for SonarQube. Keep SSH restricted to the bastion and do not open port
15672; host firewall rules are managed outside Ansible.

### 6. Registry access (public GHCR images)

The published GHCR images are public; registry login is not required
unless the package visibility changes.

### 7. Vault readable and complete

```bash
ansible-vault view \
  inventories/dev/group_vars/all/vault.yml \
  --vault-password-file ~/.vault-pass-qatu >/dev/null
ansible-vault view \
  inventories/prod/group_vars/all/vault.yml \
  --vault-password-file ~/.vault-pass-qatu >/dev/null
```

Both commands must succeed. If either fails, the vault password is wrong
or the corresponding file is not encrypted.

Check that neither environment vault contains placeholder values:

```bash
for env in dev prod; do
  if ansible-vault view "inventories/${env}/group_vars/all/vault.yml" \
    --vault-password-file ~/.vault-pass-qatu | grep -Eq 'CHANGEME|REPLACE'; then
    echo "Unfilled vault placeholders found in ${env}" >&2
    exit 1
  fi
done
```

If a placeholder remains, edit that environment's vault and fill in its
real values before deployment.

Required for application deployment:

- `vault_qatu_jwt_secret`
- `vault_database_url` (Supabase Cloud connection string)
- `vault_supabase_url`, `vault_supabase_anon_key`,
  `vault_supabase_service_role_key`,
  `vault_supabase_storage_public_url`
- `vault_google_client_id`, `vault_google_client_secret`
- `vault_rabbitmq_default_user`, `vault_rabbitmq_default_pass`

Required only in the dev vault for SonarQube:
- `vault_sonarqube_db_password`

The production vault has no SonarQube-specific requirements.

`vault_public_app_url` is an optional override for the public SPA origin used
by image URLs. When empty, the API deployment uses the selected inventory's
`FRONTEND_URL` (or its `PUBLIC_HOSTNAME`-derived default), keeping dev and
production image URLs on their corresponding client origins. The Supabase
anon key is public client configuration; the service-role key and all other
backend credentials remain backend-only.

The client Storage proxy receives `SUPABASE_STORAGE_HOST` at runtime. For
inventory-specific overrides, set `DEV_SUPABASE_STORAGE_HOST` or
`PROD_SUPABASE_STORAGE_HOST` in `.env`; each must be a hostname only. When
empty, the corresponding inventory derives the target from its encrypted
`vault_supabase_storage_public_url`, so a dev override cannot leak into prod.
The client image validates the hostname at startup, and changing the target
does not require rebuilding the image.

The API deployment derives `PGUSER` and `PGDATABASE` from the encrypted
`vault_database_url`. This lets the pinned image's `pg_isready` startup check
probe the Supabase pooler using the same user and database as the application
connection string. It also URL-encodes the encrypted RabbitMQ credentials
when composing `RABBITMQ_URL`, so reserved characters in the password do not
break AMQP URL parsing.

---

## Deploy

Publish the API and client images before deployment. GHCR is public, so
operators do not need to configure registry login.

```bash
docker manifest inspect \
  ghcr.io/jalau-capstones/qatu-api:latest \
  > /dev/null && echo "api OK"
docker manifest inspect \
  ghcr.io/jalau-capstones/qatu-client:latest \
  > /dev/null && echo "client OK"
```

Both must print OK. If not, publish the images before deployment.

Set `DEPLOY_MODE=production` in the rendered API environment and ensure the
environment-specific Ansible Vault contains the Supabase Cloud connection
string, URL, and keys. The `qatu-client` container receives only
`VITE_API_BASE_URL`, `VITE_SUPABASE_URL`, and `VITE_SUPABASE_ANON_KEY`, plus
the runtime-only `SUPABASE_STORAGE_HOST` derived from the storage URL in the
selected encrypted vault (or overridden by its environment-specific `.env`
variable).
At startup, `docker/40-generate-config.sh` writes these values to
`/usr/share/nginx/html/config.js` as `window.APP_CONFIG`. Updating these
container environment variables does not require rebuilding the client image.
The deployment defaults `VITE_API_BASE_URL` to `/v1` for the same-origin
reverse-proxy route; set a different value in `.env` only when the deployment
needs a browser-reachable API URL.

### Host reliability and network access

The dev-only `sonarqube` role persists and applies
`vm.max_map_count=262144` in `/etc/sysctl.d/99-qatu-sonarqube.conf`;
the setting survives reboot. Production does not run the SonarQube role.

The `docker` role merges bounded `json-file` log defaults (`max-size: 10m`,
`max-file: 3`) into the existing Docker daemon configuration and preserves
other daemon settings. A daemon restart is triggered only when that
configuration changes. On an existing production host, schedule the first
change for a maintenance window. Docker daemon defaults apply to newly
created containers; recreate existing containers in that window to apply
log rotation to them. If an existing daemon uses a non-`json-file` log
driver, the role stops for operator review rather than silently replacing it.

Ansible does not manage UFW or the host firewall. Before either deployment,
verify that SSH (TCP 22) is allowed from the bastion and that the gateway's
L4 source addresses can reach host ports 80 (client/reverse proxy) and 5000
(API). Port 9000 is only required for the dev-only SonarQube service.
Production does not require SonarQube access or a port 9000 firewall rule.
Do not expose RabbitMQ management port 15672 on the host or open it in the
firewall.

### Development API recreate

`playbooks/deploy-dev-api.yml` replaces the running API container
even when the compose file did not change. Set the image to the
published DEV tag. Do not point it at `latest`, `vX.Y.Z`, or `LTS`.

```bash
API_IMAGE=ghcr.io/jalau-capstones/qatu-api:DEV-3.2.0 \
API_IMAGE_VERSION=DEV-3.2.0 \
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy-dev-api.yml --vault-password-file ~/.vault-pass-qatu'
```

The API pipeline runs that command on an exact `vX.Y.Z` tag, after
`push-image`. RabbitMQ and the reverse proxy must already be up.
The job fails when the in-container `/health` check does not pass.

Run the full deployment playbook:

```bash
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu'
```

Use the production inventory to deploy production:

```bash
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/prod/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu'
```

The playbook runs the application roles `common`, `docker`,
`reverse-proxy`, `qatu-rabbitmq`, `qatu-api`, and `qatu-client`.
The `sonarqube` role runs only when `sonarqube_enabled: true`, which is
set in the dev inventory and is false in production.

The SonarQube-only playbook is for dev provisioning or repair only:

```bash
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy-sonarqube.yml --vault-password-file ~/.vault-pass-qatu'
```

Note: on Ubuntu 24.04 and 26.04, the `common` role installs the Python Docker
SDK with `--break-system-packages`; Ubuntu 22.04 does not need that option.

### Pre-provisioned operator actions

After the first dev deploy, log into the dev SonarQube instance to complete
setup. This section does not apply to production:

1. Browse to `https://sonar.<PUBLIC_HOSTNAME>/`
2. Log in with the default `admin` / `admin`, then rotate the
   password immediately
3. Create a local project `qatu-api` (Branch: main)
4. Create a local project `qatu-client` (Branch: main)
5. Create Quality Gate "Qatu Way" with 7 conditions:
   - Coverage on New Code >= 80.0%
   - Coverage Overall >= 80.0%
   - Maintainability Rating Overall = A
   - Reliability Rating Overall = A
   - Security Rating Overall = A
   - Security Hotspots Reviewed Overall = 100%
   - Duplicated Lines on New Code <= 3.0%
6. Set "Qatu Way" as the default gate
7. For each project, generate an analysis token, and store it as
   `SONAR_TOKEN` in the corresponding project's CI/CD
   variables (masked + protected)
8. Store `SONAR_HOST_URL=https://sonar.<PUBLIC_HOSTNAME>/`
   in each project's CI/CD variables

The playbook's `uri` pre-flight at the top of the SonarQube role
will fail with operator instructions if the gate does not exist
yet — that is by design.

### Targeted deploy (single role)

```bash
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu --tags qatu-api'
```

Tagged runs assume the network-owning roles (reverse-proxy
creates `qatu-edge`, qatu-rabbitmq creates `qatu-backend`,
qatu-api creates `qatu-net`) have run at least once. On a
fresh server, run the full playbook first.

---

## Client runtime configuration

The client image's startup script generates `/config.js`
(`window.APP_CONFIG`) from the container environment. Ansible supplies:

| Variable | Default/source | Purpose |
|----------|----------------|---------|
| `VITE_API_BASE_URL` | `/v1` | Same-origin API route through the client/reverse proxy |
| `VITE_SUPABASE_URL` | `vault_supabase_url` | Supabase project URL |
| `VITE_SUPABASE_ANON_KEY` | `vault_supabase_anon_key` | Public Supabase client key |

Set the `VITE_*` values in `.env` to override them for a deployment. Blank
Supabase overrides use the environment-specific vault values. Changes take
effect when the container is recreated; they do not require rebuilding the
image. This runtime configuration applies to both dev and prod; configure
`.env` for the matching inventory before deploying. Never pass
`vault_supabase_service_role_key`, `vault_qatu_jwt_secret`,
`vault_google_client_secret`, database credentials, or other backend-only
secrets to the client container.

---

### CD variables and secrets

Set these in GitHub Actions or GitLab CI; do not commit real values.

| Name | Required | GitHub/GitLab scope | Default / format |
| --- | --- | --- | --- |
| `TARGET_HOST_IP` | Required for deploy | GitHub/GitLab variable | Production/Development target IP or hostname |
| `TARGET_SSH_USER` | Required for deploy | GitHub/GitLab variable | SSH account on the target |
| `BASTION_HOST` | Required for deploy | GitHub/GitLab variable | SSH bastion hostname |
| `BASTION_USER` | Required for deploy | GitHub/GitLab variable | SSH bastion account |
| `PUBLIC_HOSTNAME` | Required for deploy | GitHub/GitLab variable | Public base hostname |
| `API_IMAGE` | Optional | GitHub/GitLab variable/alias | Candidate `ghcr.io/jalau-capstones/qatu-api:LTS-X.Y.Z` |
| `API_IMAGE_VERSION` | Optional | GitHub/GitLab variable/alias | `LTS-X.Y.Z`; defaults by GHCR latest-resolution |
| `CLIENT_IMAGE` | Optional | GitHub/GitLab variable/alias | Candidate `ghcr.io/jalau-capstones/qatu-client:LTS-X.Y.Z` |
| `CLIENT_IMAGE_VERSION` | Optional | GitHub/GitLab variable/alias | `LTS-X.Y.Z`; defaults by GHCR latest-resolution |
| `PROD_API_IMAGE` | Optional | GitHub/GitLab variable | CI alias for `API_IMAGE` |
| `PROD_API_IMAGE_VERSION` | Optional | GitHub/GitLab variable | CI alias for `API_IMAGE_VERSION` |
| `PROD_CLIENT_IMAGE` | Optional | GitHub/GitLab variable | CI alias for `CLIENT_IMAGE` |
| `PROD_CLIENT_IMAGE_VERSION` | Optional | GitHub/GitLab variable | CI alias for `CLIENT_IMAGE_VERSION` |
| `DEPLOY_FORCE` | Optional | CI variable or playbook env | `true` to force same-version cutover; default `false` |
| `SMOKE_RETRIES` | Optional | CI variable or playbook env | Per-check attempts; default `8` |
| `SMOKE_RETRY_DELAY` | Optional | CI variable or playbook env | Seconds; default `3` |
| `SMOKE_TIMEOUT` | Optional | CI variable or playbook env | Curl seconds; default `5` |
| `PROD_VAULT_YML` | Required for production | GitHub/GitLab secret/file | Encrypted Ansible vault YAML |
| `PROD_VAULT_PASSWORD` | Required for production | GitHub/GitLab secret | Vault password |
| `PROD_TARGET_SSH_KEY` | Required for production | GitHub/GitLab secret/file | Target PEM/base64 PEM |
| `PROD_BASTION_SSH_KEY` | Required for production | GitHub/GitLab secret/file | Bastion PEM/base64 PEM |
| `ROLLBACK_CONFIRM` | Required for GitLab rollback | GitLab protected variable | Exact `ROLLBACK` |
| `ROLLBACK_OPERATOR` | Required for rollback | GitHub input/GitLab variable | Operator name or handle |
| `ROLLBACK_REASON` | Required for rollback | GitHub input/GitLab variable | Incident/change reason |
| `ROLLBACK_AUTHORIZED` | Required for CLI/API rollback | Playbook environment | Exact `true` |
| `TARGET_LTS_VERSION` | Optional | CLI/CI rollback input | `LTS-X.Y.Z`; omitted uses previous release |

See [Blue/Green production guide](.docs/BLUE-GREEN-PRODUCTION.md).

## Verify

After a successful deploy, run these checks from the operator
workstation, using `qatu-dev` for dev or `qatu-prod` for prod.

### Container health

```bash
ssh qatu-dev "docker ps --format 'table {{.Names}}\t{{.Status}}'"
# For production:
ssh qatu-prod "docker ps --format 'table {{.Names}}\t{{.Status}}'"
```

Expected running containers (all `Up`):

Dev:
- qatu-lb
- qatu-sonarqube
- qatu-sonarqube-db
- qatu-rabbitmq
- qatu-api
- qatu-client

Prod:
- qatu-lb
- qatu-rabbitmq
- qatu-api
- qatu-client

Production must not run `qatu-sonarqube` or `qatu-sonarqube-db`.

### Public endpoints

Public traffic hits the gateway over HTTPS, which
terminates TLS and L4-forwards each endpoint to its VM host port:

- `${FRONTEND_URL}`       -> VM port 80 (Client via `qatu-lb`)
- `${API_URL}`            -> VM port 5000 (API)
- `${SONAR_HOST_URL}`     -> VM port 9000 (dev only; no prod endpoint)

> The exact subdomain pattern (dot, hyphen, or other) is **deployment-specific**.
> Configure `FRONTEND_URL` and `API_URL` in `.env` for the selected
> environment when its public hostnames differ from the defaults.
> `SONAR_HOST_URL` is a dev-only override; if blank, Ansible derives
> `https://sonar.<PUBLIC_HOSTNAME>/`. Do not set or verify it for prod.

```bash
# Values come from .env after running: source scripts/load-env.sh
# Client health (port 80)
curl -sI "${FRONTEND_URL%/}/health" | head -3

# Client SPA (port 80)
curl -sI "${FRONTEND_URL%/}/" | head -3

# API health (port 5000)
curl -s "${API_URL%/}/v1/health"

```

For dev only, verify the SonarQube system status on port 9000:

```bash
SONAR_STATUS_URL="${SONAR_HOST_URL:-https://sonar.${PUBLIC_HOSTNAME}/}"
curl -s "${SONAR_STATUS_URL%/}/api/system/status"
```

### Admin interfaces (not publicly exposed)

RabbitMQ management is exposed only inside the `qatu-backend` Docker network.
There is no host binding for port 15672, so forwarding
`localhost:15672` on the SSH host will be refused. Discover the current
container address over SSH, then forward only your workstation's loopback
port to that address through the SSH host:

```bash
SSH_HOST=qatu-dev # Set qatu-prod for production.
RABBITMQ_IP=$(ssh "$SSH_HOST" \
  "sudo docker inspect --format='{{ (index .NetworkSettings.Networks \"qatu-backend\").IPAddress }}' qatu-rabbitmq")
test -n "$RABBITMQ_IP"
ssh -N -o ExitOnForwardFailure=yes \
  -L "127.0.0.1:15672:${RABBITMQ_IP}:15672" "$SSH_HOST"
```

Keep the SSH session open, then browse to `http://127.0.0.1:15672`.
Authenticate with `vault_rabbitmq_default_user` and
`vault_rabbitmq_default_pass` from the selected environment's encrypted
vault. Stop the tunnel with Ctrl-C when finished. Do not add a Compose
`ports:` mapping or a public firewall rule for port 15672.

The gateway and host firewall are managed outside Ansible. Verify SSH is
restricted to the bastion and that only the gateway's required L4 paths to
ports 80 and 5000 are allowed. Port 9000 is dev-only; keep it closed in prod.
Keep port 15672 private in both environments.

---

### Deployment strategy validation

Run static checks before either deployment:

```bash
yamllint -c .yamllint
ansible-lint playbooks
ansible-lint roles
ansible-playbook playbooks/deploy.yml -i inventories/dev/hosts.yml --syntax-check
ansible-playbook playbooks/deploy.yml -i inventories/prod/hosts.yml --syntax-check
ansible-playbook playbooks/ci-mock.yml
```

**Development recreate**

`playbooks/deploy-dev-api.yml` replaces `qatu-api` with `recreate: always`
from an exact `DEV-X.Y.Z` image derived from the exact `vX.Y.Z` release tag.
It is not Blue/Green and does not route production. Verify:

```bash
ssh qatu-dev "docker inspect --format '{{.Name}} {{.State.Status}} {{.State.Health.Status}}' qatu-api"
ssh qatu-dev "docker exec qatu-api wget -q -O /dev/null http://127.0.0.1:3000/health"
```

**Production Blue/Green**

`playbooks/deploy.yml` in production deploys the inactive
`qatu-api-blue` or `qatu-api-green` slot, validates Docker state and
in-container `/health`, then validates and reloads `qatu-lb`. Verify:

```bash
ssh qatu-prod "docker ps --format '{{.Names}}\t{{.Status}}'"
ssh qatu-prod "cat /opt/qatu/api/blue-green-state/active-slot"
ssh qatu-prod "cat /opt/qatu/api/blue-green-state/active-release.json"
ssh qatu-prod "docker exec qatu-lb nginx -t"
ssh qatu-prod "docker exec qatu-lb wget -q -O /dev/null http://127.0.0.1/health"
```

Use `playbooks/deploy-prod-api-rollback.yml` only to return traffic and the
release pin to the retained prior slot. Validate `previous-slot`,
`previous-release.json`, candidate health, `nginx -t`, reload, and LB health
before closing the incident.

---

## Idempotency proof

A second consecutive run must report `changed=0` across all roles.

```bash
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu'
# Compare: "changed=N" from the first run vs "changed=0" from the
# second run.

# Repeat against production with its own .env values and vault:
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/prod/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu'
```

If any role reports `changed > 0` on the second run, inspect the
specific task output — declarative modules should be idempotent by
construction.

---

## Rollback

### Scenario 1 — a configuration commit is broken

```bash
# Revert the working tree to the last-known-green commit
git log --oneline -n 10
git checkout <last-good-commit> -- playbooks/ roles/ inventories/
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu'
```

### Scenario 2 — a container image is broken

Pin the image tag in `inventories/dev/group_vars/all/vars.yml`:

```yaml
api_image_version: "v2.0.0"   # was v2.1.0
api_image: "ghcr.io/jalau-capstones/qatu-api:v2.0.0"   # was :latest
```

Then run the affected role only:

```bash
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu --tags qatu-api'
```

Reverse the same edit after the fix to return to `:latest`.

### SonarQube rollback (dev only)

SonarQube state is in named volumes (`sonarqube_data`,
`sonarqube_db_data`). To reset the instance:

```bash
ssh qatu-dev
cd /opt/qatu/sonarqube
docker compose down -v
exit
# Re-run the sonarqube role
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu --tags sonarqube'
```

---

## Troubleshooting

| Symptom | Cause | Fix |
|---------|-------|-----|
| `ssh: connect to host <BASTION_HOST> port 22: Connection timed out` | Bastion unreachable or key missing | Check `ssh -i ~/.ssh/qatu-bastion <BASTION_USER>@<BASTION_HOST>` |
| `Permission denied (publickey)` on `qatu-dev` or `qatu-prod` | Wrong target key or env var unset | Confirm `USER_KEY_PATH` and `ssh-add -l` |
| `docker pull` fails with `denied` on `ghcr.io` | Registry credentials missing or expired | Update `vault_registry_token` and re-run `--tags registry-login` |
| `lb` serves 502 on `/` immediately after deploy | `qatu-client` not yet started | Wait 30–60s; resolver picks up the new container |
| Dev SonarQube status `DOWN` / container restarts | DB unreachable or `vm.max_map_count` too low | On dev, check `sysctl vm.max_map_count`; the SonarQube role persists `262144` in `/etc/sysctl.d/99-qatu-sonarqube.conf`. Then check `docker logs qatu-sonarqube-db`. SonarQube is not deployed to prod. |
| Dev SonarQube pre-flight fails with "gate not found" | Manual provisioning not completed in dev | Follow the dev-only "Pre-provisioned operator actions" section. Production has no SonarQube gate or credential requirements. |
| `qatu-sonarqube` or `qatu-sonarqube-db` exists on prod | A previous/manual deployment may have left containers or volumes behind | The production playbooks now skip SonarQube. Inspect existing resources and schedule a separate, reviewed decommission; deployment does not delete old data. |
| RabbitMQ tunnel to `localhost:15672` is refused | RabbitMQ has no host port binding; the forwarded target must be its current Docker-network IP | Follow the RabbitMQ SSH tunnel steps in "Verify"; do not publish port 15672. |
| Docker containers created before log rotation still use unbounded logs | Daemon `log-opts` defaults apply only to newly created containers | Schedule a maintenance window and recreate existing containers after the Docker daemon configuration is applied. |
| Docker role stops because the daemon uses a non-`json-file` log driver | The role does not replace existing logging drivers automatically | Review the host's log collection requirements and daemon config before changing the driver to `json-file`. |
| `qatu-api` fails health check | Migrations still running or DB unreachable | `ssh qatu-dev "docker logs qatu-api --tail 100"` or use `qatu-prod` for prod |
| Idempotency run reports `changed > 0` | Usually a template diff | Inspect the specific task's `changed` output; fix the template |
| `docker manifest inspect` on api:latest returns `manifest unknown` | The API image has not been published | Publish the API image to GHCR, then verify with `docker manifest inspect ghcr.io/jalau-capstones/qatu-api:latest` |
| `docker manifest inspect` fails with `denied` | The user's Docker config was not updated | Run the docker role again (it copies `/root/.docker/config.json` to the user). |
| Dev SonarQube `/api/system/status` returns DOWN | Postgres backend unreachable or still starting | Run `ssh qatu-dev "docker logs qatu-sonarqube-db --tail 50"` and `ssh qatu-dev "docker logs qatu-sonarqube --tail 50"`. Do not run these checks against prod; SonarQube is dev-only. |
| SonarQube-only playbook skips all deployment roles | `sonarqube_enabled` is false or unset in the selected inventory | This is expected for prod. Use `inventories/dev/hosts.yml` and the dev `.env` to provision SonarQube. |
| A repeated deploy reports `changed > 0` for `docker` role | Docker registry login was refreshed or a package changed | Inspect the task output; public GHCR images do not normally require login |
| Direct SSH to bastion prints "This account is currently not available." | Bastion is jump-only (no login shell). Expected. | Use `ssh qatu-dev` or `ssh qatu-prod`; the ProxyJump in `~/.ssh/config` routes through the bastion automatically. |
| `apt install` fails on Ubuntu 26.04 with "Unable to locate package python3-docker" | `python3-docker` removed from `common_packages`; SDK is pip-installed | Expected. The pip fallback in `roles/common/tasks/main.yml` handles it. |
| Docker apt repo 404 (missing distro entry for 26.04) | Docker has not published a repo for 26.04's codename | `docker_apt_distro_codename` is already overridden to `noble` in `vars.yml`; the warn task confirms it is in effect. Remove the override once Docker adds 26.04. |
| `dig +short <PUBLIC_HOSTNAME>` returns nothing | DNS A record not configured | Configure the DNS record before relying on public application endpoints; the SonarQube hostname is dev-only. |
| `ansible-vault view` fails with "Decryption failed" | Wrong vault password or file corrupted | Confirm `~/.vault-pass-qatu` is the same file used when encrypting. Re-create from password manager backup. |
| `ansible-playbook --syntax-check` fails with "the role 'X' was not found" in CI | World-writable CI directory causes Ansible to ignore `ansible.cfg` | Ensure `ANSIBLE_CONFIG` is set as a CI/CD variable |
| `qatu-lb` status is `(unhealthy)` | Load balancer health check failed | Inspect `docker logs qatu-lb` and confirm the `/health` endpoint responds locally. |
| Gateway returns 502 Bad Gateway | Gateway cannot reach a required target host port | Verify `docker ps` and gateway access to ports 80 and 5000. Port 9000 is only used by dev SonarQube and must not be required for prod. |

---

## Repository layout

```text
.
├── .github/
│   └── workflows/
│       └── ci.yml
├── .gitlab-ci.yml
├── ansible.cfg
├── .ansible-lint
├── .env.example
├── .gitignore
├── .yamllint
├── LICENSE
├── README.md
├── requirements.yml
├── inventories/
│   ├── dev/
│   │   ├── hosts.yml
│   │   └── group_vars/all/{vars.yml, vault.yml.example}  # vault.yml is local + gitignored
│   └── prod/
│       ├── hosts.yml                  # <TARGET_HOST_IP>
│       └── group_vars/all/{vars.yml, vault.yml.example}
├── playbooks/
│   ├── deploy.yml                # Full application stack
│   ├── deploy-sonarqube.yml      # SonarQube only
│   ├── ci-mock.yml               # Lab W4
│   ├── install-docker.yml        # Lab W4
│   └── postgres-sonarqube.yml   # Lab W4
├── roles/                             # 7 roles (see Deploy)
├── scripts/                           # operator helpers (empty for now)
└── .docs/                             # (future)
```

## CI/CD variable audit

This table covers the variables consumed by `.github/workflows/cd.yml`,
`.github/workflows/prod-rollback.yml`, `.gitlab-ci.yml`, `scripts/`, and the
production Ansible roles. Values are examples or formats only; secrets must be
supplied through the CI provider or local protected files.

| Name | Type | Used by | Purpose / expected format |
| --- | --- | --- | --- |
| `PROD_TARGET_HOST_IP`, `PROD_TARGET_SSH_USER`, `PROD_BASTION_HOST`, `PROD_BASTION_USER`, `PROD_PUBLIC_HOSTNAME` | Plain variables | GitHub deploy/rollback workflows | Production target, bastion, account, and public hostname. |
| `PROD_FRONTEND_URL`, `PROD_API_URL`, `PROD_CORS_ALLOWED_ORIGINS` | Plain variables | GitHub deploy/rollback workflows | Complete URL and comma-separated CORS allowlist values. |
| `PROD_VAULT_PASSWORD`, `PROD_VAULT_YML`, `PROD_TARGET_SSH_KEY`, `PROD_BASTION_SSH_KEY` | Secrets | GitHub deploy/rollback workflows | Vault and PEM/OpenSSH material; never log or commit. |
| `ROLLBACK_CONFIRM`, `ROLLBACK_OPERATOR`, `ROLLBACK_REASON`, `TARGET_LTS_VERSION` | Runtime inputs | GitLab/API rollback | Confirmation is `ROLLBACK`; operator/reason are audit text; target is optional `LTS-X.Y.Z`. |
| `CONFIRM_ROLLBACK`, `operator`, `reason` | Workflow inputs | GitHub rollback | Manual confirmation and rollback audit fields. |
| `DEPLOY_FORCE` | Plain variable | Deploy workflows and roles | `true` only for an intentional same-version cutover; default `false`. |
| `DEPLOYMENT_SHA` | Plain provenance variable | Deploy scripts/roles | Optional CI commit SHA; state files use the resolved image digest and never `unknown`. |
| `API_IMAGE`, `API_IMAGE_VERSION`, `CLIENT_IMAGE`, `CLIENT_IMAGE_VERSION` | Plain local variables | `.env` and playbooks | Explicit candidates; versions must be `LTS-X.Y.Z`. |
| `ANSIBLE_CONFIG`, `ANSIBLE_COLLECTIONS_PATH`, `USER_KEY_PATH`, `VAULT_PASS_FILE` | Plain local/CI variables | CI and operator scripts | Ansible paths, SSH key path, and vault password-file path. |

GitHub repository variables and the four production secrets required by the
tracking workflows are configured in repository settings. GitLab production
connection/file variables are configured as protected variables as well. GitLab
intentionally does not persist rollback confirmation or operator input; those
remain manual protected job inputs so a stored value cannot silently authorize
a rollback.

## References

- ADR-025: Cloud Deployment with Ansible
- ADR-026: Environment Variable Management
- ADR-027: Deployment Architecture
- ADR-028: Quality Gates and Release Versioning
- ADR-029: Ansible Deployment Strategy
- SP-24 through SP-28 (team wiki)
- Ticket #12 (devops/tracking repository)
