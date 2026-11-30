# Toolbox image: everything needed to deploy, operate and destroy the platform.
# Multi-arch (amd64 / arm64). Credentials are NEVER baked in: they are mounted
# read-only at runtime (see docker-compose.yml).
FROM python:3.13-slim-bookworm

ARG TERRAFORM_VERSION=1.13.4
ARG TARGETARCH

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl unzip git make openssl jq less groff \
 && rm -rf /var/lib/apt/lists/*

# Terraform (checksum-verified)
RUN set -eux; \
    arch="${TARGETARCH:-$(dpkg --print-architecture)}"; \
    base="https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}"; \
    curl -fsSLo /tmp/tf.zip "${base}/terraform_${TERRAFORM_VERSION}_linux_${arch}.zip"; \
    curl -fsSLo /tmp/tf.sums "${base}/terraform_${TERRAFORM_VERSION}_SHA256SUMS"; \
    (cd /tmp && grep "linux_${arch}.zip" tf.sums | sed "s#terraform_.*zip#tf.zip#" | sha256sum -c -); \
    unzip -q /tmp/tf.zip -d /usr/local/bin; rm -f /tmp/tf.*

# AWS CLI v2
RUN set -eux; \
    arch="$(uname -m)"; \
    curl -fsSLo /tmp/awscli.zip "https://awscli.amazonaws.com/awscli-exe-linux-${arch}.zip"; \
    unzip -q /tmp/awscli.zip -d /tmp; /tmp/aws/install; rm -rf /tmp/aws /tmp/awscli.zip

COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt

# Runs as the host user's UID (compose sets it); HOME must be usable for any UID.
RUN useradd --create-home --uid 1000 ops && chmod 1777 /home/ops
USER ops
WORKDIR /workspace

ENV HOME=/home/ops \
    AWS_PAGER="" \
    AWS_SDK_LOAD_CONFIG=1 \
    PYTHONDONTWRITEBYTECODE=1

CMD ["bash"]
