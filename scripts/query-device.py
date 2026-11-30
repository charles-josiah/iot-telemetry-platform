#!/usr/bin/env python3
"""Call the support API with SigV4 (IAM auth), using the current AWS credentials.

  python scripts/query-device.py --url "$(terraform -chdir=infra output -raw api_url)" --device thermostat-001 --limit 5
"""

import argparse
import json
import sys
import urllib.error
import urllib.request

import boto3
from botocore.auth import SigV4Auth
from botocore.awsrequest import AWSRequest


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--url", required=True, help="API base URL (terraform output api_url)")
    p.add_argument("--device", required=True)
    p.add_argument("--limit", type=int, default=10)
    p.add_argument("--profile", default=None)
    args = p.parse_args()

    session = boto3.Session(profile_name=args.profile)
    credentials = session.get_credentials()
    if credentials is None:
        sys.exit("no AWS credentials found")
    region = session.region_name or "us-east-2"

    url = f"{args.url.rstrip('/')}/devices/{args.device}?limit={args.limit}"
    request = AWSRequest(method="GET", url=url)
    SigV4Auth(credentials.get_frozen_credentials(), "execute-api", region).add_auth(request)

    req = urllib.request.Request(url, headers=dict(request.headers), method="GET")
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            status, body = resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        status, body = exc.code, exc.read()

    print(f"HTTP {status}", file=sys.stderr)
    try:
        print(json.dumps(json.loads(body), indent=2))
    except json.JSONDecodeError:
        print(body.decode(errors="replace"))
    return 0 if status == 200 else 1


if __name__ == "__main__":
    sys.exit(main())
