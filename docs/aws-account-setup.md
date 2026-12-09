# AWS account setup (one-time bootstrap)

The platform itself is 100 % Terraform. The identities below are created once,
by hand, because Terraform needs an identity to run as.

| Identity | Type | Used for | Rights |
|---|---|---|---|
| root | root user | bootstrap only, then locked away | — |
| `console-readonly` | IAM user, console only, MFA | demo / reading the console | `ReadOnlyAccess` (no manual changes possible) |
| `thermo-deployer` | IAM user, access key only | Terraform + tooling from the runner host | least-privilege `thermo-deployer` policy **+ deny from any IP except the runner** ([iam-least-privilege.md](iam-least-privilege.md)) |

## 1. Secure the root user

1. Sign in as root → **IAM → Security credentials** → assign an **MFA device**.
2. Confirm there are **no root access keys**.
3. Billing → **Billing preferences**: enable Free Tier usage alerts.

## 2. Console user for the demo (read-only)

IAM → Users → **Create user** `console-readonly`:

* Provide console access, custom password.
* Permissions: attach **ReadOnlyAccess** and **IAMUserChangePassword**.
* After first login: assign an **MFA device**.

Read-only on purpose: the console is for looking. Every change goes through Terraform.

## 3. Deployer user (programmatic, IP-restricted)

Get the public egress IP of the machine that will run Terraform:

```bash
curl -s https://checkip.amazonaws.com          # run on the runner host
```

Open **CloudShell** (as root, this one time) and run the bootstrap script from this repo:

```bash
git clone https://github.com/charles-josiah/iot-telemetry-platform.git && cd iot-telemetry-platform
./scripts/bootstrap-deployer.sh <RUNNER_IP>/32
aws iam create-access-key --user-name thermo-deployer
```

Copy the `AccessKeyId` / `SecretAccessKey` **directly to the runner host** (see
[`runner-host.md`](runner-host.md)). Do not paste them anywhere else, and never into the repo.

Verify on the runner:

```bash
docker compose run --rm toolbox aws sts get-caller-identity
```

From any other IP, the same key gets `AccessDenied` on every call.

> The deployer policy is scoped by service, region and the `thermo-` prefix, and it can only create
> roles that carry the `thermo-workload-boundary` permissions boundary. Details:
> [iam-least-privilege.md](iam-least-privilege.md). The remaining trade-off is the long-lived access
> key (README → Before production #1).

## Teardown

After `make destroy`:

```bash
# CloudShell, as root or an admin
aws iam list-access-keys --user-name thermo-deployer
aws iam delete-access-key --user-name thermo-deployer --access-key-id <AKIA...>
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
aws iam delete-user-policy --user-name thermo-deployer --policy-name deny-outside-allowed-ips
aws iam detach-user-policy --user-name thermo-deployer --policy-arn arn:aws:iam::$ACCOUNT_ID:policy/thermo-deployer
aws iam delete-user --user-name thermo-deployer
for p in thermo-deployer thermo-workload-boundary; do
  for v in $(aws iam list-policy-versions --policy-arn arn:aws:iam::$ACCOUNT_ID:policy/$p --query 'Versions[?!IsDefaultVersion].VersionId' --output text); do
    aws iam delete-policy-version --policy-arn arn:aws:iam::$ACCOUNT_ID:policy/$p --version-id $v; done
  aws iam delete-policy --policy-arn arn:aws:iam::$ACCOUNT_ID:policy/$p
done
```

On the runner host: `shred -u ~/.aws-thermo/credentials`.

<br>

:wq!
