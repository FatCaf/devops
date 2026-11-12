.PHONY: storage-apply storage-ui

storage-apply: ## Deploy RustFS object storage
	kubectl apply -k k8s/platform/object-storage/backup
	kubectl rollout status deploy/rustfs -n backup --timeout=180s
	kubectl wait --for=condition=complete job/rustfs-create-buckets -n backup --timeout=300s

storage-ui: ## Port-forward RustFS console to http://127.0.0.1:9001 (keep it open)
	kubectl port-forward -n backup svc/rustfs 9001:9001
