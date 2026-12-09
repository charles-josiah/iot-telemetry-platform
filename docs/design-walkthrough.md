# Design walkthrough

The defense session in writing: the path of one message through the platform, why each
service was chosen over its alternatives, the "what if" scenarios, and the known limitations.
Deploy steps and full detail are in the [README](../README.md); the live test run is in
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

## 3. What if…

**A device is compromised?** Set its certificate INACTIVE (effective on the next connection),
then revoke it and remove the Thing. Its data stays in S3 for forensics. At scale: IoT Device
Defender for abnormal message rates.

**The Lambda fails three times?** The rule invokes it asynchronously; Lambda retries twice within a
one-hour max event age, then sends the event with its original payload to the SQS DLQ (14 days) and
the `dlq-not-empty` alarm fires. The raw message is in S3 regardless. Recovery: fix, redeploy,
redrive the DLQ or replay that hour from S3.

**Messages arrive twice or out of order?** QoS 1 is at-least-once. History is keyed by timestamp,
so a duplicate overwrites itself; STATE only moves forward (`last_ts < :ts`). Replay is therefore
safe to repeat.

**A device clock is wrong?** Readings more than 5 minutes in the future or older than the retention
window are rejected and counted; `received_at` keeps a trusted time for skew analysis.

**The table is deleted or corrupted?** Point-in-time recovery to any second in the last 35 days,
then replay the gap from S3. Tested: state deleted, API returned 404, replay, API returned 200.

**The fleet grows 10x or 100x?** Cost is linear in messages: about $0.03 per device per month at one
message every 5 minutes (the brief does not size the fleet; this is an assumption). Levers:
batch readings on the device, IoT Basic Ingest (removes the messaging charge), DynamoDB provisioned
capacity, larger Firehose buffers. What breaks first is account quotas (IoT connect/publish rates,
Lambda concurrency), not the design: load-test at 10x peak and raise them.

**A region goes down?** Single-region today; data survives within the region. DR path: devices
already use a custom MQTT hostname, so they can move by DNS; register the certificates in a second
region, DynamoDB global tables or restore, S3 replication, sized by an RTO/RPO target.

**Who can deploy, and can the deployer escalate?** The environment used for the tests was deployed
by an IAM user with AdministratorAccess, restricted to the runner's IP. The repository now ships the
least-privilege replacement: a deployer policy scoped by service, region and the `thermo-` prefix
that can only create roles carrying a permissions boundary it cannot remove or edit. Re-running the
bootstrap script swaps the policies in place ([iam-least-privilege.md](iam-least-privilege.md)).

**How do you know something is wrong before a customer does?** The fleet-silent alarm catches a dead
pipeline even when nothing throws an error; DLQ depth, Lambda errors and throttles, API 5xx, rejected
payloads and archive freshness cover the rest, all on one dashboard.

**How would it evolve?** Commands with Device Shadow, firmware updates with IoT Jobs, fleet
analytics with Athena over the partitioned archive, per-device last-seen detection, multi-tenancy
by customer in the key and the policy.

## 4. Known limitations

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
