---
# Production API Blue/Green Deployment

## Architecture

The production API is isolated in Blue and Green Docker containers:

- Blue container: `qatu-api-blue`, candidate host port `5001`
- Green container: `qatu-api-green`, candidate host port `5002`
- API container port: `3000`
- Reverse proxy: `qatu-lb`
- Networks:
  - `qatu-edge`: public/LB traffic between `qatu-lb` and application containers
  - `qatu-net`: API/client cross-service traffic
  - `qatu-backend`: API to RabbitMQ dependencies
- RabbitMQ: `qatu-rabbitmq`
- Client: `qatu-client`

Only the LB, API, and API state change during an API-only production release.
The targeted `deploy-prod-api.yml` play does not recreate the client or
RabbitMQ. Full `deploy.yml` remains the complete-stack operation and may
restart every role. Development intentionally uses recreate mode:
`qatu_api_blue_green_enabled` is false and `api_container_name` remains
`qatu-api`; the reverse proxy routes that container without reading any
Blue/Green state files.

## State and naming

The default state directory is `/opt/qatu/api/blue-green-state` and is
configured by `qatu_api_state_dir`:

- `active-slot`: currently routed slot (`blue` or `green`)
- `previous-slot`: most recent known-good slot for rollback
- `active-release.json`: image, version, container, slot, and deployment SHA
  for the currently routed release
- `previous-release.json`: retained metadata for rollback
- `candidate-release.json`: metadata written after the candidate is ready
- `DEPLOYMENT_SHA`: audit SHA written or exported by candidate metadata

Release metadata uses exact image pins such as
`ghcr.io/jalau-capstones/qatu-api:LTS-3.3.0`. `api_image_version` must match
`LTS-X.Y.Z`, and the image tag must match the version. Digests are accepted
only as `repo:LTS-X.Y.Z@sha256:<64 hex>` and the tag is still required to
match the version. `latest`, `DEV-X.Y.Z`, `vX.Y.Z`, untagged references, and
mismatched tags are refused.

State files must be durable across containers and play runs. Back up the
directory together with application configuration and vault secrets.

## Complete deployment lifecycle

Run the API-only production play:

```bash
bash -c 'source scripts/load-env.sh && ansible-playbook \
  -i inventories/prod/hosts.yml playbooks/deploy.yml \
  --vault-password-file ~/.vault-pass-qatu'
```

1. **Preflight and pin validation:** CI validates the image and version.
   The play also refuses a missing/malformed LTS pin, a mismatched tag/version,
   an invalid digest, and an image without an explicit tag.
2. **Read retained state:** `active-slot` selects the currently routed slot.
   An absent or malformed slot defaults safely to `none`; first deployment
   therefore targets `blue`.
3. **Select the inactive candidate:** Blue becomes Green's candidate; Green
   becomes Blue's candidate. The active container continues to serve traffic.
4. **Render and start candidate:** the candidate compose directory and
   runtime environment are rendered, the exact pinned image is pulled, and
   `qatu-api-blue` or `qatu-api-green` is recreated.
5. **Candidate readiness gate:** Docker must report `running healthy`, then
   Ansible executes `/health` inside the candidate container. Retries and
   delays come from `qatu_api_health_retries` and `qatu_api_health_delay`.
6. **Reference data seeding:** only when `seed_reference_data` is true,
   roles and categories seeds run in the candidate. The process deliberately
   does not seed administrators, sample products, or seeded profiles.
7. **Candidate metadata:** `candidate-release.json` records slot, container,
   exact image, LTS version, and deployment SHA. No LB routing or active state
   is changed yet.
8. **LB switch preparation:** the reverse-proxy role renders the Nginx config
   for the candidate container, validates it with `nginx -t`, and reloads
   `qatu-lb`.
9. **Commit state only after a successful switch:** Ansible writes
   `previous-slot`, `previous-release.json`, `active-slot`, and
   `active-release.json`. `candidate-release.json` is copied to
   `active-release.json` only after the candidate check and LB reload succeed.

## Failure and no-switch guarantees

