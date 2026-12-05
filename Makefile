.DEFAULT_GOAL := help
SHELL := /bin/bash

include versions.mk
include make/*.mk

.PHONY: help up bootstrap-env-check

UP_STEPS := bootstrap-env-check cluster-up base-apply secrets storage-iam-keys storage-iam-sync argocd-install \
	argocd-bootstrap argocd-pre-vault-wait vault-ensure argocd-vault-wait db-roles-wait db-grants vault-terraform vault-kv-seed \
	argocd-platform-wait argocd-wait

help: ## Show all commands
	@grep -hE '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-20s\033[0m %s\n", $$1, $$2}'

up: $(UP_STEPS) ## Build the whole stack from an empty minikube, unattended (needs bootstrap.env)

bootstrap-env-check: ## Validate bootstrap.env and required CLI tools before anything is created
	@./scripts/bootstrap-env-check.sh
