# Onboarding and offboarding a device

Devices are declared in Terraform (`device_ids`). Each one gets an IoT Thing, an X.509
certificate signed from a **locally generated CSR**, and the shared fleet policy, which limits
it to its own client id and topic (`telemetry/<thing-name>`). No policy change is needed per device.

> This per-device Terraform flow fits a demo or a small fleet. At production scale, use
> fleet provisioning (claim certificates or JITP with a manufacturing CA); see README → Before production.

## Add a device

```bash
# 1. Private key + CSR, generated locally (the key never leaves this machine)
./tb make csr DEVICE=thermostat-002

# 2. Declare it
vi infra/terraform.tfvars          # device_ids = ["thermostat-001", "thermostat-002"]

# 3. Provision: Thing + certificate (from the CSR) + policy and thing attachments
./tb make plan                     # expect: 4 to add, 0 to change, 0 to destroy
./tb make apply

# 4. Write the signed certificate next to the key
./tb make certs                    # certs/thermostat-002/device.crt

# 5. Verify
./tb make simulate DEVICE=thermostat-002
./tb make query DEVICE=thermostat-002 LIMIT=2
```

Files the physical device needs (deliver over a secure channel, never commit):

| File | Secret? |
|---|---|
| `certs/<id>/device.key` | **yes**, private key |
| `certs/<id>/device.crt` | no, signed certificate |
| `certs/AmazonRootCA1.pem` | no, server trust anchor |
| endpoint (`terraform output iot_endpoint`), port 8883, client id = `<id>` | no |

## Temporarily block a device (compromised or lost)

```bash
CERT=$(./tb aws iot list-thing-principals --thing-name thermostat-002 --query "principals[0]" --output text | tr -d '\r' | awk -F/ '{print $2}')
./tb aws iot update-certificate --certificate-id "$CERT" --new-status INACTIVE   # takes effect on the next connection
./tb aws iot update-certificate --certificate-id "$CERT" --new-status ACTIVE     # undo
```

Out-of-band status changes are reported as drift by `terraform plan` (the certificate is
declared `active = true`). For a permanent block, remove the device below.

## Remove a device

```bash
vi infra/terraform.tfvars          # drop "thermostat-002" from device_ids
./tb make apply                    # expect: 4 to destroy
rm -rf certs/thermostat-002
```

Its telemetry history expires through TTL. The raw archive in S3 keeps its messages
until the lifecycle rule deletes them.

## Notes
- **One connection per client id.** A second connection with the same id disconnects the
  first. Stop the long-running simulator (`docker compose stop simulator`) before running a
  manual `make simulate` for the same device.
- **Certificate rotation:** generate a new CSR for the same device id and
  `terraform apply -replace='aws_iot_certificate.device["<id>"]'`, then deliver the new
  certificate to the device.

<br>

:wq!
