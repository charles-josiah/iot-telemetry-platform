#!/usr/bin/env python3
"""Thermostat simulator: publishes telemetry to AWS IoT Core over MQTT/TLS
using the device's X.509 certificate (mutual TLS, port 8883).

Examples
  python simulator/simulator.py --endpoint <iot_endpoint> --thing-name thermostat-001
  python simulator/simulator.py ... --count 5 --interval 2
  python simulator/simulator.py ... --invalid-every 10   # demo: rejected-message path
  python simulator/simulator.py ... --spoof-as thermostat-999  # demo: IoT policy blocks it

Every option can also come from an environment variable (IOT_ENDPOINT, THING_NAME, ...),
which is how the docker-compose "simulator" service runs it.
"""

import argparse
import json
import logging
import os
import random
import signal
import ssl
import sys
import threading
import time
from pathlib import Path

import paho.mqtt.client as mqtt

log = logging.getLogger("simulator")
ROOT = Path(__file__).resolve().parent.parent


def parse_args():
    env = os.environ.get
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--endpoint", default=env("IOT_ENDPOINT"), help="IoT ATS endpoint (terraform output iot_endpoint)")
    p.add_argument("--thing-name", default=env("THING_NAME", "thermostat-001"))
    p.add_argument("--certs-dir", default=env("CERTS_DIR", str(ROOT / "certs")))
    p.add_argument("--topic-prefix", default=env("TOPIC_PREFIX", "telemetry"))
    p.add_argument("--interval", type=float, default=float(env("INTERVAL_SECONDS", "10")), help="seconds between readings")
    p.add_argument("--count", type=int, default=int(env("COUNT", "0")), help="readings to send, 0 = forever")
    p.add_argument("--invalid-every", type=int, default=int(env("INVALID_EVERY", "0")),
                   help="send an invalid payload every N messages (0 = never)")
    p.add_argument("--spoof-as", default=env("SPOOF_AS"),
                   help="publish to ANOTHER device's topic to show the IoT policy denies it")
    args = p.parse_args()
    if not args.endpoint:
        p.error("--endpoint (or IOT_ENDPOINT) is required")
    return args


class Thermostat:
    """Tiny physical model: temperature drifts toward a setpoint, HVAC reacts."""

    def __init__(self, setpoint=21.0):
        self.setpoint = setpoint
        self.temperature = setpoint + random.uniform(-3, 3)
        self.humidity = random.uniform(35, 55)
        self.status = "idle"

    def step(self):
        if self.temperature < self.setpoint - 0.5:
            self.status = "heating"
        elif self.temperature > self.setpoint + 0.5:
            self.status = "cooling"
        else:
            self.status = "idle"
        drift = {"heating": 0.3, "cooling": -0.3, "idle": 0.0}[self.status]
        self.temperature += drift + random.uniform(-0.2, 0.2)
        self.humidity = min(100.0, max(0.0, self.humidity + random.uniform(-1, 1)))
        return {
            "ts": int(time.time() * 1000),
            "temperature_c": round(self.temperature, 2),
            "humidity_pct": round(self.humidity, 1),
            "status": self.status,
            "fw": "1.4.2",
        }


def build_client(args, disconnected, connected):
    certs = Path(args.certs_dir)
    device_dir = certs / args.thing_name
    paths = {
        "ca": certs / "AmazonRootCA1.pem",
        "cert": device_dir / "device.crt",
        "key": device_dir / "device.key",
    }
    missing = [str(p) for p in paths.values() if not p.is_file()]
    if missing:
        sys.exit(f"missing certificate files: {missing} (run: make csr / make certs)")

    client = mqtt.Client(
        callback_api_version=mqtt.CallbackAPIVersion.VERSION2,
        client_id=args.thing_name,  # must equal the Thing name (IoT policy)
        protocol=mqtt.MQTTv311,
    )
    client.tls_set(
        ca_certs=str(paths["ca"]),
        certfile=str(paths["cert"]),
        keyfile=str(paths["key"]),
        tls_version=ssl.PROTOCOL_TLS_CLIENT,
    )
    client.reconnect_delay_set(min_delay=1, max_delay=60)

    def on_connect(_c, _u, _flags, reason_code, _props):
        if reason_code.is_failure:
            log.error("connect refused: %s", reason_code)
        else:
            log.info("connected to %s as %s", args.endpoint, args.thing_name)
            connected.set()

    def on_disconnect(_c, _u, _flags, reason_code, _props):
        if not disconnected.is_set():
            log.warning("disconnected: %s", reason_code)
        disconnected.set()

    client.on_connect = on_connect
    client.on_disconnect = on_disconnect
    return client


def main():
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    args = parse_args()

    stop = threading.Event()
    disconnected = threading.Event()
    connected = threading.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda *_: stop.set())

    client = build_client(args, disconnected, connected)
    if args.spoof_as:
        client.reconnect_delay_set(min_delay=3600, max_delay=3600)  # observe the drop, do not retry
    client.connect(args.endpoint, 8883, keepalive=30)
    client.loop_start()
    # Never publish before CONNACK: AWS IoT closes connections that do.
    if not connected.wait(timeout=15):
        log.error("no CONNACK from %s within 15 s (certificate inactive or policy denied?)", args.endpoint)
        client.loop_stop()
        return 1

    topic_device = args.spoof_as or args.thing_name
    topic = f"{args.topic_prefix}/{topic_device}"
    if args.spoof_as:
        log.warning("SPOOF TEST: publishing as %s to %s, expect AWS IoT to drop the connection", args.thing_name, topic)

    device = Thermostat()
    sent = 0
    try:
        while not stop.is_set() and (args.count == 0 or sent < args.count):
            reading = device.step()
            if args.invalid_every and (sent + 1) % args.invalid_every == 0:
                reading = {"ts": reading["ts"], "temperature_c": 999, "status": "melting"}
                log.info("sending INVALID payload on purpose")
            info = client.publish(topic, json.dumps(reading), qos=1)
            if args.spoof_as:
                # AWS IoT answers an unauthorized publish by closing the connection.
                if disconnected.wait(timeout=10):
                    log.info("SPOOF TEST PASSED: broker closed the connection (policy denied publish)")
                    return 0
                log.error("SPOOF TEST FAILED: publish to %s was not rejected", topic)
                return 1
            try:
                info.wait_for_publish(timeout=10)
            except (RuntimeError, ValueError) as exc:
                log.error("publish failed: %s", exc)
            if info.is_published():
                log.info("published %s %s", topic, reading)
            else:
                log.error("NOT acknowledged by broker: %s %s", topic, reading)
            sent += 1
            stop.wait(args.interval)
    finally:
        client.loop_stop()
        client.disconnect()
    return 0


if __name__ == "__main__":
    sys.exit(main())
