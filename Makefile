# bostud/deploys checks. `make lint test` is what CI runs.
SHELL := /bin/bash
.DEFAULT_GOAL := help

ACTIONLINT_IMAGE := rhysd/actionlint:1.7.12
SHELLCHECK_IMAGE := koalaman/shellcheck:v0.12.0
YQ_IMAGE := mikefarah/yq:4.55.1

.PHONY: help lint test test-deploy-app test-traefik test-secrets

help: ## Show available targets
	@grep -hE '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

lint: ## actionlint, shellcheck, compose config of the stack and the app templates
	ACTIONLINT_IMAGE=$(ACTIONLINT_IMAGE) SHELLCHECK_IMAGE=$(SHELLCHECK_IMAGE) tests/lint.sh

test: test-secrets test-deploy-app test-traefik ## All tests (Docker only)

test-deploy-app: ## deploy-app and backups against a simulated server (data survives releases)
	tests/deploy_app_test.sh

test-traefik: ## The traefik stack on spare ports: routing, middlewares, eventhub, dashboard
	tests/traefik_test.sh

test-secrets: ## Secret Manager steps of the workflows, run from the workflow files with stub gcloud/ssh
	YQ_IMAGE=$(YQ_IMAGE) tests/secrets_test.sh
