# Phase 1 — Endpoint & Secret Leakage Audit

_Generated: 2026-12-02T15:44:38Z_
_Scanner: git grep (read-only)_

## Summary
- 20 findings across 8 files
- High: 0 / Medium: 2 / Low: 18
- Raw matching-line counts: internal IPv4 0; all IPv4 0; institutional domains 0; hyphenated live subdomains 0; placeholder markers 17; PEM markers 2; long YAML base64-like blobs 0.
- No subdomain-pattern mismatch was found between the inventory defaults and README Verify section. Documented host ports match both environments.

## Findings

| # | Severity | File | Line | Category | Redacted snippet |
|---|----------|------|------|----------|------------------|
| 1 | LOW | inventory/hosts.ini | 8 | Placeholder marker | `[placeholder text redacted]` |
| 2 | LOW | roles/docker/tasks/main.yml | 102 | Placeholder marker | `[placeholder text redacted]` |
| 3 | LOW | roles/docker/tasks/main.yml | 103 | Placeholder marker | `[placeholder text redacted]` |
| 4 | LOW | roles/qatu-api/tasks/main.yml | 26 | Placeholder marker | `[placeholder text redacted]` |
| 5 | LOW | roles/qatu-api/tasks/main.yml | 27 | Placeholder marker | `[placeholder text redacted]` |
| 6 | LOW | roles/qatu-api/tasks/main.yml | 30 | Placeholder marker | `[placeholder text redacted]` |
| 7 | LOW | roles/qatu-api/tasks/main.yml | 31 | Placeholder marker | `[placeholder text redacted]` |
| 8 | LOW | roles/qatu-api/tasks/main.yml | 34 | Placeholder marker | `[placeholder text redacted]` |
| 9 | LOW | roles/qatu-api/tasks/main.yml | 35 | Placeholder marker | `[placeholder text redacted]` |
| 10 | LOW | roles/qatu-api/tasks/main.yml | 38 | Placeholder marker | `[placeholder text redacted]` |
| 11 | LOW | roles/qatu-api/tasks/main.yml | 39 | Placeholder marker | `[placeholder text redacted]` |
| 12 | LOW | roles/qatu-api/tasks/main.yml | 42 | Placeholder marker | `[placeholder text redacted]` |
| 13 | LOW | roles/qatu-api/tasks/main.yml | 43 | Placeholder marker | `[placeholder text redacted]` |
| 14 | LOW | roles/qatu-api/tasks/main.yml | 47 | Placeholder marker | `[placeholder text redacted]` |
| 15 | LOW | roles/qatu-api/tasks/main.yml | 48 | Placeholder marker | `[placeholder text redacted]` |
| 16 | LOW | roles/qatu-rabbitmq/tasks/main.yml | 22 | Placeholder marker | `[placeholder text redacted]` |
| 17 | LOW | roles/sonarqube/tasks/main.yml | 24 | Placeholder marker | `[placeholder text redacted]` |
| 18 | LOW | README.md | 33, 91–92 | PEM marker text | `[documentation markers only; no key body detected]` |

## Variable-override gaps

| Variable | File | Override present? | Recommendation |
|----------|------|------------------|----------------|
| sonarqube_host_url | inventories/dev/group_vars/all/vars.yml:33 | No | Add an environment lookup with a safe default, following sibling URL variables. |
| sonarqube_host_url | inventories/prod/group_vars/all/vars.yml:33 | No | Add an environment lookup with a safe default, following sibling URL variables. |

## Port-binding conflicts

| Container | Host port | Source | Conflict with |
|-----------|-----------|--------|---------------|
| dev reverse-proxy | 80 | inventories/dev/group_vars/all/vars.yml:52; roles/reverse-proxy/templates/docker-compose.yml.j2:14 | None |
| dev qatu-api | 5000 | inventories/dev/group_vars/all/vars.yml:55; roles/qatu-api/templates/docker-compose.yml.j2:16 | None |
| dev sonarqube | 9000 | inventories/dev/group_vars/all/vars.yml:30; roles/sonarqube/templates/docker-compose.yml.j2:35 | None |
| prod reverse-proxy | 80 | inventories/prod/group_vars/all/vars.yml:52; roles/reverse-proxy/templates/docker-compose.yml.j2:14 | None |
| prod qatu-api | 5000 | inventories/prod/group_vars/all/vars.yml:55; roles/qatu-api/templates/docker-compose.yml.j2:16 | None |
| prod sonarqube | 9000 | inventories/prod/group_vars/all/vars.yml:30; roles/sonarqube/templates/docker-compose.yml.j2:35 | None |

## Scrub verification (must return 0 hits after Step 1.2)
- [x] `git grep -nE '\b10\.[0-9]+\.[0-9]+\.[0-9]+\b'` → 0
- [x] `git grep -niE 'jala\.edu'` → 0
- [x] `git grep -nE 'sonar-[a-z0-9-]+\.'` → 0
