# Centralized DB audit logs to S3 (Phase 1: on-prem)

SecOps needs the audit logs of on-prem SQL Server (Always On), PostgreSQL and MongoDB in one central,
locked S3 bucket within 5 minutes, queryable in Athena. This repository holds the shippers, the AWS
infrastructure (Terraform) and the runbook. Design diagram: `docs/design/Centralized DB audit logging to S3.png`.

```
SQL Server .sqlaudit --> Export-SqlAuditToS3.ps1 (SQL Agent, 1 min) --\
PostgreSQL pgaudit   --> db-logs-to-s3.sh (systemd timer, 1 min)     ---> S3 audit bucket (KMS, Object Lock 365 d, Glacier 90 d)
MongoDB audit log    --> db-logs-to-s3.sh                           /        |-> Glue + Athena (one table per engine)
        credentials: IAM Roles Anywhere (no access keys)                     |-> heartbeat bucket -> Lambda -> SNS alerts
```

## Layout

| Path | What |
|---|---|
| `linux/` | hardened shell shipper, config example, systemd units, installer, bats tests |
| `windows/` | hardened PowerShell exporter, config example, T-SQL (audit setup, login, SQL Agent job), Pester tests |
| `infra/modules/` | `audit_bucket`, `roles_anywhere`, `monitoring` (heartbeat check + tamper alerts), `athena` |
| `infra/stack/`, `infra/envs/` | root module and `sandbox` / `prod` variable files |
| `infra/scripts/` | openssl PKI scripts, permission check `verify-pipeline.sh` |
| `docs/` | per-component docs, `runbook.md`, `roles-anywhere.md`, Fluent Bit alternative |
| `sample_logs/` | examples of the *general* mongod and SQL Server error logs (not audit data) |

## Start here

1. `docs/runbook.md` - environments, pilot checklist, production cut-over, operations.
2. `docs/roles-anywhere.md` - CA, host certificates, `aws_config`.
3. `docs/linux-shipper.md`, `docs/sqlserver-exporter.md` - install and behaviour.
4. `docs/manual-deployment.md` - one-node manual deployment checklists; `docs/new-account-todo.md` - when a new account runs the script.

## Development

```bash
make test        # shellcheck, bats, Pester, Lambda unit tests, terraform fmt + validate
```

Needs: shellcheck, bats-core, PowerShell 7 with Pester >= 5.5, Python 3, Terraform >= 1.5.

## Important decisions

* **Object Lock COMPLIANCE is irreversible.** Use the sandbox environment (GOVERNANCE, 1 day) until the pilot
  has proven layout and content; create prod last.
* **Heartbeats live in a separate, non-locked bucket**, not under `heartbeat/*` in the locked bucket as the
  first design said: they are overwritten every minute and a locked bucket would keep a locked version of each
  for 365 days.
* **Raw only.** Keys are `onprem/<engine>/<host>/<YYYY>/<MM>/<dd>/<HH>/...`; Athena uses partition projection
  (`host` must appear in the WHERE clause together with `dt`).
* **No audit data without enabling auditing at the source** (pgaudit, Percona/Enterprise MongoDB audit,
  SQL Server Audit). The files in `sample_logs/` are not audit logs.
