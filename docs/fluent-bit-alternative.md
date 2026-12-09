# Alternative considered: Fluent Bit instead of the scripts

Decision: **scripts** (hardened shell + PowerShell). Fluent Bit would be a new software installation on every
host, which conflicts with the "no installation beyond the AWS CLI and a signing helper" requirement. This note
records what would change if the decision is revisited. Items marked *verify* were not tested.

## Where it fits
* Linux PostgreSQL/MongoDB: `tail` input (position DB, rotation handling) + `s3` output (gzip, batching by
  `total_file_size` / `upload_timeout`, `s3_key_format`, local buffer in `store_dir`). Replaces most of
  `db-logs-to-s3.sh`.
* Windows/SQL Server: Fluent Bit cannot read `.sqlaudit`. A PowerShell exporter is still required to turn audit
  files into JSON lines (the current script minus the S3 upload), or the audit must go to the Windows
  Application log and be read with the `winevtlog` input (less detail). So Task 5 shrinks, it does not disappear.

## What changes
| Area | Change |
|---|---|
| Credentials | *verify* whether the S3 output honours `credential_process`; if not, a timer/scheduled task must refresh a credentials file from `aws_signing_helper` every ~30 min on every host (a new failure mode) |
| Delivery | at-least-once only: keys cannot encode a byte range (`$UUID`/`$INDEX`), so a crash can duplicate data, whereas the script's deterministic keys overwrite |
| Object Lock | *verify* an option to send `Content-MD5`/checksum (`send_content_md5` or similar) for the locked bucket |
| Heartbeat | a `dummy` input routed to the heartbeat bucket replaces the script's heartbeat |
| Rollout | MSI/package per host, version pinning, upgrades, a deployment tool (Ansible/SCCM/GPO), agent security review |
| Tests | config linting (`fluent-bit --dry-run`) and an S3 mock integration test replace the bats suite |
| Plan tasks | Task 4: config + systemd unit + credential refresh; Task 5: exporter without upload; Task 6: heartbeats from the agent; Task 8: agent rollout |

## When to revisit
More than ~100 hosts, many log formats to parse/enrich, or a need for backpressure/buffering features
that the scripts do not have.
