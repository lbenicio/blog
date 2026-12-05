APP := blog
BUMP ?=

.DEFAULT_GOAL := help

.PHONY: help validate fmt fmt-check lint build deploy migrate dev preview deps version clean release changelog

help: ## Show available targets
	@awk 'BEGIN {FS = ":.*##"} /^[a-zA-Z0-9_.-]+:.*##/ {printf "\033[36m%-18s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

version: ## Print the project version
	@python3 scripts/release.py --version

release: ## Prepare a patch, minor, or major release (make release BUMP=minor)
	@test -n "$(BUMP)" || { printf 'Usage: make release BUMP=patch|minor|major\n' >&2; exit 2; }
	@python3 scripts/release.py "$(BUMP)"

changelog: ## Create a missing CHANGELOG.md from Git tags and commit subjects
	@python3 scripts/release.py --bootstrap

HUGO ?= hugo
WRANGLER ?= npx --yes wrangler@4
PRETTIER ?= npx --yes prettier@3.9.10
FORMAT_PATHS := "content/**/*.{md,html,css,js,json,yaml,yml}" "layouts/**/*.html" "assets/**/*.{css,scss,js}" "static/**/*.{html,css,js,json,xml,svg}" ".github/workflows/**/*.yml" "*.md"

.PHONY: test

validate: fmt-check lint build ## Run formatting, Hugo diagnostics, and production build

fmt: ## Format supported text and source files
	$(PRETTIER) --write --no-error-on-unmatched-pattern $(FORMAT_PATHS)

fmt-check: ## Check formatting without changing files
	$(PRETTIER) --check --no-error-on-unmatched-pattern $(FORMAT_PATHS)

lint: ## Build with Hugo warnings treated as errors
	$(HUGO) --config hugo.toml --environment production --panicOnWarning --quiet

test: ## Hugo site has no unit-test suite
	@echo "No unit-test suite is configured for this Hugo site."

deps: ## Download Go and Hugo module dependencies
	go mod download
	$(HUGO) mod get

dev: ## Start the Hugo development server
	$(HUGO) server --config hugo.toml --disableFastRender

preview: ## Preview the production environment locally
	$(HUGO) server --config hugo.toml --environment production --disableFastRender

build: ## Build the production site using the Cloudflare build script
	bash scripts/build.sh

deploy: build ## Build and deploy the site to Cloudflare Workers
	$(WRANGLER) deploy --config wrangler.toml

migrate: ## Hugo sites do not own database migrations
	@echo "No database migrations are defined for $(APP)."

clean: ## Remove generated Hugo output
	rm -rf public resources/_gen
