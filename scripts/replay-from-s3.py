#!/usr/bin/env python3
"""Recovery: replay archived raw telemetry from S3 through the ingest Lambda.

Use after a processing outage, a bug fix, or a table restore. Replay is safe to
repeat: history writes are idempotent (same key per timestamp) and the state
update only moves forward in time.

  python scripts/replay-from-s3.py --bucket <raw_bucket> --function thermo-dev-ingest \
      --prefix raw/year=2026/month=12/day=01/ [--dry-run]
"""

import argparse
import gzip
import json
import sys

import boto3


def iter_records(s3, bucket, prefix):
    paginator = s3.get_paginator("list_objects_v2")
    for page in paginator.paginate(Bucket=bucket, Prefix=prefix):
        for obj in page.get("Contents", []):
            body = s3.get_object(Bucket=bucket, Key=obj["Key"])["Body"].read()
            for line in gzip.decompress(body).decode().splitlines():
                if line.strip():
                    yield obj["Key"], json.loads(line)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--bucket", required=True)
    p.add_argument("--function", required=True, help="ingest Lambda name")
    p.add_argument("--prefix", required=True, help="e.g. raw/year=2026/month=12/day=01/")
    p.add_argument("--device", help="only replay this device_id")
    p.add_argument("--dry-run", action="store_true")
    args = p.parse_args()

    s3 = boto3.client("s3")
    lam = boto3.client("lambda")
    stats = {"seen": 0, "replayed": 0, "rejected": 0, "failed": 0}

    for key, record in iter_records(s3, args.bucket, args.prefix):
        if args.device and record.get("device_id") != args.device:
            continue
        stats["seen"] += 1
        if args.dry_run:
            continue
        resp = lam.invoke(FunctionName=args.function, Payload=json.dumps(record).encode())
        result = json.loads(resp["Payload"].read() or b"{}")
        if resp.get("FunctionError"):
            stats["failed"] += 1
            print(f"FAILED {key}: {result}", file=sys.stderr)
        elif result.get("result") == "rejected":
            stats["rejected"] += 1
        else:
            stats["replayed"] += 1

    print(json.dumps(stats))
    return 1 if stats["failed"] else 0


if __name__ == "__main__":
    sys.exit(main())
