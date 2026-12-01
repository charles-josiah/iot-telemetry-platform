# Running the tooling from a runner host (Docker)

I operate the platform from a small always-on Linux VM (Ubuntu 24.04, arm64).
The toolbox image contains Terraform, AWS CLI v2 and the Python dependencies, so
the host only needs Docker. The same container also runs the device simulator 24/7
for the live demo.

## Credentials (outside the repo, read-only mount)

```bash
install -d -m 700 ~/.aws-thermo
cat > ~/.aws-thermo/credentials <<'EOF'
[thermo]
aws_access_key_id = AKIA...
aws_secret_access_key = ...
EOF
cat > ~/.aws-thermo/config <<'EOF'
[profile thermo]
region = us-east-2
output = json
EOF
chmod 600 ~/.aws-thermo/*
```

`docker-compose.yml` mounts this directory read-only at `/home/ops/.aws`. The image
never contains credentials, and the `simulator` service does not mount it at all:
the device only has its X.509 certificate.

## Workflow

```bash
git clone https://github.com/charles-josiah/iot-telemetry-platform.git && cd iot-telemetry-platform
docker compose build
alias tb=./tb                           # docker compose run --rm toolbox, as your UID

tb aws sts get-caller-identity          # must show thermo-deployer
cp infra/terraform.tfvars.example infra/terraform.tfvars && vi infra/terraform.tfvars
tb make csr DEVICE=thermostat-001
tb make apply
tb make certs
tb make query                           # 404 until the device has sent data

tb make env                             # writes .env with IOT_ENDPOINT
docker compose up -d simulator
docker compose logs -f simulator
tb make query LIMIT=5
```

`./tb` runs the container with your host UID/GID, so files it creates in `certs/`
and `infra/` stay owned by you; `make env` records the same IDs in `.env` for the simulator service.

## Teardown

```bash
docker compose down
tb make destroy && tb make clean
shred -u ~/.aws-thermo/credentials
```

<br>

:wq!
