IMAGE      ?= localhost/fakefish-nanokvm
TAG        ?= latest
CORE_IMAGE ?= localhost/fakefish-core:latest
# Extra flags for podman build. --pull=never stops podman from replacing a core you have just
# built locally with an older one of the same name from a registry.
BUILD_FLAGS ?=

.PHONY: help build test push

help: ## List the targets
	@grep -hE '^[a-z0-9-]+:.*## ' $(MAKEFILE_LIST) | sed -E 's/:.*## /\t/' | sort | awk -F'\t' '{printf "  %-14s %s\n", $$1, $$2}'

build: ## Build the provider image. Build the core first: `make -C ../fakefish-ipmi core`.
	podman build --network host $(BUILD_FLAGS) -f Containerfile --build-arg CORE_IMAGE=$(CORE_IMAGE) -t $(IMAGE):$(TAG) .

test: ## Run the scripts against a fake NanoKVM API on localhost (no NanoKVM needed).
	tests/run.sh

push: ## Push to a registry:  make push REGISTRY=registry.example.com/org   (podman login first)
	@test -n "$(REGISTRY)" || { echo "set REGISTRY=<registry>/<org>"; exit 1; }
	podman tag $(IMAGE):$(TAG) $(REGISTRY)/fakefish-nanokvm:$(TAG)
	podman push $(REGISTRY)/fakefish-nanokvm:$(TAG)

# Persistent: Quadlet user units, one per machine in INSTANCES (render, diff, install, uninstall, status).
PROVIDER := nanokvm
include quadlet.mk
