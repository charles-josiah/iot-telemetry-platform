SHELL       := /bin/bash
DEVICE      ?= thermostat-001
TF          := terraform -chdir=infra
PY          ?= python3
LIMIT       ?= 10

.DEFAULT_GOAL := help
.PHONY: help csr init plan apply certs env simulate simulate-invalid spoof-test query \
        logs dlq replay test fmt validate destroy clean

help: ## Show targets
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk -F':.*?## ' '{printf "  %-18s %s\n", $$1, $$2}'

csr: ## Generate device key + CSR locally (DEVICE=thermostat-001)
	./scripts/create-device-csr.sh $(DEVICE)

init: ## terraform init
	$(TF) init -input=false

plan: init ## terraform plan
	$(TF) plan -out=tfplan

apply: init ## terraform plan + apply
	$(TF) plan -out=tfplan
	$(TF) apply tfplan

certs: ## Write signed device certs + Amazon Root CA into certs/
	./scripts/fetch-device-certs.sh

env: ## Write .env for docker compose (IoT endpoint, host UID)
	@echo "IOT_ENDPOINT=$$($(TF) output -raw iot_endpoint)" > .env
	@echo "HOST_UID=$$(id -u)" >> .env
	@echo "HOST_GID=$$(id -g)" >> .env
	@echo "THING_NAME=$(DEVICE)" >> .env
	@cat .env

simulate: ## Publish 10 readings every 2 s
	$(PY) simulator/simulator.py --endpoint "$$($(TF) output -raw iot_endpoint)" --thing-name $(DEVICE) --count 10 --interval 2

simulate-invalid: ## Publish readings, every 3rd one invalid
	$(PY) simulator/simulator.py --endpoint "$$($(TF) output -raw iot_endpoint)" --thing-name $(DEVICE) --count 6 --interval 2 --invalid-every 3

spoof-test: ## Try to publish as another device (must be denied)
	$(PY) simulator/simulator.py --endpoint "$$($(TF) output -raw iot_endpoint)" --thing-name $(DEVICE) --count 1 --spoof-as thermostat-999

query: ## Call the support API with SigV4 (DEVICE, LIMIT)
	$(PY) scripts/query-device.py --url "$$($(TF) output -raw api_url)" --device $(DEVICE) --limit $(LIMIT)

logs: ## Tail ingest Lambda logs
	aws logs tail "/aws/lambda/$$($(TF) output -raw ingest_function_name)" --since 15m --follow

dlq: ## Peek at DLQ messages (does not delete)
	aws sqs receive-message --queue-url "$$($(TF) output -raw dlq_url)" --max-number-of-messages 10 --visibility-timeout 0

replay: ## Replay archived raw data (PREFIX=raw/year=.../)
	$(PY) scripts/replay-from-s3.py --bucket "$$($(TF) output -raw raw_bucket)" \
	  --function "$$($(TF) output -raw ingest_function_name)" --prefix "$(PREFIX)"

test: ## Unit tests
	$(PY) -m pytest -q -p no:cacheprovider

fmt: ## terraform fmt
	$(TF) fmt -recursive

validate: ## fmt check + validate (no AWS access needed)
	$(TF) fmt -check -recursive
	$(TF) init -backend=false -input=false >/dev/null
	$(TF) validate

destroy: init ## Destroy every resource
	$(TF) destroy

clean: ## Remove local certs, plan and build artifacts (after destroy)
	rm -rf certs infra/build infra/tfplan .env
