"""Ingest Lambda: validate one thermostat reading and update DynamoDB.

Invoked asynchronously by the IoT rule with the device payload plus two fields
added by the rule SQL:
  device_id    -> topic(2), i.e. the Thing name. Trusted: the IoT policy only
                  lets a certificate publish to its own topic.
  received_at  -> broker timestamp (epoch ms).

Writes:
  H#<ts>  history item (idempotent put, expires via TTL)
  STATE   current state, conditional on being newer than what is stored
          (out-of-order / duplicate QoS1 deliveries never move state backwards)

Error policy:
  invalid payload  -> logged + RejectedMessages metric, NOT raised (no retries;
                      the raw message is already archived in S3)
  anything else    -> raised, Lambda retries 2x, then the event goes to the DLQ
"""

import json
import logging
import os
import time
from decimal import Decimal

import boto3
from botocore.exceptions import ClientError

logger = logging.getLogger()
logger.setLevel(os.environ.get("LOG_LEVEL", "INFO"))

TABLE_NAME = os.environ["TABLE_NAME"]
RETENTION_DAYS = int(os.environ.get("HISTORY_RETENTION_DAYS", "7"))
METRICS_NAMESPACE = os.environ.get("METRICS_NAMESPACE", "thermo")

VALID_STATUS = {"heating", "cooling", "idle", "off", "error"}
TEMP_RANGE_C = (-40.0, 85.0)
HUMIDITY_RANGE = (0.0, 100.0)
MAX_FUTURE_SKEW_MS = 5 * 60 * 1000
MAX_AGE_MS = RETENTION_DAYS * 24 * 3600 * 1000

_table = boto3.resource("dynamodb").Table(TABLE_NAME)


class ValidationError(Exception):
    """Payload cannot be used. Not retryable."""


def _number(event, key, lo, hi):
    value = event.get(key)
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValidationError(f"{key} must be a number")
    if not lo <= value <= hi:
        raise ValidationError(f"{key}={value} outside [{lo}, {hi}]")
    return Decimal(str(value))


def parse_reading(event, now_ms=None):
    """Validate the rule event and return a normalized reading dict."""
    if not isinstance(event, dict):
        raise ValidationError("event is not a JSON object")

    now_ms = now_ms or int(time.time() * 1000)
    device_id = event.get("device_id")
    if not isinstance(device_id, str) or not device_id:
        raise ValidationError("missing device_id (topic)")

    received_at = event.get("received_at")
    if not isinstance(received_at, int):
        received_at = now_ms

    ts = event.get("ts")
    if isinstance(ts, bool) or not isinstance(ts, int):
        raise ValidationError("ts must be an integer epoch in milliseconds")
    if ts > received_at + MAX_FUTURE_SKEW_MS:
        raise ValidationError("ts is in the future (device clock skew)")
    if ts < received_at - MAX_AGE_MS:
        raise ValidationError("ts is older than the history retention window")

    status = event.get("status")
    if status not in VALID_STATUS:
        raise ValidationError(f"status must be one of {sorted(VALID_STATUS)}")

    firmware = event.get("fw", "unknown")
    if not isinstance(firmware, str):
        firmware = "unknown"

    return {
        "device_id": device_id,
        "ts": ts,
        "received_at": received_at,
        "temperature_c": _number(event, "temperature_c", *TEMP_RANGE_C),
        "humidity_pct": _number(event, "humidity_pct", *HUMIDITY_RANGE),
        "status": status,
        "firmware": firmware[:32],
    }


def history_item(reading):
    return {
        "device_id": reading["device_id"],
        "sk": f"H#{reading['ts']:013d}",
        "ts": reading["ts"],
        "received_at": reading["received_at"],
        "temperature_c": reading["temperature_c"],
        "humidity_pct": reading["humidity_pct"],
        "status": reading["status"],
        "expires_at": reading["ts"] // 1000 + RETENTION_DAYS * 24 * 3600,
    }


def state_update(reading):
    return {
        "Key": {"device_id": reading["device_id"], "sk": "STATE"},
        "UpdateExpression": (
            "SET last_ts = :ts, received_at = :r, temperature_c = :t, "
            "humidity_pct = :h, #st = :s, firmware = :fw"
        ),
        "ConditionExpression": "attribute_not_exists(last_ts) OR last_ts < :ts",
        "ExpressionAttributeNames": {"#st": "status"},
        "ExpressionAttributeValues": {
            ":ts": reading["ts"],
            ":r": reading["received_at"],
            ":t": reading["temperature_c"],
            ":h": reading["humidity_pct"],
            ":s": reading["status"],
            ":fw": reading["firmware"],
        },
    }


def _emit_rejected(reason, device_id):
    """CloudWatch Embedded Metric Format: a log line that becomes a metric."""
    print(json.dumps({
        "_aws": {
            "Timestamp": int(time.time() * 1000),
            "CloudWatchMetrics": [{
                "Namespace": METRICS_NAMESPACE,
                "Dimensions": [["Service"]],
                "Metrics": [{"Name": "RejectedMessages", "Unit": "Count"}],
            }],
        },
        "Service": "ingest",
        "RejectedMessages": 1,
        "device_id": device_id,
        "reason": reason,
    }))


def lambda_handler(event, context):
    device_id = event.get("device_id") if isinstance(event, dict) else None
    try:
        reading = parse_reading(event)
    except ValidationError as exc:
        _emit_rejected(str(exc), device_id)
        return {"result": "rejected", "reason": str(exc)}

    _table.put_item(Item=history_item(reading))

    try:
        _table.update_item(**state_update(reading))
        state = "updated"
    except ClientError as exc:
        if exc.response["Error"]["Code"] != "ConditionalCheckFailedException":
            raise
        state = "stale"  # older than current state: history kept, state untouched

    logger.info(json.dumps({"device_id": reading["device_id"], "ts": reading["ts"], "state": state}))
    return {"result": "ok", "state": state}
