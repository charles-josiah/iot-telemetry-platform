#!/usr/bin/env bash
# One-time account bootstrap (run in AWS CloudShell as an administrator).
#
# Creates, with least privilege:
#   <prefix>-workload-boundary  managed policy: ceiling for every role Terraform creates
#   <prefix>-deployer           managed policy: what Terraform and the tooling may do
#   thermo-deployer             IAM user (programmatic), with the deployer policy and a
#                               deny for any source IP other than the runner's
#
#   ./scripts/bootstrap-deployer.sh 203.0.113.10/32 [198.51.100.7/32 ...]
#
# Env: PREFIX (thermo), AWS_REGION (us-east-2), DEPLOYER_USER (thermo-deployer).
# Re-running is safe: policies get a new default version, the user is reused.
# Access keys are created separately, by you.
set -euo pipefail

PREFIX="${PREFIX:-thermo}"
REGION="${AWS_REGION:-us-east-2}"
USER_NAME="${DEPLOYER_USER:-${PREFIX}-deployer}"
[[ $# -ge 1 ]] || { echo "usage: $0 <cidr> [<cidr> ...]"; exit 1; }

HERE="$(cd "$(dirname "$0")" && pwd)"
BOOT="${HERE}/../bootstrap"
[[ -f "${BOOT}/deployer-policy.json" ]] || BOOT="${HERE}"   # files next to the script (CloudShell download)
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

render() { sed -e "s/\${ACCOUNT_ID}/${ACCOUNT_ID}/g" -e "s/\${REGION}/${REGION}/g" -e "s/\${PREFIX}/${PREFIX}/g" "$1" > "$2"; }

upsert_policy() {  # name file
  local name="$1" file="$2" arn="arn:aws:iam::${ACCOUNT_ID}:policy/$1"
  if aws iam get-policy --policy-arn "$arn" >/dev/null 2>&1; then
    # keep at most 5 versions: drop the oldest non-default one first
    local old
    old="$(aws iam list-policy-versions --policy-arn "$arn" \
      --query 'Versions[?!IsDefaultVersion]|sort_by(@,&CreateDate)[0].VersionId' --output text)"
    [[ "$(aws iam list-policy-versions --policy-arn "$arn" --query 'length(Versions)')" -ge 5 && "$old" != "None" ]] \
      && aws iam delete-policy-version --policy-arn "$arn" --version-id "$old"
    aws iam create-policy-version --policy-arn "$arn" --policy-document "file://${file}" --set-as-default >/dev/null
    echo "updated policy ${name}"
  else
    aws iam create-policy --policy-name "$name" --policy-document "file://${file}" \
      --tags Key=Project,Value="${PREFIX}" >/dev/null
    echo "created policy ${name}"
  fi
}

render "${BOOT}/workload-boundary.json" "${TMP}/boundary.json"
render "${BOOT}/deployer-policy.json"   "${TMP}/deployer.json"
upsert_policy "${PREFIX}-workload-boundary" "${TMP}/boundary.json"
upsert_policy "${PREFIX}-deployer"          "${TMP}/deployer.json"

aws iam get-user --user-name "${USER_NAME}" >/dev/null 2>&1 \
  || aws iam create-user --user-name "${USER_NAME}" --tags Key=Project,Value="${PREFIX}" >/dev/null

aws iam attach-user-policy --user-name "${USER_NAME}" \
  --policy-arn "arn:aws:iam::${ACCOUNT_ID}:policy/${PREFIX}-deployer"
# migrate from the earlier bootstrap, which attached AdministratorAccess
aws iam detach-user-policy --user-name "${USER_NAME}" \
  --policy-arn arn:aws:iam::aws:policy/AdministratorAccess 2>/dev/null || true

CIDRS_JSON="$(printf '"%s",' "$@")"; CIDRS_JSON="[${CIDRS_JSON%,}]"
aws iam put-user-policy --user-name "${USER_NAME}" --policy-name deny-outside-allowed-ips \
  --policy-document "$(cat <<JSON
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
JSON
)"

echo "User ${USER_NAME}: policy ${PREFIX}-deployer, usable only from ${CIDRS_JSON}."
echo "Next: aws iam create-access-key --user-name ${USER_NAME}  (store it on the runner host only)"
