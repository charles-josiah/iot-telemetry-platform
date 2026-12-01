# Test evidence

End-to-end validation run against the live deployment on **2026-11-30 (UTC)**, us-east-2,
from the toolbox container (`./tb ...`). Excerpts are copied from the real terminal output;
long JSON is trimmed (`…`) and the AWS account id is masked.

| # | Test | Requirement covered | Result |
|---|---|---|---|
| 1 | No drift between code and AWS | Everything in IaC | PASS |
| 2 | Device ingestion over MQTT/mTLS | Ingestion | PASS |
| 3 | Current state + history via API | Storage, support API | PASS |
| 4 | Raw message archived in S3 | Archive | PASS |
| 5 | API authorization and input validation | Security (people) | PASS |
| 6 | Device cannot publish as another device | Security (devices) | PASS |
| 7 | Revoked certificate cannot connect | Security (devices) | PASS |
| 8 | Invalid payload rejected, alarm e-mailed | Validation, operability | PASS |
| 9 | State lost and rebuilt from the archive | Recovery | PASS |
| 10 | Alarms healthy, DLQ empty | Operability | PASS |
| 11 | Onboard a new device | Operations | PASS |
| 12 | Unit tests | Code quality | PASS |

---

### 1. No drift
```console
$ ./tb terraform -chdir=infra plan -detailed-exitcode >/dev/null; echo "drift=$?"
drift=0
```

### 2. Ingestion (custom MQTT domain, X.509 client certificate)
```console
$ ./tb make simulate
INFO connected to mqtt.thermo.faznada.xyz as thermostat-001
INFO published telemetry/thermostat-001 {'ts': 1796080187404, 'temperature_c': 19.18, 'humidity_pct': 53.3, 'status': 'heating', 'fw': '1.4.2'}
…  (10 readings)
INFO published telemetry/thermostat-001 {'ts': 1796080208829, 'temperature_c': 20.78, 'humidity_pct': 53.0, 'status': 'idle', 'fw': '1.4.2'}
```

### 3. State + history (SigV4-signed call through `api.thermo.faznada.xyz`)
```console
$ ./tb make query LIMIT=3
HTTP 200
{
  "device_id": "thermostat-001",
  "current_state": { "last_ts": 1796080208829, "temperature_c": 20.78, "humidity_pct": 53, "status": "idle", "firmware": "1.4.2", … },
  "history": [ { "ts": 1796080208829, "temperature_c": 20.78, … }, { "ts": 1796080206674, "temperature_c": 20.87, … }, … ],
  "history_returned": 3,
  "history_retention_days": 7
}
$ ./tb aws dynamodb get-item --table-name thermo-dev-telemetry --key '{"device_id":{"S":"thermostat-001"},"sk":{"S":"STATE"}}' --query "Item.[temperature_c.N,status.S]"
[ "20.78", "idle" ]
```

### 4. Raw archive (Firehose → S3, gzip, hourly partitions)
```console
$ ./tb aws s3 ls s3://$BUCKET/raw/ --recursive | tail -1
2026-11-30 23:10:53   299 raw/year=2026/month=11/day=30/hour=23/thermo-dev-raw-2-2026-11-30-23-09-49-….gz
$ aws s3 cp s3://$BUCKET/$KEY - | gunzip | head -1
{"ts":1796080187404,"temperature_c":19.18,"humidity_pct":53.3,"status":"heating","fw":"1.4.2","device_id":"thermostat-001","received_at":1796080189444}
```
`device_id` and `received_at` are added by the IoT rule (`topic(2)`, broker time).

### 5. API authorization and validation
```console
$ curl -s -o /dev/null -w "%{http_code}\n" https://api.thermo.faznada.xyz/devices/thermostat-001   # unsigned
403
$ ./tb make query DEVICE=nao-existe
HTTP 404   {"error": "device nao-existe not found"}
$ ./tb make query DEVICE='../../etc'
HTTP 400   (rejected before reaching the function)
```

### 6. Cross-device publish blocked by the IoT policy
```console
$ ./tb make spoof-test
INFO connected to mqtt.thermo.faznada.xyz as thermostat-001
WARNING SPOOF TEST: publishing as thermostat-001 to telemetry/thermostat-999, expect AWS IoT to drop the connection
WARNING disconnected: Unspecified error
INFO SPOOF TEST PASSED: broker closed the connection (policy denied publish)
```

### 7. Certificate revocation
```console
$ ./tb aws iot update-certificate --certificate-id <cert-id> --new-status INACTIVE
$ ./tb python simulator/simulator.py --endpoint mqtt.thermo.faznada.xyz --thing-name thermostat-002 --count 1
WARNING disconnected: Unspecified error
ERROR no CONNACK from mqtt.thermo.faznada.xyz within 15 s (certificate inactive or policy denied?)
$ ./tb aws iot update-certificate --certificate-id <cert-id> --new-status ACTIVE
```

