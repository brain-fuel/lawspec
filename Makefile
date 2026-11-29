# LawSpec development tasks. `make` lists them. Every check runs locally;
# there is no hosted CI. See docs/how-to/contribute.md and docs/how-to/release.md.

STACK   := stack --no-terminal
DEV     := $(STACK) run lawspec-dev --
VERSION := $(shell sed -n 's/^version: //p' package.yaml)
SUITE   ?= integration
TARGET  ?=
SITE    := .artifacts/site
PORT    ?= 8080
SDK_DIST ?= $(HOME)/para/projects/wasm-platform-kit/dist
DEV_CACHE := $(if $(LAWSPEC_DEV_CACHE),$(LAWSPEC_DEV_CACHE),$(HOME)/.cache/lawspec-dev)

.DEFAULT_GOAL := help
.PHONY: help build generate generate-check wasm component test integrity boundaries check parity artifact-targets lock \
        smoke smoke-release package acceptance lessons ci ci-fresh ci-core ci-affected examples editor-test docs docs-check \
        docs-serve docs-deploy canon canon-all canon-diff assess tax audit bump version release-check release-bundle publish clean clean-all

help: ## List the tasks
	@awk -F':.*## ' '/^[a-z-]+:.*## / {printf "  %-15s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

build: ## Build the compiler, tools and tests
	$(STACK) build --test --no-run-tests

generate: ## Write every generated file (npm/, tools/*.mjs, the skill references); run after cloning
	$(DEV) generate

generate-check: ## Fail if a generated file is stale
	$(DEV) generate --check

wasm: generate ## Build core.wasm and stage the npm package (needs wasm32-wasi-ghc)
	tools/wasm.sh

component: generate ## Build and stage npm/host-component: make component SDK_DIST=<SDK tarballs> (needs wasm32-wasi-ghc)
	node component/tools/install-sdk.mjs $(SDK_DIST)
	mkdir -p $(DEV_CACHE)/locks
	python3 tools/with-lock.py $(DEV_CACHE)/locks/wasm.lock npm run build --prefix component
	node component/tools/package-native.mjs $(if $(KEEP_NATIVE_RECORD),--cross .artifacts/native-receipts)
	$(if $(KEEP_NATIVE_RECORD),,git checkout -- component/native-packages.json)
	$(STACK) build --test --no-run-tests
	@if [ -f npm/core.wasm ]; then $(STACK) exec lawspec-dev -- integrity --record; \
	else echo "npm/core.wasm is not built yet: make wasm records the fingerprints"; fi

