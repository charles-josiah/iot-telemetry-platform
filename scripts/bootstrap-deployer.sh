#!/usr/bin/env bash
# One-time account bootstrap (run in AWS CloudShell as your admin console user).
# Creates the programmatic IAM user used by Terraform, restricted to the
# source IP(s) of the machine that runs the toolbox container.
#
#   ./scripts/bootstrap-deployer.sh 203.0.113.10/32 [198.51.100.7/32 ...]
#
# This is the only resource created outside Terraform: it is what Terraform
# runs as (chicken-and-egg). Access keys are created separately, by you.
set -euo pipefail

USER_NAME="${DEPLOYER_USER:-thermo-deployer}"
[[ $# -ge 1 ]] || { echo "usage: $0 <cidr> [<cidr> ...]"; exit 1; }

CIDRS_JSON="$(printf '"%s",' "$@")"
CIDRS_JSON="[${CIDRS_JSON%,}]"

aws iam get-user --user-name "${USER_NAME}" >/dev/null 2>&1 \
  || aws iam create-user --user-name "${USER_NAME}" --tags Key=Project,Value=thermo >/dev/null

# Broad rights are needed to create IAM roles/policies for the platform.
# Blast radius is reduced by the IP deny below; see README "Before production".
aws iam attach-user-policy --user-name "${USER_NAME}" \
  --policy-arn arn:aws:iam::aws:policy/AdministratorAccess

aws iam put-user-policy --user-name "${USER_NAME}" --policy-name deny-outside-allowed-ips \
  --policy-document "$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Sid": "DenyOutsideAllowedSourceIps",
    "Effect": "Deny",
    "Action": "*",
    "Resource": "*",
    "Condition": {
      "NotIpAddress": { "aws:SourceIp": ${CIDRS_JSON} },
      "Bool": { "aws:ViaAWSService": "false" }
    }
  }]
}
EOF
)"

echo "User ${USER_NAME} ready, usable only from ${CIDRS_JSON}."
echo "Next: aws iam create-access-key --user-name ${USER_NAME}  (store it on the runner host only)"
