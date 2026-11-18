.PHONY: base-apply platform-diff platform-apply platform-core-apply platform-vault-apply platform-vso-apply

base-apply: ## Apply namespaces and StorageClass
	kubectl apply -k k8s/base

platform-diff: ## Show what helmfile would change
	helmfile diff

platform-apply: ## Apply all Helm releases (day-2; up applies them phase by phase)
	helmfile apply

platform-core-apply: ## Apply Helm releases labelled phase=core (ingress, cert-manager, CNPG, monitoring, ArgoCD, ARC controller, vault-kms)
	helmfile -l phase=core apply

platform-vault-apply: ## Apply the primary Vault release (phase=vault); needs make vault-apply first
	helmfile -l phase=vault apply

platform-vso-apply: ## Apply Vault Secrets Operator (phase=vso) and wait until it is available
	helmfile -l phase=vso apply
	kubectl wait --for=condition=Available deploy --all -n vault-secrets-operator-system --timeout=180s
