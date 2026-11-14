.DEFAULT_GOAL := help
SHELL := /bin/bash

include versions.mk
include make/*.mk

.PHONY: help up

help: ## Show all commands
	@grep -hE '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-20s\033[0m %s\n", $$1, $$2}'

up: cluster-up base-apply secrets platform-apply storage-apply db-apply ## Bring up base platform (cluster, namespaces, helmfile, storage, database)