test: generate ## Compiler tests and npm tests
	$(STACK) test
	node --test npm/test/*.test.mjs

integrity: ## npm/build.json matches the sources and the WASM build
	$(DEV) integrity

boundaries: ## Core and emitters never import syntax or inference
	$(DEV) boundaries

check: generate integrity boundaries test parity ## Fast local checks

parity: generate ## Native and WASM compilers agree
	node tools/parity.mjs

artifact-targets: build generate ## Check configuration, grammar and build artifacts with their native validators
	sh tools/artifact-targets.sh

smoke: generate ## Pack, install and exercise the npm package
	node tools/package-smoke.mjs

smoke-release: generate ## The smoke test with the export of every bundled example (releases)
	node tools/package-smoke.mjs --examples

lock: generate ## Regenerate npm/package-lock.json, including the native compiler packages
	node tools/npm-lock.mjs

package: generate ## Pack the npm package into .artifacts/<version>/
	node tools/npm-lock.mjs --check
	@# The package ships build outputs git does not track, so a worktree
	@# holds whatever it last built. The staged core and host component must
	@# be the ones npm/build.json records; the lesson assets, which it does
	@# not record, are built again.
	node tools/learn-compiler.mjs
	@# The CLI runs npm/host-core.wasm, which git does not track either.
	@test -f npm/host-core.wasm || { echo 'npm/host-core.wasm is missing: run tools/wasm.sh' >&2; exit 1; }
	$(DEV) integrity
	node tools/learn-build.mjs
	mkdir -p .artifacts/$(VERSION)
	npm pack ./npm --pack-destination .artifacts/$(VERSION)

acceptance: generate ## One acceptance suite: make acceptance SUITE=domain TARGET=java
	$(STACK) build lawspec:exe:lawspec-acceptance
	$(STACK) exec lawspec-acceptance -- $(SUITE) $(TARGET)

lessons: generate ## The tutorial lessons, run for real in Java, Python, JavaScript and TypeScript
	$(STACK) build lawspec:exe:lawspec-acceptance
	$(STACK) exec lawspec-acceptance -- lessons java python javascript typescript

ci: ## The complete check: every step for every target
	$(DEV) ci

ci-fresh: ## The complete check, ignoring recorded results (for releases)
	$(DEV) ci --fresh

ci-core: ## The complete check without target toolchains
	$(DEV) ci --core

ci-affected: ## Only the steps that read what changed since main
	$(DEV) ci --affected

examples: generate ## Generate every bundled example into example_artifacts/
	node npm/bin/lawspec.mjs examples

editor-test: generate ## VS Code grammar tests
	npm test --prefix editors/vscode

docs: ## Build the documentation site into .artifacts/site
	$(DEV) docs --out $(SITE)

docs-check: ## Compile every documentation snippet and check links
	$(DEV) docs --check

canon: ## Check the canonical format of what changed since the last release (needs CANON_HOME)
	$(DEV) canon check

canon-all: ## Check the canonical format of the whole repository (needs CANON_HOME)
	$(DEV) canon check --all

BASE ?= main
canon-diff: ## Check only what changed since BASE (default main), committed or not (needs CANON_HOME)
	$(DEV) canon check --base $(BASE)

assess: ## Rice's Tax: record every pending row, report what is owed (RICESTAX_HOME, CANON_HOME)
	$(DEV) tax assess

tax: ## Rice's Tax review page on http://localhost:$(PORT) (RICESTAX_HOME, CANON_HOME)
	$(DEV) tax pay $(PORT)

audit: ## Rice's Tax audit: what is left to vet (RICESTAX_HOME, CANON_HOME)
	$(DEV) tax audit

docs-serve: docs ## Serve the documentation site on http://localhost:8000
	python3 -m http.server --directory $(SITE) 8000

docs-deploy: docs ## Deploy the site to Cloudflare Pages (needs wrangler login)
	npx wrangler pages deploy $(SITE) --project-name lawspec-docs --branch main

bump: ## Set the release version: make bump VERSION=x.y.z
	$(DEV) bump $(VERSION)

version: ## Print the release version and check every file agrees
	$(DEV) version --check

release-check: ## Preconditions for a release (see docs/how-to/release.md)
	@test "$$(git branch --show-current)" = main || (echo "Release from main" && exit 1)
	@test -z "$$(git status --porcelain)" || (echo "The working tree is not clean" && exit 1)
	$(DEV) version --check
	$(DEV) generate --check
	$(DEV) integrity
	@! git rev-parse -q --verify "refs/tags/v$(VERSION)" >/dev/null || (echo "Tag v$(VERSION) exists" && exit 1)
	@! npm view "lawspec@$(VERSION)" version --registry https://registry.npmjs.org 2>/dev/null | grep -q . || (echo "lawspec@$(VERSION) is already published" && exit 1)
	@echo "Ready to release $(VERSION)."

release-bundle: ## Assemble .artifacts/<version>/release from a finished release build (see docs/how-to/release.md)
	tools/release-bundle.sh

publish: ## Publish a release tag (the latest, or VERSION=vX.Y.Z; TARGETS=npm,go; --check via ARGS) to every channel
	$(DEV) publish $(if $(filter command line,$(origin VERSION)),--version $(VERSION)) $(if $(TARGETS),--targets $(TARGETS)) $(ARGS)

clean: ## Remove build output under .artifacts; keep recorded passes
	$(DEV) clean --artifacts --keep-cache

clean-all: ## Remove build output and every recorded pass (all worktrees run again)
	$(DEV) clean --artifacts
