"""Unit tests for the pure logic of both Lambdas (no AWS calls)."""

import importlib.util
import os
import pathlib
import time
from decimal import Decimal

import pytest

os.environ.pop("AWS_PROFILE", None)  # tests never touch AWS
os.environ.setdefault("AWS_DEFAULT_REGION", "us-east-1")
os.environ.setdefault("TABLE_NAME", "test-table")
os.environ.setdefault("HISTORY_RETENTION_DAYS", "7")

ROOT = pathlib.Path(__file__).resolve().parent.parent


def _load(name, rel):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


ingest = _load("ingest_handler", "src/ingest/handler.py")
api = _load("api_handler", "src/api/handler.py")

NOW = int(time.time() * 1000)


def event(**overrides):
    base = {
        "device_id": "thermostat-001",
        "received_at": NOW,
        "ts": NOW - 1000,
        "temperature_c": 21.5,
        "humidity_pct": 44.0,
        "status": "heating",
        "fw": "1.4.2",
    }
    base.update(overrides)
    return base


def test_valid_reading_is_normalized():
    r = ingest.parse_reading(event(), now_ms=NOW)
    assert r["temperature_c"] == Decimal("21.5")
    assert r["status"] == "heating"


@pytest.mark.parametrize("overrides", [
    {"device_id": None},
    {"ts": "yesterday"},
    {"ts": True},
    {"ts": NOW + 10 * 60 * 1000},          # future beyond skew
    {"ts": NOW - 30 * 24 * 3600 * 1000},   # older than retention
    {"temperature_c": 999},
    {"temperature_c": "hot"},
    {"humidity_pct": -1},
    {"status": "melting"},
])
def test_invalid_readings_are_rejected(overrides):
    with pytest.raises(ingest.ValidationError):
        ingest.parse_reading(event(**overrides), now_ms=NOW)


def test_history_item_key_sorts_by_time_and_expires():
    item = ingest.history_item(ingest.parse_reading(event(ts=1700000000000, received_at=1700000000500), now_ms=1700000000500))
    assert item["sk"] == "H#1700000000000"
    assert item["expires_at"] == 1700000000 + 7 * 24 * 3600


def test_state_update_is_conditional_on_newer_timestamp():
    upd = ingest.state_update(ingest.parse_reading(event(), now_ms=NOW))
    assert upd["Key"]["sk"] == "STATE"
    assert "last_ts < :ts" in upd["ConditionExpression"]


def test_rejected_payload_does_not_raise(capsys):
    result = ingest.lambda_handler(event(status="melting"), None)
    assert result["result"] == "rejected"
    assert '"RejectedMessages": 1' in capsys.readouterr().out


@pytest.mark.parametrize("query,expected", [(None, 20), ({"limit": "5"}, 5), ({"limit": "0"}, 1), ({"limit": "99999"}, 500)])
def test_api_limit_is_clamped(query, expected):
    assert api.parse_limit(query) == expected


def test_api_rejects_bad_device_id():
    resp = api.lambda_handler({"pathParameters": {"deviceId": "../../etc"}}, None)
    assert resp["statusCode"] == 400


def test_api_history_window_excludes_expired_readings():
    lo, hi = api.history_key_range(now_ms=1_700_000_000_000)
    assert lo == "H#" + str(1_700_000_000_000 - 7 * 24 * 3600 * 1000).zfill(13)
    assert hi == "H#9999999999999"
    expired = "H#" + str(1_700_000_000_000 - 8 * 24 * 3600 * 1000).zfill(13)
    fresh = "H#" + str(1_700_000_000_000 - 1000).zfill(13)
    assert not lo <= expired <= hi
    assert lo <= fresh <= hi
