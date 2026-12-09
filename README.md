# Smart-home Telemetry Platform on AWS

[![ci](https://github.com/charles-josiah/iot-telemetry-platform/actions/workflows/ci.yml/badge.svg)](https://github.com/charles-josiah/iot-telemetry-platform/actions/workflows/ci.yml)

Telemetry platform for connected thermostats, built entirely with Terraform.

Each thermostat reports temperature, humidity and operating status over MQTT. The platform:

- keeps the **current state** and a **7-day history** of every device;
- **archives every raw message** in S3;
- exposes an **internal support API** to inspect one device.

No manual changes in the AWS console: everything is in `infra/`.

## Quick links

| I want to… | Go to |
|---|---|
| Read the 1-page summary | [docs/one-pager.md](docs/one-pager.md) |
| See it working (live test logs) | [docs/test-evidence.md](docs/test-evidence.md) |
| Read the design walkthrough (why each service, what-if scenarios) | [docs/design-walkthrough.md](docs/design-walkthrough.md) |
| Deploy it | [Deploy](#deploy) |
| Tear it down | [Destroy](#destroy) |
| Understand the design choices | [Key design decisions](#key-design-decisions-and-trade-offs) |
| See what's missing for production | [Before production](#before-production) |
| Browse all documentation | [docs/readme.md](docs/readme.md) |

## Components

| Requirement | Implementation |
|---|---|
| Device ingestion | AWS IoT Core, MQTT over TLS 8883, X.509 client certificate per device |
| Processing | IoT rule → AWS Lambda (Python 3.13, arm64) |
| Storage | DynamoDB single table: current state + history with TTL |
| Archive | IoT rule → Kinesis Data Firehose → S3 (gzip, hourly partitions) |
| Support API | API Gateway HTTP API (IAM/SigV4 auth) → Lambda |
| IaC | Terraform (`infra/`), one file per concern |
| Device simulator | `simulator/simulator.py` (paho-mqtt, mutual TLS) |

---

## Architecture

```mermaid
flowchart LR
    subgraph Device["Thermostat (simulator)"]
        SIM["simulator.py<br/>X.509 cert + private key"]
    end

    subgraph AWS["AWS account (us-east-2, Ohio)"]
        IOT["IoT Core<br/>policy: own clientId, own topic"]
        RULE{{"IoT rule<br/>SELECT *, topic(2) AS device_id"}}
        ING["Lambda ingest<br/>validate + write"]
        DDB[("DynamoDB<br/>STATE + H#ts (TTL 7d)<br/>PITR 35d")]
        FH["Firehose<br/>60 s buffer, gzip"]
        S3[("S3 raw archive<br/>versioned, SSE, TLS-only<br/>Glacier IR 90d, expire 365d")]
        DLQ[["SQS DLQ"]]
        API["API Gateway HTTP<br/>GET /devices/{id}<br/>AWS_IAM auth, throttled"]
        QL["Lambda api<br/>read-only"]
        CW["CloudWatch alarms<br/>+ dashboard"]
        SNS["SNS → email"]
    end

    SUP["Support engineer<br/>IAM group, SigV4"]

    SIM -- "MQTT/TLS 8883<br/>telemetry/&lt;thing&gt;" --> IOT --> RULE
    RULE -- async invoke --> ING --> DDB
    RULE --> FH --> S3
    RULE -. action error .-> DLQ
    ING -. "failed after 2 retries" .-> DLQ
    SUP --> API --> QL --> DDB
    CW --> SNS
```

Message flow: the device publishes to `telemetry/<thingName>`. The IoT rule adds
`device_id` (from the topic) and `received_at` (broker time), then fans out to
**two independent paths**: processing (Lambda → DynamoDB) and archive
(Firehose → S3). A broken Lambda never loses data: the raw copy is still archived
and can be replayed.

---

## Repository layout

```
infra/                 Terraform
  iot.tf               things, certificates (from CSR), device policy, topic rule
  lambda_ingest.tf     ingest Lambda, async retries, DLQ
  dynamodb.tf          telemetry table (TTL, PITR)
  archive.tf           S3 bucket + Firehose
  api.tf               HTTP API, API Lambda, support IAM group
  monitoring.tf        SNS, alarms, dashboard
  budget.tf            monthly cost budget
src/ingest/handler.py  processing Lambda
src/api/handler.py     support API Lambda
simulator/             device simulator
scripts/               CSR generation, cert fetch, signed API client, S3 replay, account bootstrap
tests/                 unit tests (pure logic, no AWS)
docs/                  index (docs/readme.md), one-pager, test evidence, setup, toolbox, devices, DNS
tb                     wrapper: run any command inside the toolbox container
Dockerfile, docker-compose.yml   toolbox container (terraform, awscli, python)
```

---

## Deploy

### Prerequisites

* An AWS account and an IAM identity Terraform can run as. The exact bootstrap I used
  (a dedicated `thermo-deployer` user restricted by source IP) is in
  [`docs/aws-account-setup.md`](docs/aws-account-setup.md).
* Either **Docker** (recommended: everything runs in the toolbox image, see
  [`docs/runner-host.md`](docs/runner-host.md)) or locally: Terraform ≥ 1.6,
  AWS CLI v2, Python 3.11+, OpenSSL, make.

### Steps

```bash
git clone https://github.com/charles-josiah/iot-telemetry-platform.git && cd iot-telemetry-platform

# 0. Tooling (pick one)
docker compose build && alias tb=./tb        # container (runs as your UID)
#   or: python3 -m venv .venv && . .venv/bin/activate && pip install -r requirements.txt && alias tb=''

# 1. Configure
cp infra/terraform.tfvars.example infra/terraform.tfvars   # set alarm_email, device_ids

# 2. Device identity: private key + CSR generated locally (never leaves this machine)
tb make csr DEVICE=thermostat-001

# 3. Provision everything (~2 min)
tb make apply

# 4. Fetch the signed device certificate + Amazon Root CA
tb make certs

# 5. Confirm the SNS subscription email you receive (alarms) — optional
```

### Demo

```bash
tb make simulate                 # 10 readings, 2 s apart
tb make query LIMIT=5            # SigV4-signed GET /devices/thermostat-001
tb make simulate-invalid         # every 3rd payload invalid -> RejectedMessages metric
tb make spoof-test               # publish to another device's topic -> broker drops the connection
tb make logs                     # tail the ingest Lambda

# Long-running device for a live demo:
tb make env && docker compose up -d simulator && docker compose logs -f simulator
```

Raw archive objects appear under `s3://<raw_bucket>/raw/year=…/hour=…/` after the
60-second Firehose buffer. The dashboard URL is in `terraform output dashboard_url`.

Example API response (truncated):

```json
{
  "device_id": "thermostat-001",
  "current_state": { "last_ts": 1764500000000, "temperature_c": 21.3, "humidity_pct": 44.1,
                     "status": "idle", "firmware": "1.4.2", "received_at": 1764500000123 },
  "history": [ { "ts": 1764500000000, "temperature_c": 21.3, "humidity_pct": 44.1, "status": "idle", "received_at": 1764500000123 } ],
  "history_returned": 5,
  "history_retention_days": 7
}
```

## Destroy

```bash
docker compose down                # stop the simulator, if running
tb make destroy                    # deletes every resource, including bucket contents
tb make clean                      # removes local certs/, plan and build files
```

Then delete the deployer access key and user (commands in
[`docs/aws-account-setup.md`](docs/aws-account-setup.md#teardown)) and check
Billing → Bills a day later.

> `force_destroy_buckets = true` and `table_deletion_protection = false` exist so
> this exercise tears down in one command. Both flip in production.

---

## Optional: custom domains

Devices and the support API can use stable hostnames (for example `mqtt.thermo.example.com`
and `api.thermo.example.com`) instead of the account-specific AWS endpoints, so moving to
another region or account is a DNS change, not a firmware change. DNS can stay at any
provider; records come from `terraform output dns_records`.

1. Set `api_domain_name` and `mqtt_domain_name` in `terraform.tfvars`, run `make apply`,
   create the two ACM validation CNAMEs.
2. When the certificate is `ISSUED`, set `custom_domains_validated = true`, run `make apply`,
   create the `api` and `mqtt` CNAMEs. `api_url` / `iot_endpoint` outputs switch automatically.

The IoT domain configuration takes a couple of minutes to start serving the new certificate.
Details, TLS flow and gotchas: [`docs/dns-and-custom-domains.md`](docs/dns-and-custom-domains.md).

---

## Key design decisions and trade-offs

### Security model

**Devices**
* **Private keys never leave the device side.** `make csr` creates the key and a CSR
  locally; Terraform only sends the CSR (`aws_iot_certificate.csr`) and AWS IoT signs it.
  The key is not in the repo, not in Terraform state, and not in AWS.
* **One fleet policy, scoped per device with policy variables:** a certificate can
  `iot:Connect` only with `clientId == ${iot:Connection.Thing.ThingName}` and only
  while attached to that Thing, and can `iot:Publish` only to
  `telemetry/${iot:Connection.Thing.ThingName}`. No subscribe or receive rights.
* Consequence: **`device_id` is taken from the topic, not the payload.** A compromised
  device cannot write data for another device (`make spoof-test` shows the broker
  dropping the connection).

**Functions**
* One IAM role per function. Ingest can only `PutItem`/`UpdateItem` on the table and
  send to the DLQ. The API function can only `GetItem`/`Query`. The Firehose and IoT
  rule roles are limited to their single stream, bucket and queue, with
  `aws:SourceAccount` / `sts:ExternalId` conditions against confused-deputy attacks.

**People**
* The support API uses **IAM authorization (SigV4)**, not API keys: there is no shared
  secret to leak, access is granted by adding a person to the `*-support` IAM group
  (which allows `execute-api:Invoke` on `GET /devices/*` only), and every call is
  attributable. The caller ARN is in the access log and the Lambda log.
* Terraform runs as a dedicated deployer user whose key is denied from any IP except the
  runner's. The bootstrap ships a **least-privilege deployer policy** (no AdministratorAccess):
  scoped by service, region and the `thermo-` prefix, and able to create only IAM roles that carry
  the `thermo-workload-boundary` permissions boundary, so it cannot escalate to admin. The tested
  environment was first deployed with an IP-restricted admin user; re-running the bootstrap swaps
  it in place. Details: [`docs/iam-least-privilege.md`](docs/iam-least-privilege.md).

**Data**
* S3: public access fully blocked, BucketOwnerEnforced, SSE-S3, versioning,
  TLS-only bucket policy. DynamoDB and SQS: encrypted at rest with AWS-owned keys;
  Firehose: SSE enabled.
* No customer-managed KMS keys: this keeps cost and complexity down. CMKs make sense
  once there is a key-separation or compliance requirement.

### Data model (DynamoDB)

| PK `device_id` | SK `sk` | Purpose |
|---|---|---|
| `thermostat-001` | `STATE` | current state, one item per device |
| `thermostat-001` | `H#1764500000000` | one reading; `expires_at` TTL = ts + 7 days |

* The only read pattern is "one device: state + latest N readings", so it fits one
  partition: one `GetItem` plus one `Query` (descending, `Limit`). There are no scans
  and no GSIs.
* The **state update is conditional** (`last_ts < :ts`), so duplicate QoS 1
  deliveries or out-of-order messages never move the state backwards. History
  writes are idempotent (same key per timestamp), which makes replay safe.
* **TTL** keeps the table bounded: storage is roughly fleet size × readings per
  day × 7, regardless of how long the platform runs. Long-term history lives in S3.
* On-demand capacity: no capacity planning, and it is the cheapest choice at low or
  spiky volume. At large steady volume, provisioned capacity with autoscaling is
  cheaper (see Cost).

### Processing and error handling

* The IoT rule invokes Lambda **asynchronously**. Infrastructure errors (throttling,
  DynamoDB errors) are retried twice by Lambda and then sent to the **DLQ** (14-day
  retention). IoT rule action failures also go to the DLQ (`error_action`).
* **Invalid payloads are not retried.** The handler emits a `RejectedMessages` metric
  (Embedded Metric Format) and returns. Retrying a malformed message cannot succeed,
  and the raw message is already safe in S3.
* Validation covers types, physical ranges, the status enum, and clock skew
  (timestamps more than 5 min in the future or older than the retention window are
  rejected).

### Reliability and recovery

| Failure | Effect | Recovery |
|---|---|---|
| Ingest Lambda bug or outage | State goes stale; raw archive unaffected | Fix, redeploy, `make replay PREFIX=raw/year=…/day=…/` |
| Transient DynamoDB or Lambda errors | Auto-retried; leftovers in DLQ, alarm fires | Inspect with `make dlq`; the message holds the original payload. Replay it or fix the cause. |
| Table deleted or corrupted | — | PITR restore to any second in the last 35 days, then replay from S3 for the gap |
| Objects deleted or overwritten in S3 | — | Bucket versioning: restore the previous version |
| Device offline | Fleet-silent alarm (per platform) | Device reconnects with backoff; QoS 1 resend |
| Firehose or S3 delivery issue | Archive-stale alarm | Firehose retries for 24 h; failed records go to `errors/` |

The archive trails live data by the Firehose buffer (60 s), so a replay restores
everything up to the last delivered batch.

**S3 is the source of truth.** DynamoDB is a derived, rebuildable view.
`scripts/replay-from-s3.py` pushes archived records back through the same ingest
code path.

### Operability: knowing before the customer does

All alarms publish to one SNS topic (email):

* **fleet-silent**: no telemetry processed for 15 min. This catches a dead
  pipeline even when nothing throws an error, which is the failure that per-component
  error alarms miss.
* **dlq-not-empty**, **ingest-errors**, **api-errors**, **ingest-throttles**,
  **rejected-messages**, **api-5xx**, **archive-stale** (Firehose freshness > 15 min).
* One CloudWatch dashboard shows throughput, errors, rejected messages, ingest
  latency p50/p99, DLQ depth, API status codes and archive freshness.
* Structured JSON logs with `device_id` on every line; 14-day retention on all
  log groups.

### Cost

**Idle cost is ~zero by design.** There is no VPC, NAT gateway, VPC endpoint, KMS
CMK, or always-on compute. Every component bills per request or per GB. A demo with
one device publishing every minute costs cents per month. The budget
(`monthly_budget_usd`) emails at 80 % forecast and 100 % actual.

**At fleet scale:** the brief does not size the fleet, so this is an illustrative
assumption: 100,000 devices, one message every 5 min ("every few minutes"), about 864 M
messages/month. Cost is linear, so 10,000 devices is roughly a tenth of this. These are approximate US East list prices, not verified against
current pricing; use the AWS Pricing Calculator before relying on them.

| Component | Driver | ≈ USD / month |
|---|---|---|
| DynamoDB writes | 2 writes per message (history + state), on-demand | 1,080 |
| IoT Core messaging | per message | 860 |
| IoT rules | 1 rule + 2 actions per message | 390 |
| IoT connectivity | per connected minute | 350 |
| Lambda | invocations + ~20 ms arm64 each | 200 |
| Firehose | billed in 5 KB increments per record | 125 |
| S3, CloudWatch, DynamoDB storage | small | < 100 |
| **Total** | | **≈ 3,000 (≈ $0.03 per device per month)** |

Cost grows **linearly with message count**, not with time, because TTL and lifecycle
rules bound storage. The biggest levers, in order:

1. **Batch readings on the device**: for example 3 readings per message every
   15 min. This divides IoT messaging, rules, Lambda and Firehose costs by about 3.
2. **IoT Basic Ingest** (`$aws/rules/<rule>` topics) removes the per-message
   messaging charge (about 30 % of the bill). The policy and topic layout change
   accordingly.
3. **DynamoDB**: switch to provisioned capacity with autoscaling for steady load,
   and/or skip the STATE write when nothing changed.
4. Increase the Firehose buffer to 300 s / 64 MB, and aggregate records.

### What I deliberately left out (and why)

| Left out | Why |
|---|---|
| Remote Terraform state (S3 + locking) | Single operator, short-lived environment, and no secrets in state. First item in Before production. |
| Multiple environments / CI deploy | Out of scope for a 4 h exercise. CI here only runs fmt, validate, tests and a secret scan. |
| Device provisioning at scale (fleet provisioning, JITP) | One or a few simulated devices. Terraform per device does not scale to a real fleet. |
| Commands to devices (shadow, jobs, OTA) | Not required. The policy is publish-only. |
| Per-device "last seen" alarms | The fleet-level silence alarm is the cheap first signal. Per-device staleness belongs in a query or job. |
| AWS IoT logging, CloudTrail data events, GuardDuty | Account-level services with their own cost; listed in Before production. |
| Analytics over the archive (Glue/Athena) | The partitioning (`year=/month=/day=/hour=`) is already Athena-ready. |

---

## Before production

In priority order:

1. **Deploy identity and pipeline.** Replace the IP-restricted deployer user with
   CI/CD using **GitHub OIDC → short-lived IAM role** carrying the same scoped policy and
   boundary. Humans get IAM Identity Center (SSO + MFA), read-only by default.
   Remote state in S3 with native locking, versioning and encryption. Separate
   accounts per environment (AWS Organizations, SCPs).
2. **Device provisioning at scale.** Fleet provisioning by claim or a JITP/JITR flow
   with a manufacturing CA, certificate rotation, and a revocation runbook
   (deactivate the cert, then the Thing). AWS IoT Device Defender audit and
   detect (anomalous message rates, overly permissive policies).
3. **Protection against loss and abuse.** Table deletion protection on, bucket
   `force_destroy` off, S3 Object Lock (governance mode) on the raw archive,
   AWS Backup with a cross-region/account copy of the table, CloudTrail (management
   + S3/DynamoDB data events) and GuardDuty.
4. **Observability depth.** AWS IoT Core logs (connect/disconnect/auth failures),
   per-device last-seen detection, X-Ray tracing, alarms routed to on-call
   (PagerDuty/Opsgenie) with runbooks linked from each alarm, and an SLO on
   "reading visible in the API within N seconds".
5. **Scale and cost.** Device-side batching, Basic Ingest, DynamoDB provisioned
   capacity with autoscaling, a load test at 10× expected peak, a check of account
   quotas (Lambda concurrency, IoT publish/connect rates), and reserved concurrency
   for ingest.
6. **API hardening.** Private API (VPC endpoint) or IAM Identity Center–backed
   access only, pagination for history, and AWS WAF if the API is ever exposed
   beyond IAM.
7. **Data governance.** Decide the retention policy with legal/privacy
   (telemetry can reveal occupancy), add customer-managed KMS keys if required, and
   document the data classification.

<br>

:wq!
