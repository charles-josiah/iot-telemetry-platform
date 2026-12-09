# IAM: least privilege for people, the deployer, workloads and devices

Every identity in the platform gets only what its job needs. The deployer that runs
Terraform has no AdministratorAccess: it is scoped by service, region and resource-name
prefix, and it can only create roles that carry a permissions boundary.

## Identities at a glance

| Identity | Type | Can do | Defined in |
|---|---|---|---|
| root | AWS account root | bootstrap only, MFA, no access keys | manual |
| console user | IAM user, console + MFA | `ReadOnlyAccess`: look, never change | manual ([aws-account-setup.md](aws-account-setup.md)) |
| `thermo-deployer` | IAM user, access key | the `thermo-deployer` policy below, only from the runner's IP | `scripts/bootstrap-deployer.sh` |
| workload roles (`thermo-dev-ingest`, `-api`, `-firehose`, `-iot-rule`) | IAM roles | their own inline policy, **capped by** `thermo-workload-boundary` | Terraform |
| support engineers | IAM group `thermo-dev-support` | `execute-api:Invoke` on `GET /devices/*` only | Terraform (`infra/api.tf`) |
| devices | X.509 certificate + IoT policy | connect as their own Thing, publish to their own topic | Terraform (`infra/iot.tf`) |

## The deployer policy (`bootstrap/deployer-policy.json`)

Rendered by the bootstrap script with the account id, region and prefix. Validated with
IAM Access Analyzer (`validate-policy`: 0 findings). About 5.5 KB of the 6 KB managed-policy limit.

| Area | What it allows | Scope |
|---|---|---|
| Project resources | DynamoDB, Lambda, SQS, SNS, Firehose, S3, CloudWatch Logs | names starting with `thermo-`, region `us-east-2` |
| IoT | Things, certificates, the fleet policy, the topic rule, the domain configuration | `policy/thermo-*`, `rule/thermo_*`, `domainconfiguration/thermo-*`, things and certs in the region |
| Monitoring | alarms and the dashboard | `alarm:thermo-*`, `dashboard/thermo-*` |
| API Gateway | HTTP API and custom domain | `/apis`, `/domainnames`, `/tags` in the region (API ids are random, so no name scoping) |
| ACM, budgets | the custom-domain certificate; the project budget | region; `budget/thermo-*` |
| Discovery | describe/list calls that only accept `*` (IoT endpoint, alarm history, log deliveries) | `aws:RequestedRegion = us-east-2` |
| Support API | `execute-api:Invoke` on `GET /devices/*` | used by `make query` |

### IAM, where privilege escalation hides

A deployer that can create roles and pass them could create an admin role and hand it to a
Lambda. Five rules close that path:

1. **Roles only with the boundary.** `iam:CreateRole` and `iam:PutRolePolicy` are allowed only
   on `role/thermo-*` and only when `iam:PermissionsBoundary` equals `thermo-workload-boundary`.
   Whatever inline policy Terraform writes, a role can never exceed the boundary.
2. **The boundary cannot be removed or edited.** Explicit denies on
   `iam:DeleteRolePermissionsBoundary` and on new versions or deletion of the boundary and of the
   deployer policy itself.
3. **PassRole is narrow.** Only `role/thermo-*`, and only to `lambda`, `iot` and `firehose`.
4. **No managed policies on roles.** `iam:AttachRolePolicy` is not granted at all, so
   `AdministratorAccess` cannot be attached to a role.
5. **The support group gets only its own policy.** `iam:AttachGroupPolicy` is conditioned on
   `iam:PolicyARN` matching `policy/thermo-*-support-api-invoke`. The deployer has no
   `iam:*User*` or `AddUserToGroup` permission, so it cannot change itself or join the group.

### The workload boundary (`bootstrap/workload-boundary.json`)

The maximum any workload role may ever do, whatever its inline policy says:

| Allowed | Resource |
|---|---|
| `logs:CreateLogStream`, `logs:PutLogEvents` | `/aws/lambda/thermo-*`, `/aws/kinesisfirehose/thermo-*` |
| `dynamodb:GetItem`, `Query`, `PutItem`, `UpdateItem` | `table/thermo-*` |
| `sqs:SendMessage` | `thermo-*` queues |
| `firehose:PutRecord`, `PutRecordBatch` | `deliverystream/thermo-*` |
| S3 object write and list (Firehose delivery) | `thermo-*` buckets |

Each role's inline policy is narrower still, for example the API role only has `GetItem` and `Query` on one table.
Effective permissions = inline policy ∩ boundary.

## Setup and migration

```bash
# CloudShell, as an administrator (once; re-run after editing the JSON files)
git clone https://github.com/charles-josiah/iot-telemetry-platform.git && cd iot-telemetry-platform
./scripts/bootstrap-deployer.sh <RUNNER_IP>/32
```

The script creates or updates both policies, attaches `thermo-deployer` to the user, **detaches
`AdministratorAccess` if an earlier bootstrap had attached it**, and sets the IP deny.

Terraform attaches the boundary to every role (`use_permissions_boundary = true` by default).
On an existing stack the first `make apply` after the bootstrap updates the four roles in
place: the deployer is allowed to add the boundary, never to remove it.

> **DNS is a manual step.** The custom domain used here is not hosted in Route 53 (its DNS is at an
> external provider without an API on the plan in use), so Terraform cannot create the records and
> the deployer policy grants no `route53:*` permission. The four CNAMEs (two ACM validations,
> `mqtt.<zone>`, `api.<zone>`) are created by hand from `terraform output dns_records`; see
> [dns-and-custom-domains.md](dns-and-custom-domains.md). Only `api.<zone>` changes after a full
> destroy and apply. With the zone in Route 53, the records would move into Terraform and the
> policy would gain `route53:ChangeResourceRecordSets` scoped to that one hosted zone.

## Trade-offs

- **Service wildcards on project resources** (`dynamodb:*` on `table/thermo-*`). The scope is the
  name prefix, not each API call: an exhaustive action list is brittle across provider versions.
  The boundary keeps the workloads tight regardless.
- **API Gateway and certificates are scoped by region only**, because their ids are random.
- **Still an IAM user with an access key.** The policy is now least privilege, but the credential
  is long-lived. Before production: a CI role assumed through GitHub OIDC, with the same policy
  and boundary.

<br>

:wq!
