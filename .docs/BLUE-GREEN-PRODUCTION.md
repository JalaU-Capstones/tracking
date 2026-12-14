---
# Production API Green-to-Blue Deployment

## Architecture and port ownership

Production is anchored by the external L4 gateway/DNS route:

- `qatu-api-blue` is the canonical production API container.
- `qatu-api-blue` always owns host port `5000` and publishes `5000:3000`.
- `qatu-api-green` is the temporary staging/cutover candidate on `5001:3000`.
- `qatu-lb` publishes `80:80` and routes `/v1/` to the active API container.
- `qatu-api-blue` and `qatu-api-green` attach to `qatu-net` and `qatu-backend`.
- RabbitMQ is internal-only on `qatu-backend`.
- SonarQube is disabled and must not exist in production.

Blue is permanent on port `5000` because the public `api.<hostname>` gateway is
configured to route to VM port `5000`. Green is not an alternate public port;
it is a validated staging slot that lets the operator switch the LB once before
Blue is recreated and switch it back after Blue is healthy.

## Five-stage transition

```mermaid
sequenceDiagram
    actor Operator
    participant Green as qatu-api-green:5001
    participant LB as qatu-lb:80
    participant Blue as qatu-api-blue:5000
    participant State as Blue/Green state

    Operator->>Green: Pull LTS-X.Y.Z and start Green
    Green->>Green: Verify running, healthy, and /health
    Operator->>Green: Seed roles and categories if enabled
    Operator->>LB: nginx -t, reload upstream to Green
    LB->>Green: /health and /v1 traffic
    Operator->>Blue: Stop old Blue and free port 5000
    Operator->>Blue: Start exact LTS-X.Y.Z image on 5000:3000
    Blue->>Blue: Verify running, healthy, and /health
    Operator->>LB: nginx -t, reload upstream to Blue
    LB->>Blue: Final /health and /v1 traffic
    Operator->>Green: Remove temporary Green container
    Operator->>State: Atomically record blue and release metadata
```

## Stage details

1. **Stage Green :5001**
   - Pull the exact target `LTS-X.Y.Z` image.
   - Start `qatu-api-green` with host port `5001:3000`.
   - Keep Blue on `5000:3000` and leave existing traffic on Blue.
2. **Health and seed gate**
   - Require Docker state `running healthy`.
   - Execute `GET http://127.0.0.1:3000/health` inside Green.
   - When enabled, execute `20261010000023-seed-roles.js` and
     `20261010000024-seed-categories.js`.
3. **LB cutover to Green**
   - Set the Nginx upstream to `qatu-api-green:3000`.
   - Run `nginx -t`, reload `qatu-lb`, and verify LB `/health`.
4. **Recreate Blue :5000**
   - Stop and remove old `qatu-api-blue` to free port `5000`.
   - Start the exact validated image as `qatu-api-blue` on `5000:3000`.
   - Require `running healthy` and an in-container `/health` success.
5. **LB cutover to Blue and state commit**
   - Set the Nginx upstream to `qatu-api-blue:3000`.
   - Run `nginx -t`, reload LB, and verify Blue by host and LB health.
   - Remove Green staging container and atomically set `active-slot=blue`,
     `active-release.json`, `previous-slot`, and `previous-release.json`.

The cold-start case deploys Blue directly on `5000:3000` when no active slot
exists, then sets the final active slot to Blue. Both cold start and upgrade
must end with Blue listening on port `5000`.

The shared client behavior uses `qatu-client-blue` and `qatu-client-green`.
On a fresh deployment, `qatu-client-blue` is established first and `qatu-lb`
is pointed to it, preventing a `502 Bad Gateway` while a cold-start global
`deploy.yml` run is creating application containers. On upgrades, the inactive
client slot is validated with `/healthz` and `/config.js` before LB cutover.

## Dynamic LTS image resolution

Manual Ansible runs query GHCR
`https://ghcr.io/v2/jalau-capstones/qatu-api/tags/list?n=1000`, select all
`^LTS-[0-9]+\.[0-9]+\.[0-9]+$` tags, and sort them with semantic version
ordering. The highest tag becomes
`ghcr.io/jalau-capstones/qatu-api:LTS-X.Y.Z`.

