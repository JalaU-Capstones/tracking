# Qatu Marketplace — DevOps Tracking

Release engineering, CI/CD, and infrastructure-as-code for the
api and client repositories. Ansible playbooks deploy both
applications, SonarQube, and a shared reverse proxy to the
target server.

## Contents

- [Prerequisites](#prerequisites)
- [Bastion access and operator workstation setup](#bastion-access-and-operator-workstation-setup)
- [Vault setup (first time only)](#vault-setup-first-time-only)
- [Pre-deployment verification checklist](#pre-deployment-verification-checklist)
- [Deploy](#deploy)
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
  (`-----BEGIN OPENSSH PRIVATE KEY----- ... -----END OPENSSH
  PRIVATE KEY-----`)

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
environment-specific encrypted Ansible Vault file:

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

Run the development deployment with:

```bash
source scripts/load-env.sh
ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml \
  --ask-vault-pass
```

---

## Bastion access and operator workstation setup

All SSH traffic to the dev server goes through the bastion
at `<BASTION_HOST>` (set in `inventories/<env>/group_vars/all/vars.yml`).
The dev server is at `<TARGET_HOST_IP>` on the internal network.

### Place the PEM keys

You need two private keys in PEM format
(each begins with `-----BEGIN OPENSSH PRIVATE KEY-----` and ends
with `-----END OPENSSH PRIVATE KEY-----`). Save each key verbatim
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
as CI/CD secrets (future CI path, not part of Phase 1
or Phase 2).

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
password, SonarQube DB password, registry credentials)
live in an encrypted `ansible-vault` file at
`inventories/dev/group_vars/all/vault.yml`.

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

```bash
cp inventories/dev/group_vars/all/vault.yml.example \
   inventories/dev/group_vars/all/vault.yml
# Edit and fill in every REPLACE value
${EDITOR:-vi} inventories/dev/group_vars/all/vault.yml

ansible-vault encrypt \
  inventories/dev/group_vars/all/vault.yml \
  --vault-password-file ~/.vault-pass-qatu
```

The file now starts with `$ANSIBLE_VAULT;1.1;AES256` — it is safe
to commit (but you should not need to; keep it local).

### Edit later

```bash
ansible-vault edit \
  inventories/dev/group_vars/all/vault.yml \
  --vault-password-file ~/.vault-pass-qatu
```

### Registry credentials

Use a GHCR **Personal Access Token** (read:packages scope) or a GitHub
Actions token with package read permissions. Set:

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
the DNS A record has not been configured yet. Phase 1
still runs (all containers start) but SonarQube will not be
reachable from CI runners until DNS resolves.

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

Before Phase 1, this will time out (nginx not installed yet).
After Phase 1, `http://<TARGET_HOST_IP>` should return an HTTP response
from `qatu-lb` on port 80 (TLS termination is handled externally by
the gateway). If it still times out after Phase 1, the
firewall may be blocking inbound port 80.

### 7. Registry token (Phase 2 only)

```bash
echo "$vault_registry_token" | \
  docker login ghcr.io \
    --username "$vault_registry_username" \
    --password-stdin
```

Run from your workstation (not the server). Expected:
`Login Succeeded`. If it fails, the token is expired or lacks
`read:packages` scope — regenerate it in GitHub.

### 8. Vault readable

```bash
ansible-vault view \
  inventories/dev/group_vars/all/vault.yml \
  --vault-password-file ~/.vault-pass-qatu | head -3
```

Expected: the first three lines of the decrypted vault. If
this fails, the vault password is wrong or the file is not
encrypted (`$ANSIBLE_VAULT;1.1;AES256` must be line 1).

### 9. Vault has no REPLACE placeholders

```bash
ansible-vault view \
  inventories/dev/group_vars/all/vault.yml \
  --vault-password-file ~/.vault-pass-qatu | grep -c REPLACE
```

Expected: `0`. If any `REPLACE` remains, edit the vault
(`ansible-vault edit ...`) and fill in real values before Phase 1.

Minimum required for Phase 1:

- `vault_sonarqube_db_password`

Full Phase 2 additionally needs:

- `vault_qatu_jwt_secret`
- `vault_database_url`
- `vault_supabase_url`, `vault_supabase_anon_key`,
  `vault_supabase_service_role_key`,
  `vault_supabase_storage_public_url`
- `vault_google_client_id`, `vault_google_client_secret`
- `vault_public_app_url` (optional, leave blank if unused)
- `vault_rabbitmq_default_user`, `vault_rabbitmq_default_pass`
- `vault_registry_username`, `vault_registry_token`

> **Note:** Before running Phase 2, ensure that all variables from `api/.env.example` and `client/.env.example` are fully populated in your `vault.yml`.

---

## Deploy

Deployment is split into two phases because the qatu-api and
qatu-client container images are not published until the
backend (v2.1.0) and frontend (v2.0.0) release tickets are
completed. SonarQube has no such dependency and MUST be
online first so that the release tag pipelines can pass the
"Qatu Way" quality gate.

### Phase 1 — Deploy SonarQube (run first, today)

```bash
export USER_KEY_PATH="$HOME/.ssh/qatu-target"
ansible-playbook \
  -i inventories/dev/hosts.yml \
  playbooks/deploy-sonarqube.yml \
  --vault-password-file ~/.vault-pass-qatu
```

Note: the `common` role removes `python3-docker` from apt and
installs the Python `docker` SDK via pip instead. On Ubuntu 24.04
and 26.04 pip uses `--break-system-packages`; on 22.04 it does
not. This makes the role work on all three Ubuntu LTS versions.

Runs four roles in order:

1. `common` — apt cache, base packages, `qatu` user/group,
   `/opt/qatu` tree.
2. `docker` — Docker Engine + Compose v2 via apt (never snap),
   private registry login (if vault keys are populated).
3. `reverse-proxy` — `qatu-edge` network, `qatu-lb` nginx on host
   port 80 (TLS termination handled by an external gateway).
4. `sonarqube` — SonarQube 10.7-community + dedicated
   Postgres on `qatu-sonarqube-net`, bound to host port 9000.

Subdomain-to-port mapping (L4 forwarding via gateway):

- `https://dev.<PUBLIC_HOSTNAME>` -> VM port 80 (`qatu-lb` -> `qatu-client:8080`)
- `https://devapi.<PUBLIC_HOSTNAME>` -> VM port 5000 (`qatu-api:3000`)
- `https://sonar.<PUBLIC_HOSTNAME>` -> VM port 9000 (`qatu-sonarqube:9000`)

All four roles use Docker Hub images only. No private
registry pull. Safe to run today.

### After Phase 1 — one-time SonarQube setup (operator)

Browse to `https://sonar.<PUBLIC_HOSTNAME>/` and complete:

1. Log in as `admin` / `admin`, rotate the password.
2. Create local projects `qatu-api` and `qatu-client`
   (Branch: main).
3. Create Quality Gate "Qatu Way" with the 7 conditions
   (list in the "Pre-provisioned operator actions" subsection
   below).
4. Set "Qatu Way" as the default gate.
5. Generate an analysis token for each project.
6. Store in each project's CI/CD variables:
   - `SONAR_HOST_URL=https://sonar.<PUBLIC_HOSTNAME>/`
   - `SONAR_TOKEN=<token>` (masked, protected)
7. Notify backend and frontend owners that SonarQube is ready.

### Phase 2 — Deploy the full application stack (after release tickets)

Prerequisite: `ghcr.io/jalau-capstones/qatu-api:latest` and
`ghcr.io/jalau-capstones/qatu-client:latest` must be published to GHCR.

> **Client CI requirement:** `VITE_API_BASE_URL` must be set in the Client CI/CD variables to `https://devapi.<PUBLIC_HOSTNAME>/v1` (or `https://api.<PUBLIC_HOSTNAME>/v1` for prod) so the static frontend build points to the correct API.

Verify:

```bash
docker manifest inspect \
  ghcr.io/jalau-capstones/qatu-api:latest \
  > /dev/null && echo "api OK"
docker manifest inspect \
  ghcr.io/jalau-capstones/qatu-client:latest \
  > /dev/null && echo "client OK"
```

Both must print OK. If not, wait for the release tickets to
complete their tag pipelines.

Then run the full playbook:

```bash
ansible-playbook \
  -i inventories/dev/hosts.yml \
  playbooks/deploy.yml \
  --vault-password-file ~/.vault-pass-qatu
```

Runs all 7 roles: `common`, `docker`, `reverse-proxy`,
`sonarqube`, `qatu-rabbitmq`, `qatu-api`, `qatu-client`.

Phase 2 is ADDITIVE: the first 4 roles will report
`changed=0` (they are idempotent). No rollback or teardown of
Phase 1 is needed.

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
fresh server, run Phase 1 first, then Phase 2.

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
terminates TLS and L4-forwards each subdomain to its VM host port:

- `https://dev.<PUBLIC_HOSTNAME>` -> VM port 80 (Client via `qatu-lb`)
- `https://devapi.<PUBLIC_HOSTNAME>` -> VM port 5000 (API)
- `https://sonar.<PUBLIC_HOSTNAME>` -> VM port 9000 (SonarQube)

```bash
# Client health (port 80)
curl -sI https://dev.<PUBLIC_HOSTNAME>/health | head -3

# Client SPA (port 80)
curl -sI https://dev.<PUBLIC_HOSTNAME>/ | head -3

# API health (port 5000)
curl -s https://devapi.<PUBLIC_HOSTNAME>/v1/health

# SonarQube system status (port 9000)
curl -s https://sonar.<PUBLIC_HOSTNAME>/api/system/status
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
| `docker manifest inspect` on api:latest returns `manifest unknown` | Phase 2 attempted before the backend release ticket completed | Wait for the image to be published to GHCR; verify with `docker manifest inspect ghcr.io/jalau-capstones/qatu-api:latest` |
| `docker manifest inspect` fails with `denied` | The user's Docker config was not updated | Run the docker role again (it copies `/root/.docker/config.json` to the user). |
| SonarQube `/api/system/status` returns DOWN | Postgres backend unreachable or still starting | `ssh qatu-dev "docker logs qatu-sonarqube-db --tail 50"` and `ssh qatu-dev "docker logs qatu-sonarqube --tail 50"` |
| Phase 1 reports `Unable to find image 'qatu-client' locally` | deploy-sonarqube.yml was run but somehow included qatu-client (operator error or wrong playbook) | Confirm the command used `playbooks/deploy-sonarqube.yml`, not `playbooks/deploy.yml` |
| Second Phase 1 run reports `changed > 0` for `docker` role | `docker_login` reauthorized (token changed) | Expected only when the vault token was rotated; otherwise inspect `docker config` on target |
| Direct SSH to bastion prints "This account is currently not available." | Bastion is jump-only (no login shell). Expected. | Use `ssh qatu-dev` instead; the ProxyJump in `~/.ssh/config` routes through the bastion automatically. |
| `apt install` fails on Ubuntu 26.04 with "Unable to locate package python3-docker" | `python3-docker` removed from `common_packages`; SDK is pip-installed | Expected. The pip fallback in `roles/common/tasks/main.yml` handles it. |
| Docker apt repo 404 (missing distro entry for 26.04) | Docker has not published a repo for 26.04's codename | `docker_apt_distro_codename` is already overridden to `noble` in `vars.yml`; the warn task confirms it is in effect. Remove the override once Docker adds 26.04. |
| `dig +short <PUBLIC_HOSTNAME>` returns nothing | DNS A record not configured | Configure the DNS record. Phase 1 still runs; SonarQube runners in Phase 2 will fail until DNS resolves. |
| `ansible-vault view` fails with "Decryption failed" | Wrong vault password or file corrupted | Confirm `~/.vault-pass-qatu` is the same file used when encrypting. Re-create from password manager backup. |
| `ansible-playbook --syntax-check` fails with "the role 'X' was not found" in CI | World-writable CI directory causes Ansible to ignore `ansible.cfg` | Ensure `ANSIBLE_CONFIG` is set as a CI/CD variable |
| `qatu-lb` status is `(unhealthy)` | Healthcheck hit `/` which proxied to missing `qatu-client` in Phase 1 | Fixed in Stage 7.10: healthcheck now hits `/health` (dedicated 200 endpoint). |
| Gateway returns 502 Bad Gateway | Gateway cannot reach the target host port (80, 5000, or 9000) | Verify `docker ps` and confirm the service is bound to its expected host port (`80`, `5000`, `9000`). |

---

## Repository layout

```text
.
├── .github/
│   └── workflows/
│       └── ci.yml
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
│   ├── deploy.yml                # Phase 2 (full stack)
│   ├── deploy-sonarqube.yml      # Phase 1 (SonarQube only)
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
