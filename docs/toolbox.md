# Toolbox container and `./tb`

All tooling (Terraform, AWS CLI, Python dependencies) runs inside a versioned container.
The host only needs Docker.

## What `./tb` is

`tb` is short for *toolbox*: a 6-line wrapper at the repository root.

```bash
export HOST_UID="$(id -u)" HOST_GID="$(id -g)"
exec docker compose run --rm toolbox "$@"
```

Any command after it runs inside the `toolbox` service:

```bash
./tb make apply
./tb aws sts get-caller-identity
./tb terraform -chdir=infra output
./tb                                  # interactive shell
```

## Image contents (`Dockerfile`)

| Tool | Version | Notes |
|---|---|---|
| Base | `python:3.13-slim-bookworm` | multi-arch (amd64 / arm64) |
| Terraform | 1.13.4 | downloaded and **SHA-256 verified** against HashiCorp's checksums |
| AWS CLI | v2 | official installer, architecture detected at build time |
| Python deps | `requirements.txt` | `paho-mqtt`, `boto3`, `pytest` |
| Utilities | git, make, openssl, jq, curl, unzip | |

Provider versions are pinned by `infra/.terraform.lock.hcl` (hashes for linux/darwin, amd64/arm64).

## How it came about

1. The platform is operated from a small always-on Linux VM instead of a laptop. Installing
   Terraform, the AWS CLI and Python packages directly on that shared host would mix this
   project's tooling with everything else running there.
2. Everything was packaged into one image instead.
3. First run: the image user is UID 1000 but the host user was UID 1001, so creating
   `certs/` and `infra/.terraform/` in the bind-mounted repo failed with *permission denied*.
   `./tb` fixes it by running the container **as the caller's UID/GID**, so files it creates
   (Terraform state, device keys and certificates) stay owned by the host user.
4. It also shortens `docker compose run --rm toolbox make apply` to `./tb make apply`.

## Why a helper container

| Reason | Detail |
|---|---|
| Reproducibility | Same tool and provider versions on any machine with Docker: a reviewer runs the same commands and gets the same result. |
| Clean host | Nothing but Docker installed on the host; no version conflicts with other workloads. |
| Credentials isolated | AWS credentials live in `~/.aws-thermo` (outside the repo, `chmod 600`), mounted **read-only** at `/home/ops/.aws`. They are never in the image or the repo. |
| Least privilege for the simulator | The `simulator` service uses the same image but mounts **only** `simulator/` and `certs/`, read-only, and **no AWS credentials**: like a real device, it only has its X.509 certificate. |
| Long-running demo traffic | `docker compose up -d simulator` publishes every 60 s with `restart: unless-stopped`, which keeps the fleet-silent alarm green and the dashboard alive. |
| Multi-architecture | The same Dockerfile builds on arm64 VMs and on amd64 laptops/CI. |

## Services (`docker-compose.yml`)

| Service | Mounts | Purpose |
|---|---|---|
| `toolbox` | repo (rw), `~/.aws-thermo` (ro) | deploy, operate, test, destroy |
| `simulator` | `simulator/` (ro), `certs/` (ro) | device publishing 24/7 |

`make env` writes `.env` (git-ignored) with `IOT_ENDPOINT`, `THING_NAME`, `HOST_UID`, `HOST_GID`
for the simulator service.

## Trade-offs

- Each `./tb` call starts a fresh container: about 1 s overhead, plus the "Container … Created" lines.
- Running without the container is supported: create a venv, `pip install -r requirements.txt`,
  install Terraform and the AWS CLI, then use `make` directly (see README → Deploy).

## Typical commands

```bash
docker compose build                       # once, or after Dockerfile/requirements changes
./tb make help                             # list targets
./tb make apply && ./tb make certs
./tb make env && docker compose up -d simulator
docker compose logs -f simulator
docker compose stop simulator              # before a manual make simulate for the same device
```
See [`runner-host.md`](runner-host.md) for preparing the host and credentials.

<br>

:wq!
