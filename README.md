# Qatu Marketplace — DevOps Tracking

Release engineering, CI/CD, and infrastructure-as-code for the
api and client repositories. Ansible playbooks deploy both
applications, SonarQube, and a shared reverse proxy to the
target server.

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
- [Lab W4 quickstart (legacy)](#lab-w4-quickstart-legacy)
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
- Inbound TCP 80 open from the gateway (TLS termination on port 443 is handled externally by the gateway)

---

## Environment setup

Create the operator environment file once, then load it before every
Ansible command:

```bash
cp .env.example .env
# Edit .env and set the target, bastion, domain, and image values.
source scripts/load-env.sh
```

`.env` is gitignored and must never be committed. Secrets remain in the
environment-specific Ansible Vault file:

```text
inventories/dev/group_vars/all/vault.yml
inventories/prod/group_vars/all/vault.yml
```

Use `source scripts/load-env.sh` rather than sourcing `.env` directly:
the helper exports assignments for Ansible's environment lookups. Quote
values containing spaces, for example `SONARQUBE_QUALITY_GATE_NAME="Qatu Way"`.
GHCR authentication is disabled by default for public images; set
`GHCR_REGISTRY_REQUIRED=true` and provide registry credentials in Ansible
Vault only when the configured images are private.

`FRONTEND_URL`, `API_URL`, and `SONAR_HOST_URL` should be set in `.env`
when a deployment's live hostnames differ from the defaults in its
inventory. `VITE_API_BASE_URL` defaults to `/v1`, which is appropriate
when the client and reverse proxy serve the API on the same origin.
`VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY` may be set as runtime
overrides; if blank, the deployment uses `vault_supabase_url` and
`vault_supabase_anon_key` from that environment's vault. Exact hostnames
and local overrides belong in the gitignored `.env`.

Run either deployment after selecting the matching inventory:

```bash
source scripts/load-env.sh
ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml \
  --ask-vault-pass
```

For production, use the production inventory and production vault:

```bash
source scripts/load-env.sh
ansible-playbook -i inventories/prod/hosts.yml playbooks/deploy.yml \
  --ask-vault-pass
```

### Dual-CI

GitHub Actions and GitLab CI both lint YAML and Ansible, validate the
playbooks and dev/prod inventories, and run the mock apply playbook.
Pipelines run for pushes to `main` and merge requests/pull requests
targeting `main`. GitLab CI uses the project runner; if no active runner
is assigned, a GitLab project maintainer must enable or register one in
the project's CI/CD runner settings. The project currently has shared
runners enabled, including online Linux runners.

---

## Bastion access and operator workstation setup

All SSH traffic to the dev server goes through the bastion
at `<BASTION_HOST>` (set in `inventories/<env>/group_vars/all/vars.yml`).
The dev server is at `<TARGET_HOST_IP>` on the internal network.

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
    HostName <TARGET_HOST_IP>
    User <TARGET_SSH_USER>
    IdentityFile ~/.ssh/qatu-target
    ProxyJump <BASTION_HOST>
```

### Smoke test

```bash
ssh qatu-dev "hostname && whoami"
```

Expected: the server hostname, then `<TARGET_SSH_USER>`.

Note: connecting directly to the bastion with a login shell
may print "This account is currently not available." — the bastion
is typically jump-only. ProxyJump works without a bastion shell.
Always use `ssh qatu-dev`; never shell into the bastion directly.

### Environment variable for Ansible

The inventory reads the target key path from `USER_KEY_PATH`:

```bash
export USER_KEY_PATH="$HOME/.ssh/qatu-target"
```

Add this to `~/.bashrc` (or `~/.zshrc`) if you run Ansible often.

---

## Vault setup (first time only)

Server secrets (Supabase keys, JWT secret, database URL, RabbitMQ
password, and SonarQube DB password) live in separate encrypted
`ansible-vault` files for dev and prod.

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

### 0. DNS resolves to the dev server (informational)

```bash
dig +short <PUBLIC_HOSTNAME>
```

Expected: `<TARGET_HOST_IP>` (or your assigned IP). If empty,
the DNS A record has not been configured yet. Containers can
start, but public application and SonarQube endpoints will not
be reachable until DNS resolves.

### 1. Bastion + ProxyJump chain

```bash
ssh qatu-dev "hostname && whoami"
```

Expected: server hostname, then `<TARGET_SSH_USER>`. (The bastion
itself is jump-only and will reject a direct shell — that is not an error.)

### 3. Passwordless sudo

```bash
ssh qatu-dev "sudo -n true && echo SUDO_OK"
```

Expected: `SUDO_OK`. If this fails, passwordless sudo has not been
provisioned for `<TARGET_SSH_USER>` — request it before proceeding.

### 4. Target OS

```bash
ssh qatu-dev "lsb_release -ds"
```

Expected: `Ubuntu 22.04 LTS`, `Ubuntu 24.04 LTS`, or `Ubuntu 26.04.1 LTS`.
Other versions are not supported.

### 5. Target resource budget

```bash
ssh qatu-dev "free -h && nproc && df -h /"
```

Expected: at least 4 GB RAM (SonarQube JVM + Elasticsearch
need ~2 GB alone), at least 2 CPUs, at least 20 GB free on `/`.
If RAM is under 4 GB, SonarQube may OOM-kill during startup.

### 6. Firewall ingress (informational)

From your workstation:

```bash
curl -sI --connect-timeout 3 --max-time 5 \
  http://<TARGET_HOST_IP> | head -1
```

Before deployment, this will time out (nginx not installed yet).
After deployment, `http://<TARGET_HOST_IP>` should return an HTTP response
from `qatu-lb` on port 80 (TLS termination is handled externally by
the gateway). If it still times out after deployment, the
firewall may be blocking inbound port 80.

### 7. Registry access (public GHCR images)

The published GHCR images are public; registry login is not required
unless the package visibility changes.

### 8. Vault readable and complete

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

Required for SonarQube:
- `vault_sonarqube_db_password`

`vault_public_app_url` is optional and should remain empty when Cloud Storage
URLs are used directly. The Supabase anon key is public client configuration;
the service-role key and all other backend credentials remain backend-only.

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
`VITE_API_BASE_URL`, `VITE_SUPABASE_URL`, and `VITE_SUPABASE_ANON_KEY`.
At startup, `docker/40-generate-config.sh` writes these values to
`/usr/share/nginx/html/config.js` as `window.APP_CONFIG`. Updating these
container environment variables does not require rebuilding the client image.
The deployment defaults `VITE_API_BASE_URL` to `/v1` for the same-origin
reverse-proxy route; set a different value in `.env` only when the deployment
needs a browser-reachable API URL.

Run the full deployment playbook:

```bash
ansible-playbook \
  -i inventories/dev/hosts.yml \
  playbooks/deploy.yml \
  --vault-password-file ~/.vault-pass-qatu
```

Use the production inventory to deploy production:

```bash
ansible-playbook \
  -i inventories/prod/hosts.yml \
  playbooks/deploy.yml \
  --vault-password-file ~/.vault-pass-qatu
```

The playbook runs all 7 roles: `common`, `docker`, `reverse-proxy`,
`sonarqube`, `qatu-rabbitmq`, `qatu-api`, `qatu-client`.

The SonarQube-only playbook is available for operating or repairing
SonarQube independently:

```bash
ansible-playbook -i inventories/dev/hosts.yml \
  playbooks/deploy-sonarqube.yml \
  --vault-password-file ~/.vault-pass-qatu
```

Note: on Ubuntu 24.04 and 26.04, the `common` role installs the Python Docker
SDK with `--break-system-packages`; Ubuntu 22.04 does not need that option.

### Pre-provisioned operator actions

After the first deploy, log into SonarQube to complete setup:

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
ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml \
  --vault-password-file ~/.vault-pass-qatu --tags qatu-api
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
image. Never pass `vault_supabase_service_role_key`, `vault_qatu_jwt_secret`,
`vault_google_client_secret`, database credentials, or other backend-only
secrets to the client container.

---

## Verify

After a successful deploy, run these checks from the operator
workstation.

### Container health

```bash
ssh qatu-dev "docker ps --format 'table {{.Names}}\t{{.Status}}'"
```

Expected running containers (all `Up`):

- qatu-lb
- qatu-sonarqube
- qatu-sonarqube-db
- qatu-rabbitmq
- qatu-api
- qatu-client

### Public endpoints

Public traffic hits the gateway over HTTPS, which
terminates TLS and L4-forwards each endpoint to its VM host port:

- `${FRONTEND_URL}`       -> VM port 80 (Client via `qatu-lb`)
- `${API_URL}`            -> VM port 5000 (API)
- `${SONAR_HOST_URL}`     -> VM port 9000 (SonarQube, dev only)

> The exact subdomain pattern (dot, hyphen, or other) is **deployment-specific**.
> The defaults in `vars.yml` are illustrative fallbacks only — operators MUST set
> `FRONTEND_URL`, `API_URL`, and `SONAR_HOST_URL` explicitly in `.env`. See
> "Environment setup" for the variable names.

```bash
# Values come from .env after running: source scripts/load-env.sh
# Client health (port 80)
curl -sI "${FRONTEND_URL%/}/health" | head -3

# Client SPA (port 80)
curl -sI "${FRONTEND_URL%/}/" | head -3

# API health (port 5000)
curl -s "${API_URL%/}/v1/health"

# SonarQube system status (port 9000)
curl -s "${SONAR_HOST_URL%/}/api/system/status"
```

### Admin interfaces (not publicly exposed)

RabbitMQ management: SSH tunnel only.

```bash
ssh -L 15672:localhost:15672 qatu-dev -N
# Then browse http://localhost:15672
# Credentials: value of vault_rabbitmq_default_user / _pass
```

---

## Idempotency proof

A second consecutive run must report `changed=0` across all roles.

```bash
ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml \
  --vault-password-file ~/.vault-pass-qatu
# Compare: "changed=N" from the first run vs "changed=0" from the
# second run.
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
ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml \
  --vault-password-file ~/.vault-pass-qatu
```

### Scenario 2 — a container image is broken

Pin the image tag in `inventories/dev/group_vars/all/vars.yml`:

```yaml
api_image_version: "v2.0.0"   # was v2.1.0
api_image: "ghcr.io/jalau-capstones/qatu-api:v2.0.0"   # was :latest
```

Then run the affected role only:

```bash
ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml \
  --vault-password-file ~/.vault-pass-qatu --tags qatu-api
```

Reverse the same edit after the fix to return to `:latest`.

### SonarQube rollback

SonarQube state is in named volumes (`sonarqube_data`,
`sonarqube_db_data`). To reset the instance:

```bash
ssh qatu-dev
cd /opt/qatu/sonarqube
docker compose down -v
exit
# Re-run the sonarqube role
ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml \
  --vault-password-file ~/.vault-pass-qatu --tags sonarqube
```

---

## Troubleshooting

| Symptom | Cause | Fix |
|---------|-------|-----|
| `ssh: connect to host <BASTION_HOST> port 22: Connection timed out` | Bastion unreachable or key missing | Check `ssh -i ~/.ssh/qatu-bastion <BASTION_USER>@<BASTION_HOST>` |
| `Permission denied (publickey)` on `qatu-dev` | Wrong target key or env var unset | Confirm `USER_KEY_PATH` and `ssh-add -l` |
| `docker pull` fails with `denied` on `ghcr.io` | Registry credentials missing or expired | Update `vault_registry_token` and re-run `--tags registry-login` |
| `lb` serves 502 on `/` immediately after deploy | `qatu-client` not yet started | Wait 30–60s; resolver picks up the new container |
| SonarQube status `DOWN` / container restarts | DB unreachable or `vm.max_map_count` too low | `sudo sysctl -w vm.max_map_count=262144` and check `docker logs qatu-sonarqube-db` |
| SonarQube pre-flight fails with "gate not found" | Manual provisioning not completed | Follow the "Pre-provisioned operator actions" section |
| `qatu-api` fails health check | Migrations still running or DB unreachable | `ssh qatu-dev "docker logs qatu-api --tail 100"` |
| Idempotency run reports `changed > 0` | Usually a template diff | Inspect the specific task's `changed` output; fix the template |
| `docker manifest inspect` on api:latest returns `manifest unknown` | The API image has not been published | Publish the API image to GHCR, then verify with `docker manifest inspect ghcr.io/jalau-capstones/qatu-api:latest` |
| `docker manifest inspect` fails with `denied` | The user's Docker config was not updated | Run the docker role again (it copies `/root/.docker/config.json` to the user). |
| SonarQube `/api/system/status` returns DOWN | Postgres backend unreachable or still starting | `ssh qatu-dev "docker logs qatu-sonarqube-db --tail 50"` and `ssh qatu-dev "docker logs qatu-sonarqube --tail 50"` |
| SonarQube-only playbook reports `Unable to find image 'qatu-client' locally` | The wrong playbook was run or the SonarQube playbook changed unexpectedly | Confirm the command used `playbooks/deploy-sonarqube.yml`, not `playbooks/deploy.yml` |
| A repeated deploy reports `changed > 0` for `docker` role | Docker registry login was refreshed or a package changed | Inspect the task output; public GHCR images do not normally require login |
| Direct SSH to bastion prints "This account is currently not available." | Bastion is jump-only (no login shell). Expected. | Use `ssh qatu-dev` instead; the ProxyJump in `~/.ssh/config` routes through the bastion automatically. |
| `apt install` fails on Ubuntu 26.04 with "Unable to locate package python3-docker" | `python3-docker` removed from `common_packages`; SDK is pip-installed | Expected. The pip fallback in `roles/common/tasks/main.yml` handles it. |
| Docker apt repo 404 (missing distro entry for 26.04) | Docker has not published a repo for 26.04's codename | `docker_apt_distro_codename` is already overridden to `noble` in `vars.yml`; the warn task confirms it is in effect. Remove the override once Docker adds 26.04. |
| `dig +short <PUBLIC_HOSTNAME>` returns nothing | DNS A record not configured | Configure the DNS record before relying on public application or SonarQube endpoints. |
| `ansible-vault view` fails with "Decryption failed" | Wrong vault password or file corrupted | Confirm `~/.vault-pass-qatu` is the same file used when encrypting. Re-create from password manager backup. |
| `ansible-playbook --syntax-check` fails with "the role 'X' was not found" in CI | World-writable CI directory causes Ansible to ignore `ansible.cfg` | Ensure `ANSIBLE_CONFIG` is set as a CI/CD variable |
| `qatu-lb` status is `(unhealthy)` | Load balancer health check failed | Inspect `docker logs qatu-lb` and confirm the `/health` endpoint responds locally. |
| Gateway returns 502 Bad Gateway | Gateway cannot reach the target host port (80, 5000, or 9000) | Verify `docker ps` and confirm the service is bound to its expected host port (`80`, `5000`, `9000`). |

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
├── inventory/                         # Lab W4 (frozen)
├── screenshots/                       # Lab W4 evidence
└── .docs/                             # (future)
```

---

## Lab W4 quickstart (legacy)

This section is preserved from Lab Week 4 and is not part of the
Week 5 deployment. It is referenced by the CI pipeline (which
still validates the three Lab W4 playbooks) and by the Lab W4 PDF
evidence in `screenshots/`.

> The original Lab W4 quickstart text is preserved verbatim
> below for traceability. Do not edit.

## Activity 1 

Docker must already be running. Postgres is published on host port **55432**. SonarQube is at <http://localhost:9000> (`admin` / `admin` on the first login).

```bash
python3 -m pip install --user 'ansible>=9,<11'
export PATH="$HOME/.local/bin:$PATH"
ansible-galaxy collection install -r requirements.yml

sudo sysctl -w vm.max_map_count=262144

ansible-playbook playbooks/postgres-sonarqube.yml
docker exec -it sonar-postgres psql -U sonar -d sonar -c '\l'
```

Run the playbook a second time to confirm it does not recreate the database.

---

## References

- ADR-025: Cloud Deployment with Ansible
- ADR-026: Environment Variable Management
- ADR-027: Deployment Architecture
- ADR-028: Quality Gates and Release Versioning
- ADR-029: Ansible Deployment Strategy
- SP-24 through SP-28 (team wiki)
- Ticket #12 (devops/tracking repository)
