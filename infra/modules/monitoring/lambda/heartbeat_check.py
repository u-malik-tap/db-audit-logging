"""Heartbeat check for the DB audit log shippers.

Runs on a schedule (EventBridge). For every expected host it reads heartbeat/<host>.json from the
heartbeat bucket and raises ONE SNS message listing everything that is wrong:

  SILENT   - no heartbeat object, or its LastModified is older than SILENCE_MINUTES
             (dead timer/job, expired Roles Anywhere certificate, network or permission problem)
  FAILING  - the shipper reports failed uploads and has had no success for FAILING_MINUTES
  GAP      - the SQL Server exporter reports that an audit file rolled over before it was read
  STALE_BACKLOG - pending bytes/files keep growing (backlog_bytes > BACKLOG_BYTES_ALERT)

Environment:
  HEARTBEAT_BUCKET, SNS_TOPIC_ARN, EXPECTED_HOSTS (JSON list), SILENCE_MINUTES, FAILING_MINUTES,
  BACKLOG_BYTES_ALERT
"""
import json
import os
import time
from datetime import datetime, timezone



def _int(name, default):
    try:
        return int(os.environ.get(name, default))
    except ValueError:
        return default


def evaluate(host, obj, body, now, silence_s, failing_s, backlog_alert):
    """Pure function (unit-testable): returns a list of problem strings for one host."""
    problems = []
    if obj is None:
        return [f"SILENT {host}: no heartbeat object found"]
    age = now - obj["LastModified"].timestamp()
    if age > silence_s:
        problems.append(f"SILENT {host}: last heartbeat {int(age // 60)} min ago")
    if body:
        last_ok = body.get("last_success", 0) or 0
        if body.get("failed") and last_ok and now - last_ok > failing_s:
            problems.append(f"FAILING {host}: no successful run for {int((now - last_ok) // 60)} min")
        if body.get("failed") and not last_ok:
            problems.append(f"FAILING {host}: never succeeded")
        if body.get("gap"):
            problems.append(f"GAP {host}: audit file rolled over before it was exported (possible data loss)")
        backlog = body.get("pending_bytes", body.get("outbox_bytes", 0)) or 0
        if backlog_alert and backlog > backlog_alert:
            problems.append(f"STALE_BACKLOG {host}: {backlog} bytes waiting")
    return problems


def handler(event, context):
    import boto3  # imported here so evaluate() can be unit-tested without the AWS SDK
    from botocore.exceptions import ClientError

    s3 = boto3.client("s3")
    sns = boto3.client("sns")
    bucket = os.environ["HEARTBEAT_BUCKET"]
    topic = os.environ["SNS_TOPIC_ARN"]
    hosts = json.loads(os.environ.get("EXPECTED_HOSTS", "[]"))
    silence_s = _int("SILENCE_MINUTES", 15) * 60
    failing_s = _int("FAILING_MINUTES", 15) * 60
    backlog_alert = _int("BACKLOG_BYTES_ALERT", 0)
    now = time.time()

    problems = []
    for host in hosts:
        key = f"heartbeat/{host}.json"
        obj = body = None
        try:
            r = s3.get_object(Bucket=bucket, Key=key)
            obj = {"LastModified": r["LastModified"]}
            try:
                body = json.loads(r["Body"].read())
            except ValueError:
                problems.append(f"CORRUPT {host}: heartbeat is not valid JSON")
        except ClientError as e:
            if e.response["Error"]["Code"] not in ("NoSuchKey", "404"):
                raise
        problems += evaluate(host, obj, body, now, silence_s, failing_s, backlog_alert)

    if problems:
        sns.publish(
            TopicArn=topic,
            Subject=f"DB audit log pipeline: {len(problems)} problem(s)",
            Message="\n".join(problems)
            + f"\n\nchecked {len(hosts)} host(s) at {datetime.now(timezone.utc).isoformat()}",
        )
    return {"hosts": len(hosts), "problems": problems}
