.PHONY: base-apply platform-diff platform-apply

base-apply: ## Apply namespaces and StorageClass
	kubectl apply -k k8s/base

platform-diff: ## Show what helmfile would change (only the ArgoCD release; everything else is synced by ArgoCD)
	helmfile diff

platform-apply: ## Apply the helmfile releases (only ArgoCD; day-2 upgrades of ArgoCD itself)
	helmfile apply
