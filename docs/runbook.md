# Rollout, operations and runbook

## Environments and the Object Lock decision

| | sandbox | prod |
|---|---|---|
| Stack | `infra/envs/sandbox.tfvars` | `infra/envs/prod.tfvars` |
| Object Lock | GOVERNANCE, 1 day | **COMPLIANCE, 365 days (irreversible)** |
| Delete/retention deny | off (so it can be destroyed) | on, only `break_glass_role_arns` exempt |
| Purpose | Tasks 3-5 pilots, key layout and content checks | the real archive |

Terraform refuses `prod` unless the mode is COMPLIANCE with >= 365 days, and refuses COMPLIANCE for the sandbox.
**Do not create the production bucket until the sandbox pilot has proven the key layout, content and Athena tables:
every object written to prod is locked for a year, including mistakes.**

```bash
cd infra/stack
terraform init -backend-config="key=db-audit-logs/sandbox.tfstate" ...       # state per environment
terraform apply -var-file=../envs/sandbox.tfvars -var "ca_certificate_pem=$(cat ~/dbaudit-pki/ca/ca.crt)"
```

## Pilot (sandbox) checklist, one host per engine

1. Create the CA, apply the sandbox stack, issue a certificate for each pilot host (docs/roles-anywhere.md).
2. Run `infra/scripts/verify-pipeline.sh <audit-bucket> <heartbeat-bucket> <CN>` on each pilot host: all PASS.
3. Enable auditing at the source (pgaudit, Percona audit log, SQL Server Audit) and generate events:
   a failed login, a `CREATE`/`GRANT`, a few DML statements.
4. Install the shipper (Linux: `linux/install.sh`; Windows: docs/sqlserver-exporter.md) and watch the first runs.
5. Confirm in S3 (`onprem/<engine>/<host>/...`) and in Athena (workgroup `*-secops`, database `*_logs`):
   events arrive in **<= 5 minutes**; run the named queries (replace `REPLACE_HOST`).
6. Failure drills (per engine):
   * cut the network for 10 min, restore: no gap, no duplicate lines (`SELECT count(*), count(distinct ...)`);
   * kill the job/process mid-run: same result;
   * rotate the log while shipping: no loss;
   * stop the timer/job: the **silent host** alert arrives (<= ~20 min with defaults);
   * (SQL Server) let an audit file roll over with the job stopped: `GAP` alert.
7. Record the observed latency, object sizes and costs. Adjust `MIN_BYTES` / `BatchBytes` if needed.

## Production cut-over

1. Fill `prod.tfvars` (`expected_hosts`, `alert_emails`, `break_glass_role_arns`, `secops_principal_arns`).
   Keep `break_glass_role_arns` to one or two audited roles, or empty.
2. `terraform apply -var-file=../envs/prod.tfvars ...` (a second state). Confirm the SNS email subscriptions.
3. Per host: new certificate (same CA), new `aws_config`/`audit-export.psd1`/`db-logs-to-s3.conf` pointing at
   the prod bucket; start with one host and verify with `verify-pipeline.sh` **only the read-only checks**
   (it writes a tiny object under `onprem/verify/`, which prod would lock for 365 days; skip step 1 there).
4. Roll out host by host. After each: heartbeat visible, first objects visible, Athena query returns rows.
5. Remove the old cron job and the old script from the host.

Rollback: stop the timer/job (`systemctl disable --now db-logs-to-s3.timer` / disable the SQL Agent job).
Nothing on the host is destroyed; state files let the shipper continue where it stopped. Data already in S3
stays (it is locked by design).

## Daily operations

| Signal | Meaning | Action |
|---|---|---|
| SNS `SILENT <host>` | no heartbeat for > 15 min | host down? timer/job disabled? certificate expired? network/proxy? `journalctl -u db-logs-to-s3` / `export.log` |
| SNS `FAILING <host>` | uploads fail, no success for > 15 min | usually credentials or network; the backlog is safe locally and drains later |
| SNS `GAP <host>` | SQL audit file rolled over before it was read | data lost for that window: raise `MAX_ROLLOVER_FILES`, find why the job was stopped, tell SecOps the time window |
| SNS `STALE_BACKLOG` | pending bytes above threshold | volume spike or slow link |
| Tamper alerts (bucket/KMS/delete attempts) | someone touched the archive | treat as a security incident until explained |
| Linux log `WARN ... vanished` | rotated file disappeared with unshipped bytes | fix logrotate (`delaycompress`) |
| Roles Anywhere expiry event | certificate/CA close to expiry | reissue (docs/roles-anywhere.md) |

## Restore from Glacier (objects older than 90 days)

```bash
aws s3api restore-object --bucket <audit-bucket> --key <key> \
  --restore-request '{"Days":7,"GlacierJobParameters":{"Tier":"Standard"}}' --profile <secops>
aws s3api head-object --bucket <audit-bucket> --key <key> --profile <secops>     # Restore: ongoing-request="false" when done
```

For many objects use S3 Batch Operations with a manifest from Athena. Athena cannot query objects that are
still archived; restore first.

## Certificate rotation

See docs/roles-anywhere.md. Reissue per host, replace files, run the shipper once by hand, confirm a heartbeat.

## Phase 2 backlog (not part of this plan)

* **AWS RDS / Aurora PostgreSQL:** pgaudit via parameter group, log export to CloudWatch Logs, subscription
  filter to Kinesis Data Firehose (60 s buffer) in the Log Archive account (cross-account destination),
  Firehose output to the same bucket. CloudWatch subscription records are gzipped JSON envelopes: add a Firehose
  transform (Lambda) or a decode step so Athena sees one event per line.
* **MongoDB Atlas:** native log export to S3 (cross-account IAM role and KMS key policy permissions needed;
  verify the audit-log feature and tier requirements).
* **OCI:** the open decision is the *keyless* path. Options: (a) OCI Function/Connector Hub assuming an AWS role via
  OIDC federation, (b) land logs in OCI Object Storage and have an AWS-side job pull them with an assumed role,
  (c) run the Linux shipper on OCI hosts with Roles Anywhere (works for self-managed databases).
* Optional later: a normalization layer (OCSF/ECS-like Parquet) if SecOps needs one cross-engine schema.

## Fluent Bit alternative (documented, not chosen)

See docs/fluent-bit-alternative.md.
