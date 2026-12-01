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

## Validating the records with `dig`

Real commands and outputs from this deployment (zone `faznada.xyz`, DNS hosted at ClouDNS).

**1. Find the authoritative nameservers of the zone**
```console
$ dig +short NS faznada.xyz
ns31.cloudns.net.
ns32.cloudns.net.
ns33.cloudns.net.
ns34.cloudns.net.
```

**2. ACM validation records (phase 1).** Each must return its `acm-validations.aws` target.
```console
$ dig +short CNAME _295d018bd6b8f1ef17ecb9cf28189173.api.thermo.faznada.xyz
_b6dfad97977b44086e9d2b7ac87b99e5.wzccmgtwzk.acm-validations.aws.
$ dig +short CNAME _714494b5ddbd6b1904971f1396657b99.mqtt.thermo.faznada.xyz
_b8994af4b5bb9b6a4956fd78898eed9f.wzccmgtwzk.acm-validations.aws.
$ ./tb aws acm list-certificates --query "CertificateSummaryList[].[DomainName,Status]" --output text
api.thermo.faznada.xyz  ISSUED
```

**3. Device endpoint: negative caching in action.** The local resolver had asked for the name
before the record existed and cached "does not exist":
```console
$ dig +short CNAME mqtt.thermo.faznada.xyz
                                                     # empty: cached negative answer
$ dig +short CNAME mqtt.thermo.faznada.xyz @ns31.cloudns.net
a13pq2980otyzt-ats.iot.us-east-2.amazonaws.com.     # authoritative server: record is there
```
Querying the authoritative nameserver directly bypasses caches. The cached negative answer
expires after the zone's SOA minimum TTL (1 h here). On macOS the local cache can be flushed
with `sudo dscacheutil -flushcache; sudo killall -HUP mDNSResponder`.

**4. Support API (phase 2).** On hosts without IPv6 connectivity, force IPv4 (`-4`):
```console
$ dig +short CNAME api.thermo.faznada.xyz @ns31.cloudns.net
;; communications error to 2a00:1768:1001:9::31:1#53: timed out
$ dig -4 +short CNAME api.thermo.faznada.xyz @ns31.cloudns.net
d-udl90c0s4e.execute-api.us-east-2.amazonaws.com.
```

**5. TLS: the right certificate is being served.** DNS alone is not enough: the endpoint must
present the ACM certificate for the custom name (the IoT domain configuration needed about
2 minutes after apply).
```console
$ echo | openssl s_client -connect api.thermo.faznada.xyz:443 -servername api.thermo.faznada.xyz 2>/dev/null \
    | openssl x509 -noout -subject
subject=CN = api.thermo.faznada.xyz
```
For port 8883, `openssl s_client` hung on the test host, so the server certificate was read
with a short Python client (no verification, only to print what the endpoint presents):
```console
$ python3 - <<'PY' | openssl x509 -inform DER -noout -subject -ext subjectAltName
import socket, ssl, sys
host = "mqtt.thermo.faznada.xyz"
ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
with ctx.wrap_socket(socket.create_connection((host, 8883), timeout=10), server_hostname=host) as s:
    sys.stdout.buffer.write(s.getpeercert(binary_form=True))
PY
subject=CN = api.thermo.faznada.xyz
X509v3 Subject Alternative Name:
    DNS:api.thermo.faznada.xyz, DNS:mqtt.thermo.faznada.xyz
```
Before the domain configuration propagated, the device failed with
`CERTIFICATE_VERIFY_FAILED ... Hostname mismatch, certificate is not valid for 'mqtt.thermo.faznada.xyz'`
because the endpoint still presented the default `*.iot.amazonaws.com` certificate.

**6. End to end**
```console
$ ./tb make simulate          # INFO connected to mqtt.thermo.faznada.xyz as thermostat-001
$ ./tb make query             # HTTP 200 via https://api.thermo.faznada.xyz (SigV4)
$ curl -s -o /dev/null -w "%{http_code}\n" https://api.thermo.faznada.xyz/devices/thermostat-001
403                           # unsigned request rejected
```

### Checklist
| Check | Command | Expected |
|---|---|---|
| Validation CNAMEs | `dig +short CNAME _<hash>.<name>` | `_<hash>.acm-validations.aws.` |
| Certificate | `aws acm list-certificates` | `ISSUED` |
| MQTT CNAME | `dig +short CNAME mqtt.<zone> @<authoritative-ns>` | `<prefix>-ats.iot.<region>.amazonaws.com.` |
| API CNAME | `dig -4 +short CNAME api.<zone> @<authoritative-ns>` | `d-<id>.execute-api.<region>.amazonaws.com.` |
| TLS on 443 | `openssl s_client … \| openssl x509 -noout -subject` | `CN = api.<zone>` |
| TLS on 8883 | Python snippet above, or `make simulate` connects without hostname errors | SAN contains `mqtt.<zone>` |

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

<br>

:wq!
