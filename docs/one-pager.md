# Smart-home Telemetry Platform: one-page summary

**Repository:** this repo · **Deploy/destroy:** see [README](../README.md) · **IaC:** Terraform · **Region:** us-east-2

## What it does
Thermostats publish temperature, humidity and status over **MQTT/TLS with an X.509 certificate per device**.
The platform keeps **current state + 7-day history** per device, **archives every raw message**, and exposes an
**IAM-authenticated support API** (`GET /devices/{id}`). Everything is Terraform; nothing is changed in the console.

```
device ──mTLS──► IoT Core ──rule──┬─► Lambda ingest ─► DynamoDB (STATE + history, TTL)
                                  ├─► Firehose ─► S3 raw archive (gzip, hourly partitions)
                                  └─► SQS DLQ (rule/processing failures)
support (SigV4) ─► API Gateway HTTP (IAM auth) ─► Lambda api ─► DynamoDB
```

## Key decisions
| Area | Decision | Why |
|---|---|---|
| Device identity | Key generated locally, only the CSR goes to AWS; one fleet policy scoped with `${iot:Connection.Thing.ThingName}` | No private key in repo, state or AWS; a device can publish only to its own topic, so `device_id` comes from the topic and cannot be spoofed |
| Storage | One DynamoDB partition per device, conditional state update, TTL on history | One GetItem + one Query per lookup; out-of-order/duplicate messages never move state backwards; storage bounded |
| Archive | Separate Firehose path, independent of processing | A broken Lambda never loses data; S3 is the source of truth and DynamoDB can be rebuilt by replay |
| API access | IAM (SigV4) + a least-privilege support group, throttled | No shared API key; every lookup is attributable |
| Errors | Infra errors retried then DLQ; invalid payloads counted (metric), not retried | Retrying a malformed message cannot succeed; the raw copy is already archived |
| Endpoints | Optional custom domains (ACM) for MQTT and API | Moving region/account is a DNS change, not a firmware change |

## Validated end to end (live, in my AWS account)
Ingestion via custom MQTT domain · state + history via API (200) · unsigned call (403) · unknown device (404) ·
malformed id (400) · cross-device publish blocked by policy · revoked certificate cannot connect ·
invalid payload → `RejectedMessages` → alarm e-mail received · state deleted → **replayed from S3** → restored ·
DLQ empty, all alarms OK · `terraform plan` shows no drift · 19 unit tests pass.
Full log excerpts: [test-evidence.md](test-evidence.md). Device onboarding: [add-device.md](add-device.md).

## Cost and scale
No idle cost: no VPC, NAT, CMK or always-on compute; everything is per request/GB. The brief does not size the fleet,
so the model assumes **one message every 5 minutes per device** (≈ 8,640 messages/device/month):

| Fleet | ≈ USD / month | Main drivers |
|---|---|---|
| 1 (demo) | cents | — |
| 10,000 | ≈ 300 | DynamoDB writes, IoT messaging/rules |
| 100,000 | ≈ 3,000 | same; ≈ $0.03 per device per month |

Cost is **linear in messages**, not time (TTL + lifecycle bound storage). Levers: device-side batching, IoT Basic
Ingest, DynamoDB provisioned capacity, larger Firehose buffers. Approximate list prices; validate with the AWS
Pricing Calculator.

## Reliability, operations, next steps
- **Recovery:** DynamoDB PITR (35 days), versioned S3, 14-day DLQ, replay script from the archive.
  The archive trails live data by the Firehose buffer (60 s).
- **Knowing first:** fleet-silent alarm (no telemetry for 15 min) plus errors, throttles, DLQ, 5xx, rejected
  payloads and archive freshness, all to SNS e-mail; CloudWatch dashboard.
- **Before production (top 3):** CI/CD via OIDC with a scoped role and remote state; fleet provisioning and
  certificate rotation at scale; deletion protection, Object Lock and CloudTrail/GuardDuty. Full list in the README.

<br>

:wq!
