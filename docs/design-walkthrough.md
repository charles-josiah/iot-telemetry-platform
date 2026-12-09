# Design walkthrough

The defense session in writing. It covers the walkthrough (how the environment was built, the path
of one message, why each service) and the technical deep dive: code map, decisions and what-if
scenarios on security, cost at scale, failure and recovery, day-to-day operations and evolution,
and the known limitations. Deploy steps are in the [README](../README.md); the live test run is in
[test-evidence.md](test-evidence.md).

## 0. How the environment was built, and why

The brief asks for a platform someone else can deploy and destroy from the README, at a cost of a
few dollars, with no manual changes. Each choice below follows from that.

| Decision | Why |
|---|---|
| **Terraform**, one file per concern | The most widely used IaC tool; plan before apply; readable by any reviewer. Files map to components (`iot.tf`, `archive.tf`, `api.tf`…) |
| **Region us-east-2 (Ohio)** | Every service used is available; pricing equal to us-east-1; a region not shared with other workloads in the account |
| **Separate identities from day one** | Root only for bootstrap (MFA, no keys); a read-only console user to look, never change; a dedicated programmatic deployer for Terraform. Nothing is created by hand except the deployer itself, which Terraform needs to exist first |
| **Deployer key usable only from one IP** | The key lives on a single runner host and an IAM deny refuses it from any other source IP, so a leaked key is useless elsewhere |
| **A runner host + toolbox container** instead of a laptop | Terraform, AWS CLI and Python pinned in one image (Terraform checksum-verified); same result on any machine with Docker; credentials mounted read-only, never in the image or the repo; the host stays clean ([toolbox.md](toolbox.md)) |
| **Simulator as a long-running container without AWS credentials** | It behaves like a real device: it only holds its X.509 certificate. Running 24/7 it keeps live traffic for the demo and the fleet-silent alarm green |
| **Device keys generated locally, only the CSR to AWS** | No private key in the repo, the Terraform state or AWS; the same flow a factory would use with a secure element |
| **Local Terraform state** | One operator, short-lived environment, no secrets in it. Remote state with locking is the first Before production item |
| **Budget alerts before anything else** | An account-wide $5 budget plus the project budget, e-mailed at 80% forecast and 100% actual, so a mistake costs cents, not dollars |
| **Optional custom domains** | Devices point to a name we own, so a region or account move is a DNS change, not a firmware change ([dns-and-custom-domains.md](dns-and-custom-domains.md)) |
| **Everything validated live** | Each requirement was exercised against the real deployment, including failure and recovery, and the logs kept ([test-evidence.md](test-evidence.md)) |
| **Destroy in one command** | `force_destroy` on the bucket and no deletion protection, on purpose for an exercise; both flip in production |

## Architecture at a glance

```mermaid
flowchart LR
    D["Thermostat<br/>X.509 cert + key"] -->|"MQTT / mutual TLS :8883"| I["AWS IoT Core<br/>per-device policy"]
    I --> R{{"IoT rule<br/>device_id = topic(2)<br/>received_at = broker time"}}
    R -->|async invoke| L["Lambda ingest<br/>validate + write"]
    L --> T[("DynamoDB<br/>STATE + history (TTL 7 d)")]
    R --> F["Firehose<br/>60 s buffer, gzip"]
    F --> S[("S3 raw archive<br/>source of truth")]
    R -.->|action error| Q[["SQS DLQ"]]
    L -.->|after 2 retries| Q
    U["Support engineer<br/>IAM / SigV4"] --> A["API Gateway HTTP<br/>GET /devices/{id}"]
    A --> LA["Lambda api<br/>read-only"]
    LA --> T
    S -.->|replay| L
```

Two independent paths leave the rule: processing (Lambda → DynamoDB) and archive (Firehose → S3).
The support API only reads. The dotted lines are failure handling and recovery.

## 1. The path of one message

