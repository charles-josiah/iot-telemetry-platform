#!/usr/bin/env bash
# Generate a device private key + CSR locally. Only the CSR goes to AWS
# (Terraform aws_iot_certificate.csr); the private key never leaves this machine.
set -euo pipefail

DEVICE_ID="${1:?usage: $0 <device-id>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIR="${ROOT}/certs/${DEVICE_ID}"

umask 077
mkdir -p "${DIR}"

if [[ -f "${DIR}/device.key" ]]; then
  echo "key already exists for ${DEVICE_ID}, keeping it (${DIR}/device.key)"
else
  openssl genrsa -out "${DIR}/device.key" 2048 2>/dev/null
  echo "generated ${DIR}/device.key"
fi

openssl req -new -key "${DIR}/device.key" -out "${DIR}/device.csr" -subj "/CN=${DEVICE_ID}"
echo "wrote ${DIR}/device.csr"
