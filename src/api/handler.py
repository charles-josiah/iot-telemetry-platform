"""Support API Lambda: GET /devices/{deviceId}?limit=N

Returns the current state and the N most recent readings of one device.
Access is controlled by API Gateway IAM authorization; the caller identity is
logged for every request so support lookups are auditable.
"""

import json
import logging
import os
import re
import time
from decimal import Decimal

import boto3
from boto3.dynamodb.conditions import Key

logger = logging.getLogger()
logger.setLevel(os.environ.get("LOG_LEVEL", "INFO"))

TABLE_NAME = os.environ["TABLE_NAME"]
RETENTION_DAYS = int(os.environ.get("HISTORY_RETENTION_DAYS", "7"))
DEFAULT_LIMIT = 20
MAX_LIMIT = 500
DEVICE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")

_table = boto3.resource("dynamodb").Table(TABLE_NAME)


def _json_default(value):
    if isinstance(value, Decimal):
        return int(value) if value == value.to_integral_value() else float(value)
    raise TypeError(f"not serializable: {type(value)}")


def _response(status, body):
    return {
        "statusCode": status,
        "headers": {"content-type": "application/json", "cache-control": "no-store"},
        "body": json.dumps(body, default=_json_default),
    }


def parse_limit(query):
    raw = (query or {}).get("limit")
    if raw is None:
        return DEFAULT_LIMIT
    try:
        value = int(raw)
    except ValueError:
        raise ValueError("limit must be an integer")
    return max(1, min(value, MAX_LIMIT))


def history_key_range(now_ms=None):
    """Sort-key bounds for readings still inside the retention window.

    DynamoDB TTL deletes expired items in the background, possibly days later,
    so the query itself excludes readings older than the retention period.
    """
    now_ms = now_ms or int(time.time() * 1000)
    cutoff_ms = max(0, now_ms - RETENTION_DAYS * 24 * 3600 * 1000)
    return f"H#{cutoff_ms:013d}", "H#9999999999999"


def _strip(item):
    return {k: v for k, v in item.items() if k not in ("device_id", "sk", "expires_at")}


def lambda_handler(event, context):
    device_id = (event.get("pathParameters") or {}).get("deviceId", "")
    caller = (
        event.get("requestContext", {}).get("authorizer", {}).get("iam", {}).get("userArn", "unknown")
    )
    logger.info(json.dumps({"caller": caller, "device_id": device_id}))

    if not DEVICE_ID_RE.fullmatch(device_id):
        return _response(400, {"error": "invalid deviceId"})
    try:
        limit = parse_limit(event.get("queryStringParameters"))
    except ValueError as exc:
        return _response(400, {"error": str(exc)})

    state = _table.get_item(Key={"device_id": device_id, "sk": "STATE"}).get("Item")
    if not state:
        return _response(404, {"error": f"device {device_id} not found"})

    history = _table.query(
        KeyConditionExpression=Key("device_id").eq(device_id) & Key("sk").between(*history_key_range()),
        ScanIndexForward=False,
        Limit=limit,
    )["Items"]

    return _response(200, {
        "device_id": device_id,
        "current_state": _strip(state),
        "history": [_strip(i) for i in history],
        "history_returned": len(history),
        "history_retention_days": RETENTION_DAYS,
    })
