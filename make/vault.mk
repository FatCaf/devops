.PHONY: vault-apply vault-ca-sync vault-status vault-kms-unseal vault-resume vault-ui vault-bootstrap vault-ensure vault-terraform vault-tf-apply-bootstrap vault-tf-apply-infra vault-kv-seed vault-admin-login vault-snapshot-now vault-kms-backup-now vault-tf-local-init vault-tf-local-plan vault-tf-local-apply

VAULT_TF_DIR ?= infra/vault-bootstrap
VAULT_USER ?= $(USER)
VAULT_CA_SECRET_NAMESPACES := vault application vault-secrets-operator-system
VAULT_CA_CONFIGMAP_NAMESPACES := arc-runners
TUNNELS := ./scripts/with-vault-tunnels.sh
LOCAL_TF_ENV := VAULT_ADDR=https://127.0.0.1:18200 AWS_ENDPOINT_URL_S3=http://127.0.0.1:19000

vault-apply: ## Apply Vault network policies, cert-manager TLS (vault and vault-kms), snapshot and kms backup CronJobs and alerts, then sync the CA
	kubectl apply -k k8s/platform/vault
	kubectl wait --for=condition=Ready certificate/vault-ca certificate/vault-server certificate/vault-kms-server -n vault --timeout=120s
	$(MAKE) vault-ca-sync

vault-ca-sync: ## Copy the Vault CA certificate (public part only) to every namespace that talks to Vault
	@set -eo pipefail; \
	ca="$$(kubectl get secret vault-tls -n vault -o jsonpath='{.data.ca\.crt}' | base64 -d)"; \
	[ -n "$$ca" ] || { echo "FAIL: vault/vault-tls has no ca.crt yet (make vault-apply)" >&2; exit 1; }; \
	for ns in $(VAULT_CA_SECRET_NAMESPACES); do \
		kubectl create secret generic vault-ca -n "$$ns" --from-literal=ca.crt="$$ca" --dry-run=client -o yaml | kubectl apply -f -; \
	done; \
	for ns in $(VAULT_CA_CONFIGMAP_NAMESPACES); do \
		kubectl create configmap vault-ca -n "$$ns" --from-literal=ca.crt="$$ca" --dry-run=client -o yaml | kubectl apply -f -; \
	done

vault-status: ## Show status of both Vaults
	-kubectl exec -n vault vault-kms-0 -- vault status
	-kubectl exec -n vault vault-0 -- vault status

vault-kms-unseal: ## Unseal vault-kms (prompts for the key)
	kubectl exec -it -n vault vault-kms-0 -- vault operator unseal

vault-resume: ## After minikube start: unseal vault-kms with the key from Keychain, reissue an expired autounseal token, wait for vault-0 to unseal
	./scripts/vault-resume.sh

vault-ui: ## Port-forward primary Vault to https://127.0.0.1:8200 (keep it open, trust the CA in .vault/ca.crt)
	kubectl port-forward -n vault svc/vault 8200:8200

vault-bootstrap: ## Init both Vaults on a fresh cluster, keys and root tokens go to the login Keychain
	./scripts/vault-bootstrap.sh

vault-ensure: ## Bootstrap an uninitialised vault-0, resume a sealed one, skip an unsealed one
	@status="$$(kubectl exec -n vault vault-0 -c vault -- vault status -format=json 2>/dev/null || true)"; \
	if printf '%s' "$$status" | jq -e '.initialized and (.sealed | not)' >/dev/null 2>&1; then \
		echo "vault-0 is initialised and unsealed, skipping bootstrap"; \
	elif printf '%s' "$$status" | jq -e '.initialized' >/dev/null 2>&1; then \
		echo "vault-0 is initialised but sealed, running vault-resume"; \
		./scripts/vault-resume.sh; \
	else \
		./scripts/vault-bootstrap.sh; \
	fi

vault-terraform: vault-tf-apply-bootstrap vault-tf-apply-infra ## Apply both Vault Terraform modules non-interactively with the root token

vault-tf-apply-bootstrap: ## Apply infra/vault-bootstrap (audit, admin + TOTP enrolment, GitHub OIDC); admin password in .vault/
	@./scripts/vault-terraform.sh infra/vault-bootstrap

vault-tf-apply-infra: ## Apply infra/vault (KV, k8s auth, DB engine); sets the postgres vault password on first run
	@./scripts/vault-terraform.sh infra/vault

vault-kv-seed: ## Seed KV: generated redis/rabbitmq secrets if absent, bootstrap.env secrets, scoped CI state keys
	@./scripts/vault-kv-seed.sh

vault-admin-login: ## Break-glass: log in to vault-0 with userpass + TOTP, token goes to ~/.vault-token
	VAULT_ADDR=https://127.0.0.1:18200 $(TUNNELS) vault login -method=userpass username="$(VAULT_USER)"

vault-snapshot-now: ## Run the raft snapshot CronJob once and wait for the upload to RustFS
	@set -eo pipefail; \
	job="vault-snapshot-manual-$$(date +%s)"; \
	kubectl create job -n vault --from=cronjob/vault-snapshot "$$job"; \
	kubectl wait --for=condition=complete "job/$$job" -n vault --timeout=600s; \
	kubectl logs -n vault "job/$$job" --all-containers

vault-kms-backup-now: ## Run the vault-kms file backend backup CronJob once and wait for the upload to RustFS
	@set -eo pipefail; \
	job="vault-kms-backup-manual-$$(date +%s)"; \
	kubectl create job -n vault --from=cronjob/vault-kms-backup "$$job"; \
	kubectl wait --for=condition=complete "job/$$job" -n vault --timeout=600s; \
	kubectl logs -n vault "job/$$job" --all-containers

vault-tf-local-init: ## Bootstrap, seed, break-glass only: terraform init in VAULT_TF_DIR through tunnels
	$(LOCAL_TF_ENV) $(TUNNELS) terraform -chdir=$(VAULT_TF_DIR) init

vault-tf-local-plan: ## Bootstrap, seed, break-glass only: plan VAULT_TF_DIR to VAULT_TF_DIR/tfplan
	$(LOCAL_TF_ENV) $(TUNNELS) terraform -chdir=$(VAULT_TF_DIR) plan -out=tfplan

vault-tf-local-apply: ## Bootstrap, seed, break-glass only: apply the plan saved by vault-tf-local-plan, then delete it
	$(LOCAL_TF_ENV) $(TUNNELS) terraform -chdir=$(VAULT_TF_DIR) apply tfplan
	rm -f $(VAULT_TF_DIR)/tfplan