1. **Device identity.** Each thermostat has its own X.509 certificate. The private key is
   generated on the device side and only the CSR goes to AWS, so the key never exists in the
   repository, in Terraform state or in AWS. One certificate per device means the broker never
   accepts an anonymous or shared identity, and a compromised device is revoked on its own.
   This decision comes from a lab I built and ran with my students as a Cryptography and Network
   Security instructor:
   [Workshop 04: interception and data-injection attacks on unencrypted MQTT (IoT)](https://github.com/charles-josiah/Aulas/blob/master/2026-07-Lab-Cripto-e-SegRedes/Workshops/04-Captura_de_Tr%C3%A1fego_MQTT.md).
   In it, students run a Mosquitto broker without TLS, capture the username/password from the
   CONNECT packet and the application token from the JSON payload in clear text with
   tcpdump/tshark, then inject false sensor readings until the monitoring dashboard shows a
   critical temperature that does not exist. The workshop closes with the mitigations: TLS on
   port 8883, per-topic ACLs and validation of the message origin. This platform applies all
   three: mutual TLS is mandatory, there is no shared password or token to sniff (each device
   proves its identity with its own certificate), the IoT policy is a per-device topic ACL, and
   the origin (`device_id`) is taken from the authenticated topic, never from the payload.
2. **IoT Core.** MQTT over mutual TLS. One fleet policy uses the Thing name as a variable: a
   certificate can only connect with its own client id and publish to `telemetry/<thing-name>`.
   Publishing to another device's topic makes the broker close the connection (tested).
3. **IoT rule.** Adds `device_id` from the **topic**, not the payload: the topic is enforced by
   the policy and bound to the certificate, the payload is written by the device and could claim
   any identity. Adds the broker timestamp `received_at`: device clocks drift or can be
   manipulated, so both times are kept. Fans out to **two independent paths**: processing and
   archive. Rule-action failures go to a dead-letter queue.
4. **Processing.** Lambda validates types, ranges, status and clock skew. One STATE item per
   device is updated only when the reading is newer; every reading is also stored as history
   with a 7-day TTL. Invalid payloads become a metric and are not retried.
5. **Archive.** Firehose buffers, compresses and writes every raw message to S3 by hour. If the
   Lambda breaks nothing is lost: S3 is the source of truth and DynamoDB can be rebuilt by replay.
6. **Support API.** `GET /devices/{id}` on an HTTP API with IAM authorization: signed,
   attributable calls, access granted through a support group.
7. **Operations.** Eight alarms to e-mail, including fleet-silent (no telemetry for 15 minutes).
8. **Cost.** No idle cost; billing is per message, so cost grows linearly with the fleet.

## 2. Why these services

Every component is serverless and billed per request: no VPC, NAT gateway or instance running
idle. Each one maps to one requirement of the brief.

| Service | Job | Why it fits | Rejected alternatives |
|---|---|---|---|
| **AWS IoT Core** | Device ingestion | Managed MQTT broker with per-device X.509 identity, policy variables and a rules engine that routes without servers | Self-hosted broker (Mosquitto/EMQX on EC2): we would own TLS, auth, scaling and patching |
| **Lambda** | Validate and store each reading | Invoked directly by the IoT rule; scales from 1 to 100,000 devices with the same code; zero cost when idle; built-in retries and DLQ | EC2/ECS: always-on servers for millisecond work. Kinesis Data Streams + consumer: shard cost before thousands of msg/s justify it |
| **DynamoDB** | Current state + recent history | The only query is a key lookup per device: one `GetItem` + one `Query`, single-digit ms. Conditional writes keep state correct under duplicates and reordering. TTL bounds storage. On-demand, PITR | RDS/Aurora: always-on instance, connection handling from Lambda, relational schema for a key-value access. Time-series stores: strong for fleet-wide aggregation, which the brief does not ask for |
| **Firehose → S3** | Raw archive | Batches and gzips thousands of messages per object, so cost follows GB, not message count. Independent of processing. S3: 11 nines durability, versioning, lifecycle to Glacier IR; hourly partitions ready for Athena | IoT rule S3 action: one PUT per message (about $4,300/month in requests alone at 100k devices) and millions of tiny objects. Lambda writing to S3: couples the archive to processing |
| **API Gateway HTTP API + IAM** | Internal support API | Cheaper and simpler than REST APIs (about $1 vs $3.50 per million calls), supports IAM: SigV4-signed, per-person, attributable calls; throttling and access logs built in | API keys: a shared secret that identifies no one. Cognito: built for external users. REST API: only needed for a private endpoint, usage plans or WAF (Before production) |
| **CloudWatch + SNS** | Alarms, dashboard, e-mail | Native metrics for every service above plus one custom metric via Embedded Metric Format, no agent | Third-party monitoring: another system and credential for the same signals |

## 3. Code map

What each file creates and the line that matters in it.

| File | Creates | What to look at |
|---|---|---|
| `infra/providers.tf` | provider, default tags, locals | Tags on every resource (Project, Environment, ManagedBy); the boundary ARN; IoT rule names need underscores |
| `infra/iot.tf` | Things, certificates from CSR, fleet policy, topic rule | `$${iot:Connection.Thing.ThingName}` (`$$` escapes Terraform interpolation); `IsAttached` blocks detached certificates; `topic(2) AS device_id`; `error_action` to SQS |
| `infra/lambda_ingest.tf` | ingest Lambda, role, DLQ | Async invoke: 2 retries, 1 h max event age, then `on_failure` to the DLQ; the role can only `PutItem`/`UpdateItem` on one table |
| `infra/dynamodb.tf` | table | PK `device_id`, SK `sk`; on-demand; TTL on `expires_at`; PITR |
| `infra/archive.tf` | S3 bucket + Firehose | Public access blocked, SSE-S3, versioning, TLS-only policy; lifecycle 90 d → Glacier IR, 365 d expiry; `year=/month=/day=/hour=` prefix; 60 s / 5 MB buffer, gzip |
| `infra/api.tf` | HTTP API, API Lambda, support group | `authorization_type = "AWS_IAM"`; throttling 10 rps / burst 20; access log with the caller ARN; the group can only invoke `GET /devices/*` |
| `infra/monitoring.tf` | SNS, 8 alarms, dashboard | Fleet-silent uses `treat_missing_data = "breaching"` (no data = alarm); SNS without the AWS-managed KMS key, which CloudWatch cannot publish to |
| `infra/domain.tf` | ACM + custom domains | Two phases because validation depends on external DNS |
| `infra/budget.tf` | budget | Forecast alert at 80 %, actual at 100 % |
| `src/ingest/handler.py` | validation and writes | `parse_reading` (types, ranges, enum, clock skew); invalid → EMF metric, not retried; `last_ts < :ts` condition |
| `src/api/handler.py` | lookups | Device-id regex; `limit` clamped 1–500; `GetItem` + descending `Query` inside the retention window; logs the caller ARN |
| `simulator/simulator.py` | device | `client_id` = Thing name; waits for CONNACK before publishing; QoS 1; `--invalid-every`, `--spoof-as` |
| `scripts/` | CSR, certs, SigV4 client, replay, bootstrap | Replay is idempotent; the bootstrap is the only resource outside Terraform |
| `bootstrap/` | deployer policy, workload boundary | Templates rendered by the bootstrap; validated with IAM Access Analyzer |
| `Dockerfile`, `tb`, compose | toolbox | Terraform checksum-verified; runs as the host UID; credentials read-only; simulator without AWS credentials |

### DynamoDB key model

One table, one partition per device, two kinds of item:

| `device_id` (PK) | `sk` (SK) | Attributes | Lifetime |
|---|---|---|---|
| `thermostat-001` | `STATE` | `last_ts`, `received_at`, `temperature_c`, `humidity_pct`, `status`, `firmware` | permanent, one per device |
| `thermostat-001` | `H#1796080208829` | `ts`, `received_at`, `temperature_c`, `humidity_pct`, `status`, `expires_at` | TTL: `expires_at` = ts + 7 days |

- The history key is `H#` + the device timestamp in **epoch milliseconds, zero-padded to 13 digits**.
  As a string it sorts exactly like the number, so a descending `Query` on `sk` returns the newest
  readings first, and a `between` on two keys selects a time window (the API asks only for the last
  7 days, because TTL deletes expired items lazily, sometimes days later).
- Same device + same timestamp = same key, so a duplicate MQTT delivery overwrites itself (idempotent).
- **STATE uses a conditional update:** `SET … ` with `ConditionExpression: attribute_not_exists(last_ts)
  OR last_ts < :ts`. DynamoDB evaluates the condition and applies the write **atomically on the item**.
  If two Lambda invocations for the same device race (async invocations are not ordered), each write is
  checked against the value actually stored at that instant: the newer reading always wins, an older one
  fails the condition (`ConditionalCheckFailedException`, logged as `stale`) and leaves STATE untouched.
  No locks, no read-before-write, no lost update. History is written for both readings either way.

## 4. Deep dive: decisions and what-if scenarios

### Security

**Why generate the key locally instead of letting AWS create the certificate?** Without a CSR, AWS
returns the private key and Terraform stores it in state in plain text. With a CSR the key never
leaves the machine that made it. In a factory it would be generated inside the device's secure element.

**How is a device stopped from writing data as another device?** Two layers: the policy only lets a
certificate connect with its own Thing name and publish to its own topic, and the rule takes
`device_id` from that topic, never from the payload. Tested: publishing to another device's topic
makes the broker close the connection.

**A device is compromised.** Set its certificate INACTIVE (effective on the next connection), then
revoke it and remove the Thing; its data stays in S3 for forensics. At scale, IoT Device Defender
detects abnormal message rates and audits policies.

**How are secrets handled?** None in the repository: `.gitignore` blocks certificates, keys, tfvars
and state, and CI runs gitleaks. The deployer key lives only on the runner host, mounted read-only
into the container. The simulator gets only its device certificate, never AWS credentials.

**Does the deployer need admin? Can it escalate?** The tested environment was deployed by an IAM user
with AdministratorAccess, restricted to the runner's IP. The repository ships the replacement: a
policy scoped by service, region and the `thermo-` prefix that can only create roles carrying a
permissions boundary it cannot remove or edit, pass roles only to Lambda, IoT and Firehose, and never
attach managed policies to roles ([iam-least-privilege.md](iam-least-privilege.md)). What remains is
the long-lived key: in production, a CI role through GitHub OIDC.

**Why IAM auth on the API instead of an API key or Cognito?** An API key is a shared secret that
cannot tell who called. IAM gives per-person access through a group, signed requests and an audit
trail. Cognito fits external users; support staff would come through IAM Identity Center.

### Cost at scale

**What drives cost and how does it grow?** Cost is linear in messages, not time. Per message: IoT
messaging, one rule plus two actions, one Lambda invocation, two DynamoDB writes, Firehose. At one
message every 5 minutes it is about $0.03 per device per month; DynamoDB writes are the largest
line. Storage is bounded by TTL and S3 lifecycle. The brief does not size the fleet; 100,000 devices
in the README is an illustrative assumption.

**How would you cut cost at 10x?** Batch several readings per message on the device; IoT Basic
Ingest removes the messaging charge (about 30 % of the bill); DynamoDB provisioned capacity with
autoscaling, or skip the STATE write when nothing changed; larger Firehose buffers.

**What breaks first at 1 million devices?** Account quotas, not the design: IoT connect and publish
rates, Lambda concurrency (about 3,300 messages/s at 20–30 ms each is roughly 100 concurrent
executions, but new accounts start low). Load-test at 10x peak, raise quotas, reserve concurrency
for ingest.

### Failure and recovery

**The Lambda fails three times.** Lambda retries the async event twice within a one-hour max event
age, then sends it with its original payload to the SQS DLQ (14 days) and `dlq-not-empty` fires. The
raw message is in S3 regardless. Recovery: fix, redeploy, redrive the DLQ or replay that hour from S3.

**An invalid payload.** Not retried, because it can never succeed: a `RejectedMessages` metric with
the reason, an alarm, and the raw copy in S3 for analysis.

**Duplicates or out-of-order messages.** QoS 1 is at-least-once. History is keyed by timestamp, so a
duplicate overwrites itself; STATE only moves forward (`last_ts < :ts`). Replay is safe to repeat.

**A device clock is wrong.** Readings more than 5 minutes in the future or older than the retention
window are rejected and counted; `received_at` is a trusted reference for skew.

**The table is deleted or corrupted.** Point-in-time recovery to any second in the last 35 days, then
replay the gap from S3. Tested: state deleted → API 404 → replay → API 200.

**A region goes down.** Single-region today; data survives within the region. DR path: devices
already use a custom MQTT hostname, so they move by DNS; register the certificates in a second
region, DynamoDB global tables or restore, S3 replication, sized by an RTO/RPO target.

### Day-to-day operations

**How do you know before a customer does?** Eight alarms to e-mail. Fleet-silent (no telemetry for
15 minutes) catches a dead pipeline even when nothing throws an error; DLQ depth, Lambda errors and
throttles, API 5xx, rejected payloads and archive freshness cover the rest, on one dashboard.

**Doesn't the fleet-silent alarm cause false positives?** It can, by design: with
`treat_missing_data = "breaching"`, no data counts as an alarm, so it also fires during planned
maintenance, a deliberate shutdown of the simulator, or quiet hours in a small fleet. Ways to handle it:
- **Maintenance window:** `aws cloudwatch disable-alarm-actions --alarm-names thermo-dev-fleet-silent`
  before, `enable-alarm-actions` after. The alarm still evaluates; it just doesn't notify. In production,
  wrap this in the change procedure (or a composite alarm gated by a maintenance flag).
- **Window length:** `fleet_silence_minutes` (default 15) sets the evaluation window; a fleet that
  legitimately goes quiet needs a longer one.
- **Fewer flaps:** require M of N periods (`datapoints_to_alarm`) instead of every period.
- **At real scale:** "zero messages" is too coarse. Alarm on a drop against the expected rate
  (CloudWatch anomaly detection on invocations) and add per-device last-seen detection, so one region
  or customer going dark is visible even while the fleet total looks healthy.

**Onboarding a device.** CSR, add it to `device_ids`, apply (4 resources), fetch the certificate:
done live with thermostat-002 ([add-device.md](add-device.md)). At scale, fleet provisioning.

**Deploying a change safely.** `make plan`, read it, apply; Lambda code is hashed, so only real
changes redeploy. In production, CI plans on the pull request and applies on merge, one account
per environment.

**Where Terraform state lives.** Locally on the runner (one operator, short-lived, no secrets in it).
In production, an S3 backend with native locking, versioning and encryption.

### Evolution

**How would the design evolve?** Commands with Device Shadow, firmware updates with IoT Jobs, fleet
analytics with Athena over the partitioned archive, per-device last-seen detection, multi-tenancy by
customer in the key and the policy.

**Why DynamoDB and not a time-series database?** The only query asked for is one device's state plus
recent history, a key-value pattern. Fleet-wide aggregation would point to Athena on S3 or a
time-series store.

**Why an HTTP API and not a REST API?** Cheaper and simpler, with IAM auth. A REST API would be needed
for a private endpoint, usage plans or request validation; if the API must not be reachable from the
internet at all, that is the switch.

## 5. Known limitations

| Limitation | Fix before production |
|---|---|
| Deployer uses a long-lived access key (IP-restricted; least-privilege policy ready to swap in) | CI role through GitHub OIDC with the scoped policy and boundary |
| Local Terraform state on the runner | S3 backend with native locking, versioning, encryption |
| Custom-domain DNS records created manually | Route 53 or a delegated subdomain |
| AWS default endpoints still reachable next to the custom domains | `disable_execute_api_endpoint`; devices on the custom name only |
| Single region | DR design driven by RTO/RPO |
| Fleet-level silence alarm only | Per-device last-seen job |
| Devices onboarded through Terraform | Fleet provisioning / JITP with a manufacturing CA |
| No IoT Core logs, X-Ray or GuardDuty | Items 3–4 of Before production |

<br>

:wq!
