.PHONY: secrets

secrets: ## Create generated secrets (RustFS root, grafana-admin) if missing; scoped RustFS keys come from storage-iam-keys
	@if kubectl get secret rustfs-root -n backup >/dev/null 2>&1; then \
		echo "rustfs-root already exists"; \
	else \
		kubectl create secret generic rustfs-root -n backup \
			--from-literal=RUSTFS_ACCESS_KEY="$$(openssl rand -hex 12)" --from-literal=RUSTFS_SECRET_KEY="$$(openssl rand -base64 30)"; \
	fi
	@if kubectl get secret grafana-admin -n monitoring >/dev/null 2>&1; then \
		echo "grafana-admin already exists"; \
	else \
		kubectl create secret generic grafana-admin -n monitoring \
			--from-literal=admin-user=admin --from-literal=admin-password="$$(openssl rand -base64 24)"; \
	fi