An explicit `API_IMAGE` or `API_IMAGE_VERSION` in the environment overrides
resolution. Both must match one approved `LTS-X.Y.Z` tag. `latest`,
`DEV-X.Y.Z`, `vX.Y.Z`, missing tags, and mismatched image/version pairs fail
preflight.

GitHub Actions and GitLab CD accept unset `PROD_API_IMAGE` and
`PROD_API_IMAGE_VERSION`. `api/scripts/deploy-prod-api.sh` resolves the latest
GHCR LTS tag after the upstream `promote` job, writes that exact image into
the cloned tracking `.env`, and runs `deploy-prod-api.yml`.

## Retained state

The directory is `/opt/qatu/api/blue-green-state`:

| File | Meaning |
| --- | --- |
| `active-slot` | Always `blue` after a completed production transition |
| `active-release.json` | Exact image, `LTS-X.Y.Z`, slot, container, and SHA |
| `previous-slot` | Prior known-good slot, normally `blue` |
| `previous-release.json` | Previous exact image used for rollback |
| `candidate-release.json` | Candidate metadata from the validated staging run |
| `rollback-audit.log` | Append-only JSON Lines audit of automated and manual rollbacks |

## Post-deploy smoke suite

`scripts/prod-smoke-test.sh` is read-only and runs from
`playbooks/deploy-prod-api.yml` after the final LB switch. It checks:

- API: `/health` 200, `/v1/products?page=1&limit=1` 200, `/v1/categories`
  200, and unauthenticated `/v1/cart` 401.
- Frontend: `/` 200 and `/healthz` 200.
- `/config.js`: 200, `Cache-Control` contains `no-store`, `window.APP_CONFIG`
  is valid JSON with `VITE_API_BASE_URL`, `VITE_SUPABASE_URL`, and
  `VITE_SUPABASE_ANON_KEY`, and the body contains no `SERVICE_ROLE`,
  `JWT_SECRET`, `DATABASE_URL`, or `CHANGEME`.
- `RUN_SEEDS=false` in the active API container (and optionally in
  `ENV_FILE_PATH` or over SSH).

Retries and timeouts are configurable with `SMOKE_RETRIES`,
`SMOKE_RETRY_DELAY`, and `SMOKE_TIMEOUT`.

## Decision points: automatic vs. manual rollback

| Situation | Action |
| --- | --- |
| Smoke suite or `RUN_SEEDS` guard fails in `deploy-prod-api.yml` | Automatic rollback to the retained prior LTS release |
| `previous-slot` or `previous-release.json` missing/invalid | Playbook fails without switching; investigate and use protected manual rollback or redeploy a known-good LTS |
| Smoke passes but a functional regression is confirmed | Protected manual rollback |
| Database migration is incompatible with the prior image | Escalate to the database owner; do not improvise a data rollback |

Automatic rollback only runs inside the deploy playbook, only with complete
retained state, and always ends the job with a failure.

## Verification

```bash
docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
docker inspect qatu-api-blue --format '{{.State.Status}} {{.State.Health.Status}}'
docker inspect qatu-api-green --format '{{.State.Status}} {{.State.Health.Status}}'
curl -fsS http://127.0.0.1:5000/health
curl -fsS http://127.0.0.1:80/health
curl -fsS https://api.example/health
docker exec qatu-lb nginx -t
docker exec qatu-lb nginx -T | sed -n '/location \/v1\//,+12p'
cat /opt/qatu/api/blue-green-state/active-slot
cat /opt/qatu/api/blue-green-state/active-release.json
cat /opt/qatu/api/blue-green-state/previous-slot
cat /opt/qatu/api/blue-green-state/previous-release.json
docker network inspect qatu-net
docker network inspect qatu-backend
docker network inspect qatu-edge
```

Port 5001 must be absent after successful promotion except during a staging
window. Port 5000 must remain mapped to `qatu-api-blue`.

## Rollback

### Automatic rollback on failed smoke validation

If the smoke suite or the `RUN_SEEDS=false` guard fails, the `rescue:` block
in `playbooks/deploy-prod-api.yml` verifies `previous-slot` and
`previous-release.json`, restores the previous LTS image with
`qatu_api_rollback: true`, switches `qatu-lb` back, verifies `/health`, writes
`trigger=automated-smoke-failure` to `rollback-audit.log`, and fails the job.

### Protected manual rollback (CLI)

