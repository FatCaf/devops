.PHONY: test test-cluster test-helm test-vault test-monitoring test-db test-backup test-storage test-pitr test-alerts test-failover

PROM_API := /api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:http-web/proxy/api/v1

test: test-cluster test-helm test-vault test-monitoring test-alerts test-storage test-db test-backup ## Run all non-destructive checks
	@echo "ALL CHECKS PASSED"

test-cluster: ## Node Ready and API healthy
	kubectl wait --for=condition=Ready nodes --all --timeout=30s
	kubectl get --raw='/readyz' && echo

test-helm: ## Every Helm release is deployed
	@helm list -A -o json | jq -e 'length > 0 and all(.[]; .status == "deployed")' >/dev/null \
		|| { helm list -A; echo "FAIL: not all releases are deployed"; exit 1; }
	@helm list -A

test-vault: ## vault-kms unsealed, vault-0 unsealed via transit
	@kubectl exec -n vault vault-kms-0 -- vault status -format=json | jq -e '.initialized and (.sealed | not)' >/dev/null \
		|| { echo "FAIL: vault-kms is sealed or not initialized (make vault-kms-unseal / make vault-bootstrap)"; exit 1; }
	@kubectl exec -n vault vault-0 -- vault status -format=json | jq -e '.initialized and (.sealed | not) and .type == "transit"' >/dev/null \
		|| { echo "FAIL: vault-0 is sealed, not initialized or not on transit seal"; exit 1; }
	@echo "vault-kms and vault-0 are unsealed, vault-0 uses transit"

test-monitoring: ## Grafana/Prometheus ready, CNPG metrics scraped from all instances
	kubectl wait --for=condition=Ready pod -n monitoring -l app.kubernetes.io/name=grafana --timeout=120s
	kubectl wait --for=condition=Ready pod -n monitoring -l app.kubernetes.io/name=prometheus --timeout=120s
	@kubectl get --raw '$(PROM_API)/query?query=cnpg_collector_up' \
		| jq -e '[.data.result[] | select(.value[1] == "1")] | length == 3' >/dev/null \
		|| { echo "FAIL: cnpg_collector_up is not 1 for 3 instances (PodMonitor?)"; exit 1; }
	@echo "cnpg_collector_up = 1 for 3 instances"

test-storage: ## RustFS rolled out and bucket job completed
	kubectl rollout status deploy/rustfs -n backup --timeout=60s
	kubectl wait --for=condition=complete job/rustfs-create-buckets -n backup --timeout=60s

test-db: ## Postgres cluster healthy with 3 ready instances and table tasks
	@kubectl get cluster pg -n database -o json \
		| jq -e '.status.phase == "Cluster in healthy state" and .status.readyInstances == 3' >/dev/null \
		|| { kubectl get cluster pg -n database; echo "FAIL: pg is not healthy with 3 ready instances"; exit 1; }
	@kubectl cnpg psql pg -n database -- tasks_db -Atc "SELECT to_regclass('public.tasks') IS NOT NULL;" 2>/dev/null | tr -d '\r' | grep -qx t \
		|| { echo "FAIL: table tasks is missing in tasks_db"; exit 1; }
	@echo "pg healthy, 3/3 ready, table tasks exists"

test-backup: ## WAL archiving works and at least one base backup completed
	@kubectl get cluster pg -n database -o json \
		| jq -e '.status.conditions[] | select(.type == "ContinuousArchiving") | .status == "True"' >/dev/null \
		|| { echo "FAIL: ContinuousArchiving is not True (bucket? sidecar OOM?)"; exit 1; }
	@kubectl get backups -n database -o json \
		| jq -e '[.items[] | select(.status.phase == "completed")] | length > 0' >/dev/null \
		|| { echo "FAIL: no completed backup yet (make db-backup)"; exit 1; }
	@echo "WAL archiving OK, completed backups present"

test-pitr: ## Full PITR drill on table pitr_drill (KEEP_RESTORE=1 keeps pg-restore)
	./scripts/pitr-drill.sh

test-alerts: ## CNPG alert rules loaded in Prometheus and none firing
	@kubectl get --raw '$(PROM_API)/rules?type=alert' \
		| jq -e '[.data.groups[] | select(.name == "cnpg.rules")] | length == 1' >/dev/null \
		|| { echo "FAIL: rule group cnpg.rules is not loaded (PrometheusRule pg-alerts, ruleSelector?)"; exit 1; }
	@kubectl get --raw '$(PROM_API)/alerts' \
		| jq -e '[.data.alerts[] | select(.state == "firing" and (.labels.alertname | startswith("CNPG")))] | length == 0' >/dev/null \
		|| { kubectl get --raw '$(PROM_API)/alerts' \
			| jq -r '.data.alerts[] | select(.state == "firing" and (.labels.alertname | startswith("CNPG"))) | "\(.labels.alertname) \(.labels.pod // .labels.job)"'; \
			echo "FAIL: CNPG alerts are firing"; exit 1; }
	@echo "rule group cnpg.rules loaded, no CNPG alerts firing"

test-failover: ## Delete the primary pod, measure switch time, verify data and recovery
	./scripts/failover-drill.sh
