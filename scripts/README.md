---
# Ansible helper scripts

`check-commit-msg.sh` rejects a commit message that contains an
AI co-author trailer for Copilot, Cursor, Claude, or ChatGPT.
The CI lint job runs it. Locally, point Git at the repo hooks:

```bash
git config core.hooksPath .githooks
```