```bash
export ROLLBACK_AUTHORIZED=true
export ROLLBACK_OPERATOR='jdoe'
export ROLLBACK_REASON='incident INC-123: elevated 5xx after release'
# optional explicit target; empty uses previous-release.json
export TARGET_LTS_VERSION='LTS-3.4.0'

bash -c 'source scripts/load-env.sh && ansible-playbook \
  -i inventories/prod/hosts.yml playbooks/deploy-prod-api-rollback.yml \
  --vault-password-file ~/.vault-pass-qatu'
```

`TARGET_LTS_VERSION` must match `^LTS-[0-9]+\.[0-9]+\.[0-9]+$`; `DEV-*`,
`v*`, and `latest` are refused.

### Protected manual rollback (CI)

GitLab: run the manual `rollback-prod` job on `main` with
`ROLLBACK_CONFIRM=ROLLBACK`, `ROLLBACK_OPERATOR`, and `ROLLBACK_REASON`.

GitHub: run the `Production Rollback` workflow with `confirm_rollback=ROLLBACK`,
`operator`, `reason`, and optional `target_lts_version`.

Both CI paths call `scripts/prod-rollback.sh`, which executes the same playbook
and audit logic as the CLI path.

Rollback reads `previous-release.json` (or the explicit target), stages that
exact previous image on Green port `5001:3000`, switches LB to Green after
validation, recreates Blue on `5000:3000` with the previous image, switches LB
back to Blue, and removes Green. Every successful manual rollback appends a
`trigger=manual-protected` entry with `operator`, `reason`, `from_version`,
`to_version`, and `slot` to `/opt/qatu/api/blue-green-state/rollback-audit.log`.
Database migrations are not reversed automatically; only application image
rollback is guaranteed.

## Failure recovery matrix

| Failure | Expected effect | Recovery |
| --- | --- | --- |
| Candidate pull fails | Blue remains live on 5000; no LB change | Fix registry credentials/tag and rerun |
| Green health gate fails | Green may remain unhealthy; Blue remains live | Inspect logs, repair image/config, rerun |
| Reference seed fails | Candidate is not promoted | Correct seed/database state and rerun |
| LB cutover to Green fails | Existing Blue routing remains preferred | Run `nginx -t`, fix config/network, rerun |
| Blue recreation fails | LB remains temporarily on Green | Inspect Blue compose/logs, repair, rerun |
| LB cutover back to Blue fails | Green may remain active; port 5000 Blue may exist | Manually/automatically reroute to validated Blue, remove Green |
| State write fails | Container and LB may be healthy but state incomplete | Inspect state files, rerun or restore known-good metadata |
| Registry tag disappears | Dynamic resolution may select another newest LTS | Pin an explicit approved release after verification |
| Rollback metadata missing | Rollback aborts before cutover | Restore state backups or deploy a known-good LTS explicitly |

## Operational commands

```bash
docker logs --tail 200 qatu-api-blue
docker logs --tail 200 qatu-api-green
docker logs --tail 200 qatu-lb
docker exec qatu-api-blue wget -q -O /dev/null http://127.0.0.1:3000/health
docker exec qatu-api-green wget -q -O /dev/null http://127.0.0.1:3000/health
docker exec qatu-lb wget -q -O /dev/null http://127.0.0.1:80/health
```

## Production client slots

The client does not publish a host port. `qatu-lb` proxies `location /` to one of two containers on the Docker network:

- `qatu-client-blue` and `qatu-client-green` both expose port `8080`.
- The inactive slot pulls `LTS-X.Y.Z` and must answer `/healthz` and `/config.js` (`Cache-Control: no-store`, public `window.APP_CONFIG` only) before Nginx is reloaded.
- A failed check stops the play before `nginx -s reload`. The live slot keeps the traffic.
- After a successful reload the previous container stays up. State is stored in `/opt/qatu/client/blue-green-state/` (`active-slot`, `previous-slot`, `active-release.json`, `previous-release.json`).
- `playbooks/deploy-prod-client.yml` does the switch. `playbooks/deploy-prod-client-rollback.yml` starts the retained image on the previous slot and points `qatu-lb` back at it.
- Until the first successful switch, `qatu-lb` keeps using the single `qatu-client` container. API deploys do not change the client upstream.

```bash
docker exec qatu-client-blue wget -q -O /dev/null http://127.0.0.1:8080/healthz
docker exec qatu-client-green wget -S -O /dev/null http://127.0.0.1:8080/config.js
```
