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
