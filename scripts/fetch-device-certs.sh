#!/usr/bin/env bash
# After terraform apply: write each signed device certificate to
# certs/<id>/device.crt and download the Amazon Root CA used by the ATS endpoint.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CERTS="${ROOT}/certs"
umask 077
mkdir -p "${CERTS}"

terraform -chdir="${ROOT}/infra" output -json device_certificates_pem \
  | python3 -c '
import json, pathlib, sys
certs = pathlib.Path(sys.argv[1])
for device_id, pem in json.load(sys.stdin).items():
    path = certs / device_id / "device.crt"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(pem)
    print(f"wrote {path}")
' "${CERTS}"

if [[ ! -f "${CERTS}/AmazonRootCA1.pem" ]]; then
  curl -sSf -o "${CERTS}/AmazonRootCA1.pem" https://www.amazontrust.com/repository/AmazonRootCA1.pem
  echo "wrote ${CERTS}/AmazonRootCA1.pem"
fi
