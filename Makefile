# Holdfast — canonical commands (CLAUDE.md §7). Humans, CI, and agents all run these.
# Before every commit: make fmt build test snapshot-check

SHELL := /bin/bash
.DEFAULT_GOAL := help

FORGE ?= forge

# Runs one test suite directory. Skips (loudly) only when the directory holds no test files at all,
# because `forge test` exits non-zero when a path filter matches nothing.
# Usage: $(call run_suite,<label>,<dir>,<extra forge args>)
define run_suite
	@if find $(2) -name '*.t.sol' 2>/dev/null | grep -q .; then \
		echo "==> $(1)"; $(FORGE) test --match-path "$(2)/*" $(3); \
	else \
		echo "==> $(1): no test files under $(2) yet — skipped"; \
	fi
endef

.PHONY: help
help: ## List targets
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-18s %s\n", $$1, $$2}'

# ─── Setup ────────────────────────────────────────────────────────────────────────────────────────

.PHONY: install
install: ## Fetch the pinned submodules (ADR-014); nested ones only where the remappings use them
	git submodule update --init
	git -C lib/v4-core submodule update --init lib/solmate
	git -C lib/v4-periphery submodule update --init lib/permit2

# ─── Build ────────────────────────────────────────────────────────────────────────────────────────

.PHONY: build
build: ## Compile; fails on warnings and on any contract above 24,576 bytes
	$(FORGE) build --sizes

# ─── Tests ────────────────────────────────────────────────────────────────────────────────────────

.PHONY: test
test: test-unit test-integration test-security test-invariant ## Full suite except fork

.PHONY: test-unit
test-unit: ## Unit + fuzz tests
	$(call run_suite,unit,test/unit,)

.PHONY: test-integration
test-integration: ## Integration tests against a real PoolManager
	$(call run_suite,integration,test/integration,)

.PHONY: test-invariant
test-invariant: export FOUNDRY_PROFILE = invariant
test-invariant: ## Invariant suites at 256 runs x 500 depth (profile "invariant")
	$(call run_suite,invariant,test/invariant,)

.PHONY: invariant-fast
invariant-fast: export FOUNDRY_PROFILE = invariant
invariant-fast: export FOUNDRY_INVARIANT_RUNS = 50
invariant-fast: export FOUNDRY_INVARIANT_DEPTH = 100
invariant-fast: ## Invariant suites at 50 runs x 100 depth for local iteration (CI keeps 256 x 500)
	$(call run_suite,invariant (fast),test/invariant,)

.PHONY: test-security
test-security: ## One test file per threat in SECURITY.md
	$(call run_suite,security,test/security,)

.PHONY: test-fork
test-fork: ## Fork tests (needs UNICHAIN_RPC_URL / UNICHAIN_SEPOLIA_RPC_URL) — implemented in M9
	@echo "test-fork: not implemented until M9 (docs/ROADMAP.md)"

.PHONY: coverage
coverage: ## lcov report + gate check (docs/TESTING.md §8)
	$(FORGE) coverage --ir-minimum --report lcov --report-file lcov.info --no-match-path "{test/fork/*,test/unit/LibraryGas.t.sol,test/unit/DeploymentGas.t.sol,test/unit/OnBoundaryGas.t.sol}"
	script/ci/coverage_gate.sh lcov.info

# ─── Gas ──────────────────────────────────────────────────────────────────────────────────────────

.PHONY: snapshot
snapshot: ## Write .gas-snapshot (commit it)
	$(FORGE) snapshot --no-match-path "test/fork/*" --no-match-test "invariant_"

.PHONY: snapshot-check
snapshot-check: ## Fail on gas regressions > 2%
	$(FORGE) snapshot --check --tolerance 2 --no-match-path "test/fork/*" --no-match-test "invariant_"

# ─── Style ────────────────────────────────────────────────────────────────────────────────────────

.PHONY: fmt
fmt: ## Format Solidity
	$(FORGE) fmt

.PHONY: fmt-check
fmt-check: ## Fail if formatting differs
	$(FORGE) fmt --check

.PHONY: lint
lint: ## forge lint (CONVENTIONS.md)
	$(FORGE) lint

# ─── Deploy and demo (config-checked; bodies land in M9/M10) ─────────────────────────────────────────────────────────────────────

.PHONY: anvil-demo
anvil-demo: ## Local anvil + three demo scenarios — implemented in M9
	script/ci/check-config.sh script/config/anvil.json
	@echo "anvil-demo: not implemented until M9 (docs/ROADMAP.md)"

.PHONY: deploy-sepolia
deploy-sepolia: ## Unichain Sepolia deploy + verify — implemented in M9
	script/ci/check-config.sh script/config/unichain-sepolia.json
	@echo "deploy-sepolia: not implemented until M9 (docs/ROADMAP.md)"

.PHONY: replay
replay: ## Reproduce the docs/REPLAY.md table — implemented in M10
	@echo "replay: not implemented until M10 (docs/ROADMAP.md)"
