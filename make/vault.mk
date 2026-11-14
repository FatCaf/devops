.PHONY: vault-apply vault-status vault-kms-unseal vault-ui vault-bootstrap vault-admin-login vault-tf-local-init vault-tf-local-plan vault-tf-local-apply

VAULT_TF_DIR ?= infra/vault-bootstrap
VAULT_USER ?= $(USER)
TUNNELS := ./scripts/with-vault-tunnels.sh
LOCAL_TF_ENV := VAULT_ADDR=http://127.0.0.1:18200 AWS_ENDPOINT_URL_S3=http://127.0.0.1:19000

vault-apply: ## Apply Vault network policies
	kubectl apply -f k8s/platform/vault/networkpolicy.yaml

vault-status: ## Show status of both Vaults
	-kubectl exec -n vault vault-kms-0 -- vault status
	-kubectl exec -n vault vault-0 -- vault status

vault-kms-unseal: ## Unseal vault-kms (prompts for the key)
	kubectl exec -it -n vault vault-kms-0 -- vault operator unseal

vault-ui: ## Port-forward primary Vault to http://127.0.0.1:8200 (keep it open)
	kubectl port-forward -n vault svc/vault 8200:8200

vault-bootstrap: ## Init both Vaults on a fresh cluster, keys go to *.vault-init.json
	./scripts/vault-bootstrap.sh

vault-admin-login: ## Break-glass: log in to vault-0 with userpass + TOTP, token goes to ~/.vault-token
	VAULT_ADDR=http://127.0.0.1:18200 $(TUNNELS) vault login -method=userpass username="$(VAULT_USER)"

vault-tf-local-init: ## Bootstrap, seed, break-glass only: terraform init in VAULT_TF_DIR through tunnels
	$(LOCAL_TF_ENV) $(TUNNELS) terraform -chdir=$(VAULT_TF_DIR) init

vault-tf-local-plan: ## Bootstrap, seed, break-glass only: plan VAULT_TF_DIR to VAULT_TF_DIR/tfplan
	$(LOCAL_TF_ENV) $(TUNNELS) terraform -chdir=$(VAULT_TF_DIR) plan -out=tfplan

vault-tf-local-apply: ## Bootstrap, seed, break-glass only: apply the plan saved by vault-tf-local-plan, then delete it
	$(LOCAL_TF_ENV) $(TUNNELS) terraform -chdir=$(VAULT_TF_DIR) apply tfplan
	rm -f $(VAULT_TF_DIR)/tfplan
