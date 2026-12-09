# Documentation index

Start with the project [README](../README.md) (architecture, deploy/destroy, design decisions,
cost, Before production). The documents below go deeper on specific topics.

| Document | Read it for |
|---|---|
| [design-walkthrough.md](design-walkthrough.md) | The defense in writing: message path, why each service, what-if scenarios, known limitations |
| [one-pager.md](one-pager.md) | One-page summary for reviewers: what, key decisions, validation, cost, next steps |
| [test-evidence.md](test-evidence.md) | Live end-to-end test run with real log excerpts (12 tests) |
| [iam-least-privilege.md](iam-least-privilege.md) | Least-privilege deployer policy, workload permissions boundary and how privilege escalation is blocked |
| [aws-account-setup.md](aws-account-setup.md) | One-time account bootstrap: root, read-only console user, IP-restricted deployer; teardown |
| [runner-host.md](runner-host.md) | Preparing the Linux host and credentials that run the tooling |
| [toolbox.md](toolbox.md) | The toolbox container and `./tb`: what it is, why it exists, how it isolates credentials |
| [add-device.md](add-device.md) | Onboarding, blocking, removing a device and rotating its certificate |
| [dns-and-custom-domains.md](dns-and-custom-domains.md) | Optional custom hostnames for MQTT and the API: records, TLS flow, two-phase procedure, gotchas |

## Suggested reading order

1. **Reviewer, 5 minutes:** [one-pager](one-pager.md) → [test-evidence](test-evidence.md); 15 more minutes: [design-walkthrough](design-walkthrough.md).
2. **Deploying it yourself:** [aws-account-setup](aws-account-setup.md) → [iam-least-privilege](iam-least-privilege.md) → [runner-host](runner-host.md) →
   [toolbox](toolbox.md) → project README, section [Deploy](../README.md#deploy).
3. **Operating it:** [add-device](add-device.md) → [dns-and-custom-domains](dns-and-custom-domains.md) →
   project README, section [Reliability and recovery](../README.md#reliability-and-recovery).

## Repository map

```
README.md                  project overview, deploy/destroy, decisions, cost, Before production
docs/                      this folder
infra/                     Terraform (one file per concern; domain.tf = optional custom domains)
src/ingest, src/api        Lambda handlers
simulator/                 MQTT device simulator (mutual TLS)
scripts/                   CSR, certificate fetch, signed API client, S3 replay, account bootstrap
tests/                     unit tests
Dockerfile, docker-compose.yml, tb    toolbox container and wrapper
Makefile                   every operation (make help)
```

<br>

:wq!