### 8. Invalid payload → metric → alarm → e-mail
```console
$ ./tb make simulate-invalid
INFO sending INVALID payload on purpose
INFO published telemetry/thermostat-001 {'ts': 1796080330718, 'temperature_c': 999, 'status': 'melting'}
$ ./tb aws logs filter-log-events --log-group-name /aws/lambda/thermo-dev-ingest --filter-pattern RejectedMessages …
{"_aws": {… "Metrics": [{"Name": "RejectedMessages", "Unit": "Count"}]}, "Service": "ingest", "RejectedMessages": 1,
 "device_id": "thermostat-001", "reason": "status must be one of ['cooling', 'error', 'heating', 'idle', 'off']"}
$ ./tb aws cloudwatch describe-alarm-history --alarm-name thermo-dev-rejected-messages …
2026-11-30T23:13:09Z  Alarm updated from OK to ALARM
```
E-mail received: *ALARM: "thermo-dev-rejected-messages" in US East (Ohio)*, "Threshold Crossed: 1 datapoint [2.0] was greater than the threshold (0.0)".
The message was not retried and the DLQ stayed empty (step 10).

### 9. Recovery: state deleted, rebuilt from the S3 archive
```console
$ ./tb aws dynamodb delete-item --table-name thermo-dev-telemetry --key '{"device_id":{"S":"thermostat-001"},"sk":{"S":"STATE"}}'
$ ./tb make query
HTTP 404   {"error": "device thermostat-001 not found"}
$ ./tb make replay PREFIX=raw/year=2026/month=11/day=30/
{"seen": 28, "replayed": 28, "rejected": 0, "failed": 0}
$ ./tb make query
HTTP 200   "current_state": { "last_ts": 1796080208829, "temperature_c": 20.78, … }
```
State was rebuilt from the newest **archived** reading. Readings from the last ~60 s were still in the
Firehose buffer, which is the archive's recovery point. Replay is idempotent (history keyed by timestamp,
state only moves forward).

### 10. Alarms and DLQ
```console
$ ./tb aws cloudwatch describe-alarms --alarm-name-prefix thermo-dev --query "MetricAlarms[].[AlarmName,StateValue]" --output text
thermo-dev-api-5xx            OK
thermo-dev-api-errors         OK
thermo-dev-archive-stale      OK
thermo-dev-dlq-not-empty      OK
thermo-dev-fleet-silent       OK
thermo-dev-ingest-errors      OK
thermo-dev-ingest-throttles   OK
thermo-dev-rejected-messages  OK     (ALARM during step 8, as expected)
$ ./tb aws sqs get-queue-attributes --queue-url $DLQ --attribute-names ApproximateNumberOfMessages …
"0"
```

### 11. Onboarding a second device (procedure in [add-device.md](add-device.md))
```console
$ ./tb make csr DEVICE=thermostat-002
generated /workspace/certs/thermostat-002/device.key
wrote /workspace/certs/thermostat-002/device.csr
$ grep device_ids infra/terraform.tfvars
device_ids = ["thermostat-001", "thermostat-002"]
$ ./tb make apply
  # aws_iot_certificate.device["thermostat-002"] will be created
  # aws_iot_policy_attachment.device["thermostat-002"] will be created
  # aws_iot_thing.device["thermostat-002"] will be created
  # aws_iot_thing_principal_attachment.device["thermostat-002"] will be created
Plan: 4 to add, 0 to change, 0 to destroy.
Apply complete! Resources: 4 added, 0 changed, 0 destroyed.
$ ./tb make certs
wrote /workspace/certs/thermostat-002/device.crt
$ ./tb make simulate DEVICE=thermostat-002
INFO connected to mqtt.thermo.faznada.xyz as thermostat-002
INFO published telemetry/thermostat-002 {'ts': 1796081045542, 'temperature_c': 20.79, …}
$ ./tb make query DEVICE=thermostat-002 LIMIT=2
HTTP 200   "device_id": "thermostat-002", "current_state": { "temperature_c": 20.75, "status": "idle", … }, "history_returned": 2
$ ./tb python simulator/simulator.py --thing-name thermostat-002 --spoof-as thermostat-001 …
INFO SPOOF TEST PASSED: broker closed the connection (policy denied publish)
```
Same fleet policy, no policy change: the new device is isolated to `telemetry/thermostat-002`.

### 12. Unit tests
```console
$ ./tb make test
..................                                                       [100%]
18 passed in 0.37s
```

<br>

:wq!