Candidate pull, container startup, health, readiness, or seeding failure exits
before the LB switch. The previous state files and routing remain unchanged.
An Nginx test or reload failure also leaves the previously active container
routing traffic. State is committed only after LB reload succeeds. A failed
deployment may leave an inactive candidate container stopped or unhealthy;
inspect it, repair configuration, and rerun instead of manually changing
`active-slot` unless an operator has verified the candidate.

## Verify

```bash
docker ps --format '{{.Names}}\t{{.Status}}'
cat /opt/qatu/api/blue-green-state/active-slot
cat /opt/qatu/api/blue-green-state/active-release.json
docker exec qatu-lb wget -q -O /dev/null http://127.0.0.1/health
docker exec qatu-lb wget -q -O /dev/null http://127.0.0.1/v1/categories
```

Direct candidate validation from the operator host:

```bash
docker exec qatu-api-blue wget -q -O /dev/null \
  http://127.0.0.1:3000/health
docker exec qatu-api-green wget -q -O /dev/null \
  http://127.0.0.1:3000/health
```

## Rollback

```bash
bash -c 'source scripts/load-env.sh && ansible-playbook \
  -i inventories/prod/hosts.yml playbooks/deploy-prod-api-rollback.yml \
  --vault-password-file ~/.vault-pass-qatu'
```

Rollback selects `previous-slot`, restores `previous-release.json` image fields,
validates the prior container, then rerenders and reloads `qatu-lb`. Database
migrations are not automatically reverted; release migrations must be backward
compatible or require a separately approved data rollback.

## Failure behavior

Candidate deployment and validation failures return non-zero before LB state
changes. The previous active container remains serving. An Nginx test failure
after candidate validation also prevents a reload and leaves the active slot
file unchanged unless Ansible reaches the state commit step. In all cases,
operators must inspect Ansible output and Docker logs before retrying.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| Candidate never becomes healthy | `docker logs qatu-api-blue` or `qatu-api-green`; migrations, database, and secrets |
| `/health` probe fails | Container network/DNS, port 3000, and entrypoint migration startup |
| LB reload fails | `docker exec qatu-lb nginx -t`; rendered Nginx config and network attachment |
| LB still routes old release | `active-slot` and `qatu-lb` logs; rerun the deploy after candidate validation |
| Rollback cannot select prior slot | Verify `previous-slot` and `previous-release.json` exist and are valid |

## Replicating in a new environment

1. Provision the bastion and target, create the `qatu` group/user, and enable
   Docker and SSH key access.
2. Copy the inventory pattern from `inventories/prod/`; set target and bastion
   values, public hostname, image/registry variables, ports, networks, and
   `qatu_api_state_dir`.
3. Encrypt environment secrets in `vault.yml` using
   `vault.yml.example` as the schema. Include database, JWT, Supabase, and
   RabbitMQ credentials.
4. Set `qatu_api_blue_green_enabled: true`,
   `require_lts_image: true`, and `seed_reference_data` to the approved policy.
   Use `qatu-api-blue`/`qatu-api-green` naming and ports 5001/5002 unless
   infrastructure explicitly requires a different convention.
5. Preserve `qatu-edge`, `qatu-net`, `qatu-backend`, `qatu-lb`,
   `qatu-rabbitmq`, and `qatu-client` names or update all compose and Nginx
   templates consistently.
6. Run inventory and playbook syntax checks, `yamllint`, `ansible-lint`,
   and `ci-mock.yml`. Deploy infrastructure and dependencies first, then
   the API targeted play.
7. Verify Docker health, `/health`, state files, Nginx syntax/reload, and
   public API/client endpoints. Promote only after the active slot has served
   a successful readiness and traffic check.

For development, set `qatu_api_blue_green_enabled: false` or omit it. Keep
the recreate API container name `qatu-api`, host port 5000, and do not create
or require the Blue/Green state directory. For a complete environment rebuild,
use `playbooks/deploy.yml`; for API-only releases, use
`deploy-dev-api.yml` or `deploy-prod-api.yml` to avoid recreating the client.
