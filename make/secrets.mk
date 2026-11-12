.PHONY: secrets

secrets: ## Create generated secrets (RustFS, pg-backup-s3, grafana-admin) if missing
	@if kubectl get secret rustfs-root -n backup >/dev/null 2>&1; then \
		echo "rustfs-root and pg-backup-s3 already exist"; \
	else \
		ACCESS=$$(openssl rand -hex 12); SECRET=$$(openssl rand -base64 30); \
		kubectl create secret generic rustfs-root -n backup \
			--from-literal=RUSTFS_ACCESS_KEY="$$ACCESS" --from-literal=RUSTFS_SECRET_KEY="$$SECRET" && \
		kubectl create secret generic pg-backup-s3 -n database \
			--from-literal=ACCESS_KEY_ID="$$ACCESS" --from-literal=ACCESS_SECRET_KEY="$$SECRET"; \
	fi
	@if kubectl get secret grafana-admin -n monitoring >/dev/null 2>&1; then \
		echo "grafana-admin already exists"; \
	else \
		kubectl create secret generic grafana-admin -n monitoring \
			--from-literal=admin-user=admin --from-literal=admin-password="$$(openssl rand -base64 24)"; \
	fi
