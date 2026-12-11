---
# Production API Blue/Green Deployment

## State and naming

- Blue container: `qatu-api-blue`
- Green container: `qatu-api-green`
- State: `/opt/qatu/api/blue-green-state`
- Active slot: `active-slot`
- Previous slot: `previous-slot`
- Active/previous/candidate release: `active-release.json`, `previous-release.json`,
  `candidate-release.json`

The state directory retains the exact `LTS-X.Y.Z` image and image version. It
must be preserved across playbook runs and backups.

## Deploy

```bash
bash -c 'source scripts/load-env.sh && ansible-playbook \
  -i inventories/prod/hosts.yml playbooks/deploy.yml \
  --vault-password-file ~/.vault-pass-qatu'
```

The role:

1. Reads `active-slot`; defaults to `blue` on first deployment.
2. Pulls the exact production pin to the opposite slot.
3. Starts the candidate and waits for Docker `running healthy`.
4. Executes `GET /health` inside the candidate container with retries.
5. Leaves `qatu-lb` and active state unchanged if any check fails.
6. Writes prior and candidate metadata, records the candidate active, renders
   `qatu-lb` for the candidate container, tests `nginx -t`, and reloads Nginx.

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
