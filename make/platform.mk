.PHONY: base-apply platform-diff platform-apply

base-apply: ## Apply namespaces and StorageClass
	kubectl apply -k k8s/base

platform-diff: ## Show what helmfile would change
	helmfile diff

platform-apply: ## Apply all Helm releases
	helmfile apply
