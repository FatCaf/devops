.PHONY: base-apply

base-apply: ## Apply namespaces and StorageClass
	kubectl apply -k k8s/base
