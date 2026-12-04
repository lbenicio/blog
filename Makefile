HUGO ?= hugo
WRANGLER ?= npx --yes wrangler@4

.DEFAULT_GOAL := help

.PHONY: help deps dev build deploy version clean

help: ## Show available targets
	@awk 'BEGIN {FS = ":.*##"} /^[a-zA-Z0-9_-]+:.*##/ {printf "\033[36m%-18s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

deps: ## Download Go and Hugo module dependencies
	go mod download
	$(HUGO) mod get

dev: ## Start the Hugo development server
	$(HUGO) server --config hugo.toml --disableFastRender

build: ## Build the production site using the Cloudflare build script
	bash scripts/build.sh

deploy: build ## Build and deploy the site to Cloudflare Workers
	$(WRANGLER) deploy --config wrangler.toml

version: ## Print the site version
	@version="$$(sed -nE 's/^version = "([^"]+)".*/\1/p' hugo.toml | head -1)"; if [ -z "$$version" ]; then version="$$(sed -nE 's/^\*\*Current version:\*\* `([^`]+)`.*/\1/p' README.md | head -1)"; fi; printf '%s\n' "$$version"

clean: ## Remove generated Hugo output
	rm -rf public resources/_gen
