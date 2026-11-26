# Qatu Marketplace — DevOps Tracking

Release engineering, CI/CD, and infrastructure-as-code for the
api and client repositories. Ansible playbooks deploy both
applications, SonarQube, and a shared reverse proxy to the
university dev server.

## Contents

- [Prerequisites](#prerequisites)
- [Bastion access and operator workstation setup](#bastion-access-and-operator-workstation-setup)
- [Vault setup (first time only)](#vault-setup-first-time-only)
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
- glab authenticated as CodeWithBotinaOficial (`glab auth status`)
- The two SSH private keys from the university
  (bastion + target user), base64-decoded onto disk

Server:

- Ubuntu 22.04 or 24.04 LTS
- The provisioning user (`huancar`) has passwordless sudo
- Inbound TCP 80 and 443 open to the university network

---

## Bastion access and operator workstation setup

All SSH traffic to the dev server goes through the university
bastion at `devops.jala.edu`. The bastion user is `spanish-c`.
The dev server is `huancar@10.27.5.254` on the internal network.

### One-time key placement

The university provides two base64-encoded private keys as CI
variables:

- `BASTION_PRIVATE_KEY` — bastion hop key
- `USER_KEY` — target user key

Decode them onto your workstation (do NOT copy the base64
strings around; decode once):

```bash
mkdir -p ~/.ssh
echo "$BASTION_PRIVATE_KEY" | base64 -d > ~/.ssh/qatu-bastion
echo "$USER_KEY"            | base64 -d > ~/.ssh/qatu-target
chmod 600 ~/.ssh/qatu-bastion ~/.ssh/qatu-target
ssh-keyscan -H devops.jala.edu >> ~/.ssh/known_hosts
```

### SSH config for the bastion hop

Add to `~/.ssh/config` (create if missing):

```text
Host devops.jala.edu
    User spanish-c
    IdentityFile ~/.ssh/qatu-bastion
    IdentitiesOnly yes

Host qatu-dev
    HostName 10.27.5.254
    User huancar
    IdentityFile ~/.ssh/qatu-target
    ProxyJump devops.jala.edu
```

### Smoke test

Before running Ansible, verify the chain works:

```bash
ssh qatu-dev "hostname && whoami"
```

Expected output: the server hostname, then `huancar`. If this
fails, fix SSH before continuing — Ansible will fail at the same
place.

### Environment variable for Ansible

The inventory reads the target key path from `USER_KEY_PATH`:

```bash
export USER_KEY_PATH="$HOME/.ssh/qatu-target"
```

Add this to `~/.bashrc` (or `~/.zshrc`) if you run Ansible often.

---

## Vault setup (first time only)

Server secrets (Supabase keys, JWT secret, database URL, RabbitMQ
password, SonarQube DB password, registry credentials, TLS cert)
live in an encrypted `ansible-vault` file at
`inventories/dev/group_vars/all/vault.yml`.

The encrypted vault is **NOT committed to git** — each operator
maintains their own copy on their workstation. The repository
ships `vault.yml.example` as the template.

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

Use a GitLab **Deploy Token** (read_registry scope, project or
group level) over a Personal Access Token. Set:

- `vault_registry_username` — for a Deploy Token: `gitlab+deploy-token-<N>`
- `vault_registry_token` — the token value

---

## Deploy

From the repository root, with `USER_KEY_PATH` exported:

```bash
ansible-playbook \
  -i inventories/dev/hosts.yml \
  playbooks/deploy.yml \
  --vault-password-file ~/.vault-pass-qatu
```

Roles execute in order:

1. `common` — apt cache, base packages, `qatu` user/group,
   `/opt/qatu` tree
2. `docker` — Docker Engine + Compose v2 via apt (never snap),
   registry login
3. `reverse-proxy` — `qatu-edge` network, TLS certs, lb nginx on
   80/443
4. `sonarqube` — SonarQube + dedicated Postgres on
   `qatu-sonarqube-net`
5. `qatu-rabbitmq` — internal broker on `qatu-backend`
6. `qatu-api` — `/opt/qatu/.env` from vault, `qatu-net`, migrations
7. `qatu-client` — SPA on `qatu-edge` + `qatu-net`

### Deploy a single role (targeted)

```bash
ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml \
  --vault-password-file ~/.vault-pass-qatu --tags qatu-api
```

Tagged runs assume the network-owning roles have run at least once.
On a fresh server, run the full playbook.

### Pre-provisioned operator actions

After the first deploy, log into SonarQube to complete setup:

1. Browse to `https://codigorotosa.devops.jala.edu/sonar/`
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
   `SONAR_TOKEN` in the corresponding GitLab project's CI/CD
   variables (masked + protected)
8. Store `SONAR_HOST_URL=https://codigorotosa.devops.jala.edu/sonar/`
   in each project's CI/CD variables

The playbook's `uri` pre-flight at the top of the SonarQube role
will fail with operator instructions if the gate does not exist
yet — that is by design.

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

```bash
# HTTP -> HTTPS 301
curl -sI http://codigorotosa.devops.jala.edu | head -3
# Expect: HTTP/1.1 301 Moved Permanently, Location: https://...

# TLS handshake (university CA — no -k needed)
curl -sI https://codigorotosa.devops.jala.edu/ | head -3

# SonarQube system status
curl -s https://codigorotosa.devops.jala.edu/sonar/api/system/status

# API health
curl -s https://codigorotosa.devops.jala.edu/v1/health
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
api_image: "{{ registry_base }}/api:v2.0.0"   # was :latest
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
| `ssh: connect to host devops.jala.edu port 22: Connection timed out` | Bastion unreachable or key missing | Check `ssh -i ~/.ssh/qatu-bastion spanish-c@devops.jala.edu` |
| `Permission denied (publickey)` on `qatu-dev` | Wrong target key or env var unset | Confirm `USER_KEY_PATH` and `ssh-add -l` |
| `docker pull` fails with `denied` on registry.gitlab.com | Registry credentials missing or expired | Update `vault_registry_token` and re-run `--tags registry-login` |
| `lb` serves 502 on `/` immediately after deploy | `qatu-client` not yet started | Wait 30–60s; resolver picks up the new container |
| `lb` container does not start | TLS cert invalid | Inspect `docker logs qatu-lb`; verify certs at `/opt/qatu/certs/` |
| SonarQube status `DOWN` / container restarts | DB unreachable or `vm.max_map_count` too low | `sudo sysctl -w vm.max_map_count=262144` and check `docker logs qatu-sonarqube-db` |
| SonarQube pre-flight fails with "gate not found" | Manual provisioning not completed | Follow the "Pre-provisioned operator actions" section |
| `qatu-api` fails health check | Migrations still running or DB unreachable | `ssh qatu-dev "docker logs qatu-api --tail 100"` |
| Idempotency run reports `changed > 0` | Usually a template diff | Inspect the specific task's `changed` output; fix the template |

---

## Repository layout

```text
.
├── ansible.cfg
├── .ansible-lint
├── .gitignore
├── .gitlab-ci.yml
├── .yamllint
├── README.md
├── requirements.yml
├── inventories/
│   ├── dev/
│   │   ├── hosts.yml
│   │   └── group_vars/all/{vars.yml, vault.yml.example}
│   └── staging/                       # skeleton, out of scope
├── playbooks/
│   ├── deploy.yml                     # the 7-role orchestrator
│   ├── ci-mock.yml                    # Lab W4
│   ├── install-docker.yml             # Lab W4
│   └── postgres-sonarqube.yml         # Lab W4
├── roles/                             # 7 roles (see Deploy)
├── scripts/                           # operator helpers (empty for now)
├── inventory/                         # Lab W4 (frozen)
├── screenshots/                       # Lab W4 evidence
└── .docs/                             # (future)
```

---

## Lab W4 quickstart (legacy)

This section is preserved from Lab Week 4 and is not part of the
Week 5 deployment. It is referenced by `.gitlab-ci.yml` (which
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

- [ADR-025: Cloud Deployment with Ansible](https://gitlab.com/jala-university1/cohort-5/ES.CSSD-245.GA.T2.26.M2/SD/group-b/grupo-2/-/wikis/Architecture/ADR/ADR-025-Cloud-Deployment-With-Ansible)
- [ADR-026: Environment Variable Management](https://gitlab.com/jala-university1/cohort-5/ES.CSSD-245.GA.T2.26.M2/SD/group-b/grupo-2/-/wikis/Architecture/ADR/ADR-026-Environment-Variable-Management)
- [ADR-027: Deployment Architecture](https://gitlab.com/jala-university1/cohort-5/ES.CSSD-245.GA.T2.26.M2/SD/group-b/grupo-2/-/wikis/Architecture/ADR/ADR-027-Deployment-Architecture)
- [ADR-028: Quality Gates and Release Versioning](https://gitlab.com/jala-university1/cohort-5/ES.CSSD-245.GA.T2.26.M2/SD/group-b/grupo-2/-/wikis/Architecture/ADR/ADR-028-Quality-Gates-And-Release-Versioning)
- [ADR-029: Ansible Deployment Strategy](https://gitlab.com/jala-university1/cohort-5/ES.CSSD-245.GA.T2.26.M2/SD/group-b/grupo-2/-/wikis/Architecture/ADR/ADR-029-Ansible-Deployment-Strategy)
- [SP-24 through SP-28 (wiki)](https://gitlab.com/jala-university1/cohort-5/ES.CSSD-245.GA.T2.26.M2/SD/group-b/grupo-2/-/wikis/Methodology/Spikes-and-PoC)
- [Ticket #12 (devops/tracking)](https://gitlab.com/jala-university1/cohort-5/ES.CSSD-245.GA.T2.26.M2/SD/group-b/grupo-2/devops/tracking/-/work_items/12)
