SHELL := /bin/bash

# toolchain.env is the single source of truth for image versions; ranges are
# resolved to frozen exacts at build start (resolver-then-freeze), and the
# arg-passing loop below reads the frozen environment so it can never drift
# from what the resolver produced.

# encode a keys file to base64 (to paste into the .env)
env:
	@f=$${AUTHORIZED_KEYS_FILE:?usage: make env AUTHORIZED_KEYS_FILE=secrets/keys.txt}; \
	echo "DEVSERVER_AUTHORIZED_KEYS_B64=$$(base64 -w0 < $$f)"

IMAGE_TAG ?= dev

check:
	./scripts/check-consistency.sh

test:
	./scripts/test-all.sh

build: check
	previous="$$(mktemp)"; \
	previous_version=""; \
	if docker image inspect dev-server:$(IMAGE_TAG) >/dev/null 2>&1; then \
	  docker run --rm --entrypoint /bin/cat dev-server:$(IMAGE_TAG) /etc/dev-server-toolchain > "$$previous" || { rm -f "$$previous"; echo "cannot read previous toolchain record" >&2; exit 1; }; \
	  previous_version="$$(docker run --rm --entrypoint /bin/cat dev-server:$(IMAGE_TAG) /etc/dev-server-version)" || { rm -f "$$previous"; echo "cannot read previous repository version" >&2; exit 1; }; \
	  [ -n "$$previous_version" ] || { rm -f "$$previous"; echo "previous repository version is empty" >&2; exit 1; }; \
	else rm -f "$$previous"; previous=""; fi; \
	version="$$(cat VERSION)"; \
	frozen="$$(./scripts/resolve-toolchain.sh ./toolchain.env "$$previous" "$$previous_version" "$$version")" || { rm -f "$$previous"; echo "resolve-toolchain failed; refusing to build" >&2; exit 1; }; \
	rm -f "$$previous"; \
	set -a; eval "$$frozen"; set +a; \
	args="--build-arg DEVSERVER_VERSION=$$version"; \
	for v in $$(grep -oE '^[A-Z_0-9]+' toolchain.env); do \
	  eval "val=\$$$$v"; \
	  [ -n "$$val" ] && args="$$args --build-arg $$v=$$val"; \
	done; \
	docker build $$args -t dev-server:$(IMAGE_TAG) .

verify:
	./scripts/verify.sh $(HOST) $(PORT) $(USER)
