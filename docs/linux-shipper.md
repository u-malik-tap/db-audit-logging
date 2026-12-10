# Linux shipper (PostgreSQL, MongoDB)

`linux/db-logs-to-s3.sh` replaces the original cron + `aws s3 cp` script. It runs once a minute from a
systemd timer as the unprivileged user `dblogs`, uploads new complete lines of each configured log file
and exits. Copy-only install: bash, coreutils, gzip and AWS CLI v2 are all it needs.

## What it fixes compared with the first version

| Problem in the original | Behaviour now |
|---|---|
| Hour partition computed at upload time, so a retry across an hour boundary created a second object | Key, byte range and generation are written to the state file **before** the upload; a retry uses the identical key |
| One tiny object per minute per file | Ship at >= `MIN_BYTES` (1 MB) or when the oldest pending byte is >= `MAX_AGE_SEC` (240 s); rotated files are always flushed |
| Silent loss: 180-minute window, compressed/moved rotated files, truncation | No cutoff for tracked files; every loss path logs `WARN` (vanished file with unshipped bytes, truncation, inode reuse, oversized line, too-old new file) |
| Weak fingerprint for empty/tiny files | Empty files are not tracked until they have content; fingerprint is the hash of the first <= 256 bytes |
| No monitoring | Heartbeat object `heartbeat/<host>.json` each run (see below) |
| No checksum | `s3api put-object --checksum-algorithm SHA256` (also satisfies the Object Lock requirement for `Content-MD5` or a checksum header) |
| Runs as root from cron | Dedicated user, systemd sandboxing, timer instead of cron |

## Delivery semantics

* At-least-once, deterministic keys: `onprem/<engine>/<host>/<YYYY/MM/DD/HH>/<file>.<inode>.g<generation>.<start>-<end>.gz`.
  A crash after upload but before the state commit re-uploads the same range to the same key. On the
  Object Lock bucket that creates a second *version* of the same object (identical content). Readers
  see one object; the extra version is only storage.
* Partial last lines are held back until complete (or until `PARTIAL_FLUSH_SEC`, 15 min).
* Local log files are never modified or deleted.
* Exit code 1 means at least one upload failed; the same range is retried on the next run.

## Heartbeat

Each run writes `heartbeat/<host>.json` to the **heartbeat bucket** (not the Object Lock bucket,
because a locked bucket would keep a locked version per minute per host for 365 days):

```json
{"host":"pg01","version":"2.0.0","ts":1796800000,"last_success":1796800000,"files":2,"chunks":1,
 "bytes_shipped":52311,"pending_bytes":0,"failed":0,"warnings":0}
```

The monitoring module raises an alert when a host is silent, failing, or has a backlog.

## Install (one host)

```bash
sudo ./linux/install.sh                       # user, dirs, script, units (timer not started)
sudoedit /etc/db-logs-to-s3.conf              # BUCKET, SOURCES ...
sudo install -m 0640 -o root -g dblogs linux/aws_config.example /etc/db-logs/aws_config   # then fill the ARNs
# certificate + key from docs/roles-anywhere.md: /etc/db-logs/certificate.pem, /etc/db-logs/private_key.pem (root:dblogs 0640)
sudo -u dblogs env AWS_CONFIG_FILE=/etc/db-logs/aws_config /usr/local/bin/db-logs-to-s3.sh   # first run by hand
sudo ./linux/install.sh --enable
journalctl -u db-logs-to-s3 -n 50
```

Read access: `dblogs` must be able to read the log directories. Debian/Ubuntu put PostgreSQL logs in
`/var/log/postgresql` (group `adm`), which is what the unit's `SupplementaryGroups=adm` covers. On
RHEL-like systems add the right group (e.g. `postgres`, `mongod`) to `SupplementaryGroups=` or use ACLs
(`setfacl -R -m g:dblogs:rX /var/log/postgresql`).

## Rotation requirements

* PostgreSQL rotates by itself and does not compress: nothing to do.
* MongoDB / logrotate: use `delaycompress` so the just-rotated file stays readable for one more cycle
  (the shipper finishes a renamed file by inode, then forgets it after `ROTATED_IDLE_SEC`).
* If a rotated file is compressed or moved before it was fully shipped, the shipper logs
  `tracked file vanished with N unshipped bytes`. That line is the signal to fix the rotation policy.

## Enabling real audit data at the source

The shipper only moves what is on disk. **The general `mongod.log` and the PostgreSQL error log are not
audit logs.**

### PostgreSQL (pgaudit, PG 15+ JSON log)

`postgresql.conf` (restart needed for `shared_preload_libraries`):

```conf
shared_preload_libraries = 'pgaudit'
logging_collector = on
log_destination = 'jsonlog'
log_directory = '/var/log/postgresql'
log_filename = 'postgresql-%Y-%m-%d_%H%M%S.log'     # PostgreSQL writes the JSON file as postgresql-....json
log_rotation_age = 1h
log_connections = on
log_disconnections = on
pgaudit.log = 'ddl, role, write'                    # add 'read' only if SecOps needs it (volume!)
pgaudit.log_catalog = off
pgaudit.log_parameter = off                         # parameters can contain secrets
```

then `CREATE EXTENSION pgaudit;` in each database. pgaudit lines are in the JSON field `message` and start with
`AUDIT:`. PostgreSQL < 15 has no `jsonlog`; use `csvlog` and a different Athena table (not covered here).

### MongoDB

Auditing exists in **Percona Server for MongoDB** (free) and MongoDB Enterprise. MongoDB Community has no audit log.

```yaml
auditLog:
  destination: file
  format: JSON
  path: /var/log/mongodb/audit.json
  filter: '{ atype: { $in: ["authenticate","authCheck","createUser","dropUser","createRole","dropRole","grantRolesToUser","revokeRolesFromUser","shutdown"] } }'
```

If the on-prem MongoDB is Community, this source cannot produce audit data and must be removed from `SOURCES`
(or the product replaced). Decide this per cluster before rollout.

## Tests

`make test-linux` runs shellcheck-clean bats tests covering: partial lines, incremental runs, batching,
rotation (including an unterminated last line), truncation, inode reuse, retries across an hour boundary,
crash after upload, failed uploads and exit codes, vanished files, old-file skipping, heartbeats, checksums,
locking and stale locks. They use a fake `aws` and a fake `date`; nothing talks to AWS.
