---
# Ansible helper scripts

`check-commit-msg.sh` rejects a commit message that contains an
AI co-author trailer for Copilot, Cursor, Claude, or ChatGPT.
The CI lint job runs it. Locally, point Git at the repo hooks:

```bash
git config core.hooksPath .githooks
```

## Blue/Green operator procedure

Production deployment is implemented by `roles/qatu-api` and
`roles/reverse-proxy`. See `.docs/BLUE-GREEN-PRODUCTION.md`.

The inactive slot is deployed and validated before `qatu-lb` changes. Rollback
uses `playbooks/deploy-prod-api-rollback.yml` and the retained prior slot/release
metadata.

## Port and environment summary

Development:

| Service | Host mapping | Networks |
| --- | --- | --- |
| `qatu-sonarqube` | `9000:9000` | `qatu-edge`, `qatu-sonarqube-net` |
| `qatu-sonarqube-db` | Internal PostgreSQL `5432` only | `qatu-sonarqube-net` |
| `qatu-client` | Expose `8080`, no host publication | `qatu-edge`, `qatu-net` |
| `qatu-api` | `5000:3000` | `qatu-net`, `qatu-backend` |
| `qatu-rabbitmq` | Expose `5672,15672`, no host publication | `qatu-backend` |
| `qatu-lb` | `80:80` | `qatu-edge`, `qatu-net` |

Production:

| Service | Host mapping | Networks |
| --- | --- | --- |
| `qatu-client` | Expose `8080`, no host publication | `qatu-edge`, `qatu-net` |
| `qatu-api-blue` | `5000:3000` canonical active slot | `qatu-net`, `qatu-backend` |
| `qatu-api-green` | `5001:3000` temporary staging slot | `qatu-net`, `qatu-backend` |
| `qatu-rabbitmq` | Expose `5672,15672`, no host publication | `qatu-backend` |
| `qatu-lb` | `80:80` | `qatu-edge`, `qatu-net` |

Copy the correct environment file before every Ansible run:

```bash
cp ../dev.env .env
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/dev/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu'

cp ../prod.env .env
bash -c 'source scripts/load-env.sh && ansible-playbook -i inventories/prod/hosts.yml playbooks/deploy.yml --vault-password-file ~/.vault-pass-qatu'
```
