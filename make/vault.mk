.PHONY: vault-status vault-kms-unseal vault-ui vault-bootstrap

vault-status: ## Show status of both Vaults
	-kubectl exec -n vault vault-kms-0 -- vault status
	-kubectl exec -n vault vault-0 -- vault status

vault-kms-unseal: ## Unseal vault-kms (prompts for the key)
	kubectl exec -it -n vault vault-kms-0 -- vault operator unseal

vault-ui: ## Port-forward primary Vault to http://127.0.0.1:8200 (keep it open)
	kubectl port-forward -n vault svc/vault 8200:8200

vault-bootstrap: ## Init both Vaults on a fresh cluster, keys go to *.vault-init.json
	./scripts/vault-bootstrap.sh
