# DNS and custom domains

Devices and the support API can be reached through stable hostnames instead of the
account-specific AWS endpoints. The feature is optional and off by default
(`api_domain_name` / `mqtt_domain_name` empty).

| Hostname (example) | Serves | Port |
|---|---|---|
| `mqtt.thermo.example.com` | Device MQTT endpoint (AWS IoT Core) | 8883 |
| `api.thermo.example.com` | Support API (API Gateway HTTP API) | 443 |

## Why

- **Firmware is not tied to an AWS account or region.** The default endpoint
  (`xxxxxxxx-ats.iot.<region>.amazonaws.com`) is unique per account and region. With a
  name we own in the device, a region move, an account migration or a disaster-recovery
  switch is a DNS change, not a re-flash of devices in the field.
- **Stable URL for the support team.** `xxxx.execute-api…` changes whenever the API is
  recreated; the custom name does not.

## DNS records

DNS is hosted outside AWS, so records are created by hand from `terraform output dns_records`:

| Record | Type | Points to | Purpose | Changes on recreate? |
|---|---|---|---|---|
| `_<hash>.api.thermo` | CNAME | `_<hash>.acm-validations.aws` | ACM proves domain ownership | no |
| `_<hash>.mqtt.thermo` | CNAME | `_<hash>.acm-validations.aws` | same, for the MQTT name | no |
| `mqtt.thermo` | CNAME | `<prefix>-ats.iot.<region>.amazonaws.com` | device endpoint | no (fixed per account + region) |
| `api.thermo` | CNAME | `d-<id>.execute-api.<region>.amazonaws.com` | support API | **yes** (new API Gateway domain) |

ACM reuses the same validation record for the same domain in the same account, so the
validation CNAMEs can stay in DNS permanently.

## How a device connection works

1. The device resolves `mqtt.thermo.example.com`; the CNAME leads to the account's IoT endpoint.
2. During the TLS handshake the device sends SNI `mqtt.thermo.example.com`. The IoT
   **domain configuration** matches it and presents the **ACM certificate** for that name.
3. The device validates the server with `AmazonRootCA1.pem` (ACM public certificates chain to
   Amazon's root) and presents its own X.509 certificate: mutual TLS, IoT policy and
   authorization are unchanged.

The API works the same way: the API Gateway custom domain receives `api.thermo.example.com`
and maps it to the same API and stage. SigV4 signing uses the custom host; IAM authorization
is identical.

## Terraform resources (`infra/domain.tf`)

| Resource | Created when |
|---|---|
| `aws_acm_certificate.custom` (both names, DNS validation) | any domain variable is set |
| `aws_apigatewayv2_domain_name.api` + `aws_apigatewayv2_api_mapping.api` | `custom_domains_validated = true` |
| `aws_iot_domain_configuration.mqtt` (TLS 1.2/1.3 policy) | `custom_domains_validated = true` |

The outputs `iot_endpoint` and `api_url` switch to the custom names automatically, so
`make simulate`, `make query` and `make env` (the long-running simulator) use them without changes.
`iot_endpoint_aws` / `api_url_aws` keep the AWS defaults as a fallback.

## Procedure (two phases)

API Gateway and IoT only accept an **issued** certificate, and issuing depends on a DNS record
outside AWS, hence two applies.

```bash
# Phase 1: certificate
#   terraform.tfvars:
#     api_domain_name          = "api.thermo.example.com"
#     mqtt_domain_name         = "mqtt.thermo.example.com"
#     custom_domains_validated = false
./tb make apply
./tb terraform -chdir=infra output dns_records       # create the 2 validation CNAMEs (+ mqtt CNAME)
./tb aws acm list-certificates --query "CertificateSummaryList[].[DomainName,Status]" --output text
#   wait for ISSUED (minutes)

# Phase 2: custom domains
#   terraform.tfvars: custom_domains_validated = true
./tb make apply
./tb terraform -chdir=infra output dns_records       # create the api CNAME (d-xxxx.execute-api…)
./tb make query && ./tb make simulate                # both now use the custom names
```

Check a record against the authoritative server (bypasses resolver caches):

```bash
dig +short CNAME mqtt.thermo.example.com @<your-dns-provider-nameserver>
```

## Trade-offs and gotchas

- **DNS outside IaC.** The DNS provider's API requires a paid plan, so records are manual,
  but Terraform computes every value (`dns_records`). In production: Route 53 (fully in
  Terraform) or delegate a subdomain to Route 53 once.
- **Propagation.** The IoT domain configuration took about 2 minutes after apply before it
  served the ACM certificate. Until then clients see the default `*.iot.amazonaws.com`
  certificate and fail hostname verification.
- **Negative caching.** A name queried before the record existed stays "non-existent" in
  resolvers for up to the zone's SOA minimum TTL (1 h here). Query the authoritative
  nameserver to confirm, or flush the local cache.
- **Destroy/recreate.** Only the `api` CNAME needs updating after a full destroy and apply.
- **Default endpoints remain open.** Devices and callers can still use the AWS endpoints.
  Before production: `disable_execute_api_endpoint = true` on the API and keep devices on
  the custom name only.
