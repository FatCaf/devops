.PHONY: storage-apply storage-iam-keys storage-iam-sync storage-ui storage-password

RUSTFS_IAM_USERS := pg-backups vault-snapshots vault-kms-backups terraform-state-rw terraform-state-ro

storage-apply: ## Deploy RustFS, buckets, IAM policies and scoped users, then sync consumer secrets
	@$(MAKE) --no-print-directory storage-iam-keys
	kubectl delete job rustfs-create-buckets rustfs-iam -n backup --ignore-not-found
	kubectl apply -k k8s/platform/object-storage/backup
	kubectl rollout status deploy/rustfs -n backup --timeout=180s
	kubectl wait --for=condition=complete job/rustfs-create-buckets job/rustfs-iam -n backup --timeout=300s
	@$(MAKE) --no-print-directory storage-iam-sync

storage-iam-keys: ## Ensure backup/rustfs-iam-users holds a secret key for every scoped RustFS user
	@kubectl get secret rustfs-iam-users -n backup >/dev/null 2>&1 || kubectl create secret generic rustfs-iam-users -n backup >/dev/null
	@for user in $(RUSTFS_IAM_USERS); do \
		if kubectl get secret rustfs-iam-users -n backup -o jsonpath="{.data.$$user}" | grep -q .; then continue; fi; \
		key=""; \
		case $$user in \
			pg-backups) \
				if [ "$$(kubectl get secret pg-backup-s3 -n database -o jsonpath='{.data.ACCESS_KEY_ID}' 2>/dev/null | base64 -d)" = pg-backups ]; then \
					key=$$(kubectl get secret pg-backup-s3 -n database -o jsonpath='{.data.ACCESS_SECRET_KEY}' | base64 -d); \
				fi ;; \
			vault-snapshots) \
				key=$$(kubectl get secret vault-snapshot-s3 -n vault -o jsonpath='{.data.ACCESS_SECRET_KEY}' 2>/dev/null | base64 -d) ;; \
			vault-kms-backups) \
				key=$$(kubectl get secret vault-kms-backup-s3 -n vault -o jsonpath='{.data.ACCESS_SECRET_KEY}' 2>/dev/null | base64 -d) ;; \
		esac; \
		[ -n "$$key" ] || key=$$(openssl rand -base64 30); \
		kubectl patch secret rustfs-iam-users -n backup --type merge -p "{\"stringData\":{\"$$user\":\"$$key\"}}" >/dev/null && \
		echo "rustfs-iam-users: key for $$user stored"; \
	done

storage-iam-sync: ## Copy scoped RustFS keys into consumer secrets (CI state keys go to Vault via vault-kv-seed)
	@KEY=$$(kubectl get secret rustfs-iam-users -n backup -o jsonpath='{.data.pg-backups}' | base64 -d) && \
	kubectl create secret generic pg-backup-s3 -n database \
		--from-literal=ACCESS_KEY_ID=pg-backups --from-literal=ACCESS_SECRET_KEY="$$KEY" \
		--dry-run=client -o yaml | kubectl apply -f - >/dev/null && \
	echo "database/pg-backup-s3 uses RustFS user pg-backups"
	@KEY=$$(kubectl get secret rustfs-iam-users -n backup -o jsonpath='{.data.vault-snapshots}' | base64 -d) && \
	kubectl create secret generic vault-snapshot-s3 -n vault \
		--from-literal=ACCESS_KEY_ID=vault-snapshots --from-literal=ACCESS_SECRET_KEY="$$KEY" \
		--dry-run=client -o yaml | kubectl apply -f - >/dev/null && \
	echo "vault/vault-snapshot-s3 uses RustFS user vault-snapshots"
	@KEY=$$(kubectl get secret rustfs-iam-users -n backup -o jsonpath='{.data.vault-kms-backups}' | base64 -d) && \
	kubectl create secret generic vault-kms-backup-s3 -n vault \
		--from-literal=ACCESS_KEY_ID=vault-kms-backups --from-literal=ACCESS_SECRET_KEY="$$KEY" \
		--dry-run=client -o yaml | kubectl apply -f - >/dev/null && \
	echo "vault/vault-kms-backup-s3 uses RustFS user vault-kms-backups"
	@echo "Terraform state keys for CI are copied into Vault by make vault-kv-seed"

storage-ui: ## Port-forward RustFS console to http://127.0.0.1:9001 (keep it open)
	kubectl port-forward -n backup svc/rustfs 9001:9001

storage-password: ## Print RustFS console root credentials
	@echo "user: $$(kubectl get secret rustfs-root -n backup -o jsonpath='{.data.RUSTFS_ACCESS_KEY}' | base64 -d)"
	@echo "pass: $$(kubectl get secret rustfs-root -n backup -o jsonpath='{.data.RUSTFS_SECRET_KEY}' | base64 -d)"
