.PHONY: test test-cluster test-helm test-traefik test-certs test-vault test-vault-raft test-vault-config test-vso test-vault-snapshot test-vault-kms-backup test-monitoring test-db test-db-grants test-backup test-storage test-arc test-argocd test-workloads test-pitr test-alerts test-failover

PROM_API := /api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:http-web/proxy/api/v1

TEST_STEPS := test-cluster test-helm test-traefik test-certs test-vault test-vault-raft test-vault-config test-vso \
	test-vault-snapshot test-vault-kms-backup test-monitoring test-alerts test-storage test-db test-db-grants test-backup \
	test-redis test-rabbitmq test-arc test-argocd test-workloads
EXPECTED_VAULT_STATIC_SECRETS := $(shell grep -rhE '^kind: VaultStaticSecret$$' k8s | wc -l | tr -d ' ')

test: $(TEST_STEPS) ## Run all non-destructive checks (drills test-queue, test-pitr, test-failover stay separate)
	@echo "ALL CHECKS PASSED"

test-cluster: ## Node Ready and API healthy
	kubectl wait --for=condition=Ready nodes --all --timeout=30s
	kubectl get --raw='/readyz' && echo

test-helm: ## The bootstrap Helm release argocd is the only one and it is deployed; every chart, ArgoCD included, is an ArgoCD Application (test-argocd)
	@helm list -A -o json | jq -e 'map(.name) == ["argocd"] and all(.[]; .status == "deployed")' >/dev/null \
		|| { helm list -A; echo "FAIL: expected exactly one deployed Helm release, argocd (leftover Helm releases fight ArgoCD)"; exit 1; }
	@echo "argocd is the only Helm release and it is deployed"

test-traefik: ## Traefik is available and tasks-api has a traefik Ingress
	kubectl wait --for=condition=Available deploy/traefik -n traefik --timeout=60s
	@kubectl get ingress -n application -o json \
		| jq -e '[.items[] | select(.spec.ingressClassName == "traefik")] | length >= 1' >/dev/null \
		|| { kubectl get ingress -n application; echo "FAIL: no traefik Ingress in namespace application"; exit 1; }
	@echo "traefik available, tasks-api Ingress uses class traefik"

test-certs: ## cert-manager is available and every Certificate is Ready
	kubectl wait --for=condition=Available deploy --all -n cert-manager --timeout=60s
	@kubectl get certificates -A -o json \
		| jq -e '(.items | length) > 0 and all(.items[]; any(.status.conditions[]?; .type == "Ready" and .status == "True"))' >/dev/null \
		|| { kubectl get certificates -A; echo "FAIL: not every Certificate is Ready"; exit 1; }
	@echo "every Certificate is Ready"

test-vault: ## vault-kms unsealed, vault-0 unsealed via transit
	@kubectl exec -n vault vault-kms-0 -- vault status -format=json | jq -e '.initialized and (.sealed | not)' >/dev/null \
		|| { echo "FAIL: vault-kms is sealed or not initialized (make vault-kms-unseal / make vault-bootstrap)"; exit 1; }
	@kubectl exec -n vault vault-0 -- vault status -format=json | jq -e '.initialized and (.sealed | not) and .type == "transit"' >/dev/null \
		|| { echo "FAIL: vault-0 is sealed, not initialized or not on transit seal"; exit 1; }
	@echo "vault-kms and vault-0 are unsealed, vault-0 uses transit"

test-vault-raft: ## vault-0 runs on Raft with HA; vault-active and vault-kms services pass TLS verification with the vault CA
	@kubectl exec -n vault vault-0 -c vault -- vault status -format=json \
		| jq -e '.storage_type == "raft" and .ha_enabled == true and ((.leader_address // "") | startswith("https://"))' >/dev/null \
		|| { echo "FAIL: vault-0 is not a Raft HA node with an https leader address"; exit 1; }
	@for target in https://127.0.0.1:8200,vault-active.vault.svc https://vault-kms.vault.svc:8200,vault-kms.vault.svc; do \
		kubectl exec -n vault vault-0 -c vault -- env VAULT_ADDR="$${target%%,*}" VAULT_TLS_SERVER_NAME="$${target#*,}" \
			VAULT_CACERT=/vault/userconfig/vault-tls/ca.crt vault status -format=json >/dev/null 2>&1 || [ $$? -eq 2 ] \
			|| { echo "FAIL: TLS verification of $${target#*,} at $${target%%,*} with the vault CA failed"; exit 1; }; \
	done
	@echo "vault-0 on Raft with HA; vault-active and vault-kms verified over TLS with the vault CA"

test-vault-config: ## Vault auth methods, audit, k8s roles, TOTP, KV paths and dynamic DB credentials (needs the vault-0-root Keychain item)
	@./scripts/test-vault-config.sh

test-vso: ## Every VaultStaticSecret is Ready and its destination Secret exists
	@kubectl get vaultstaticsecrets -A -o json \
		| jq -e --argjson want $(EXPECTED_VAULT_STATIC_SECRETS) '(.items | length) == $$want and all(.items[]; any(.status.conditions[]?; .type == "Ready" and .status == "True"))' >/dev/null \
		|| { kubectl get vaultstaticsecrets -A; echo "FAIL: expected $(EXPECTED_VAULT_STATIC_SECRETS) Ready VaultStaticSecrets"; exit 1; }
	@for target in $$(kubectl get vaultstaticsecrets -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.spec.destination.name}{" "}{end}'); do \
		kubectl get secret -n "$${target%%/*}" "$${target#*/}" >/dev/null || { echo "FAIL: secret $$target is missing"; exit 1; }; \
	done
	@echo "all VaultStaticSecrets Ready, destination secrets present"

test-vault-snapshot: ## Snapshot CronJob is active and its latest finished Job, if any, succeeded (first run on schedule or make vault-snapshot-now)
	@kubectl get cronjob vault-snapshot -n vault -o json | jq -e '.spec.suspend != true' >/dev/null \
		|| { echo "FAIL: CronJob vault/vault-snapshot is missing or suspended"; exit 1; }
	@kubectl get jobs -n vault -o json \
		| jq -e '[.items[] | select(any(.metadata.ownerReferences[]?; .kind == "CronJob" and .name == "vault-snapshot")) | select(any(.status.conditions[]?; (.type == "Complete" or .type == "Failed") and .status == "True"))] | sort_by(.metadata.creationTimestamp) | last | (. == null or any(.status.conditions[]?; .type == "Complete" and .status == "True"))' >/dev/null \
		|| { kubectl get jobs -n vault; echo "FAIL: latest finished vault-snapshot Job did not complete (make vault-snapshot-now)"; exit 1; }
	@echo "vault-snapshot CronJob active, latest finished snapshot Job (if any) completed"

test-vault-kms-backup: ## vault-kms backup CronJob is active and its latest finished Job, if any, succeeded (first run on schedule or make vault-kms-backup-now)
	@kubectl get cronjob vault-kms-backup -n vault -o json | jq -e '.spec.suspend != true' >/dev/null \
		|| { echo "FAIL: CronJob vault/vault-kms-backup is missing or suspended"; exit 1; }
	@kubectl get jobs -n vault -o json \
		| jq -e '[.items[] | select(any(.metadata.ownerReferences[]?; .kind == "CronJob" and .name == "vault-kms-backup")) | select(any(.status.conditions[]?; (.type == "Complete" or .type == "Failed") and .status == "True"))] | sort_by(.metadata.creationTimestamp) | last | (. == null or any(.status.conditions[]?; .type == "Complete" and .status == "True"))' >/dev/null \
		|| { kubectl get jobs -n vault; echo "FAIL: latest finished vault-kms-backup Job did not complete (make vault-kms-backup-now)"; exit 1; }
	@echo "vault-kms-backup CronJob active, latest finished kms backup Job (if any) completed"

test-monitoring: ## Grafana/Prometheus ready, CNPG metrics scraped from all instances
	kubectl wait --for=condition=Ready pod -n monitoring -l app.kubernetes.io/name=grafana --timeout=120s
	kubectl wait --for=condition=Ready pod -n monitoring -l app.kubernetes.io/name=prometheus --timeout=120s
	@kubectl get --raw '$(PROM_API)/query?query=cnpg_collector_up' \
		| jq -e '[.data.result[] | select(.value[1] == "1")] | length == 3' >/dev/null \
		|| { echo "FAIL: cnpg_collector_up is not 1 for 3 instances (PodMonitor?)"; exit 1; }
	@echo "cnpg_collector_up = 1 for 3 instances"

test-storage: ## RustFS rolled out, bucket and IAM jobs completed, consumers use scoped users
	kubectl rollout status deploy/rustfs -n backup --timeout=60s
	kubectl wait --for=condition=complete job/rustfs-create-buckets job/rustfs-iam -n backup --timeout=60s
	@[ "$$(kubectl get secret pg-backup-s3 -n database -o jsonpath='{.data.ACCESS_KEY_ID}' | base64 -d)" = pg-backups ] \
		|| { echo "FAIL: database/pg-backup-s3 does not use RustFS user pg-backups (make storage-iam-sync)"; exit 1; }
	@[ "$$(kubectl get secret vault-snapshot-s3 -n vault -o jsonpath='{.data.ACCESS_KEY_ID}' | base64 -d)" = vault-snapshots ] \
		|| { echo "FAIL: vault/vault-snapshot-s3 does not use RustFS user vault-snapshots (make storage-iam-sync)"; exit 1; }
	@[ "$$(kubectl get secret vault-kms-backup-s3 -n vault -o jsonpath='{.data.ACCESS_KEY_ID}' | base64 -d)" = vault-kms-backups ] \
		|| { echo "FAIL: vault/vault-kms-backup-s3 does not use RustFS user vault-kms-backups (make storage-iam-sync)"; exit 1; }
	@echo "RustFS ready, buckets and IAM users created, consumers use scoped users"

test-db: ## Postgres cluster healthy with 3 ready instances and table tasks
	@kubectl get cluster pg -n database -o json \
		| jq -e '.status.phase == "Cluster in healthy state" and .status.readyInstances == 3' >/dev/null \
		|| { kubectl get cluster pg -n database; echo "FAIL: pg is not healthy with 3 ready instances"; exit 1; }
	@kubectl cnpg psql pg -n database -- tasks_db -Atc "SELECT to_regclass('public.tasks') IS NOT NULL;" 2>/dev/null | tr -d '\r' | grep -qx t \
		|| { echo "FAIL: table tasks is missing in tasks_db"; exit 1; }
	@echo "pg healthy, 3/3 ready, table tasks exists"

test-db-grants: ## vault holds tasks_rw and tasks_app with ADMIN only (no INHERIT, no SET)
	@count=$$(kubectl exec -n database \
		"$$(kubectl get pod -n database -l cnpg.io/cluster=pg,cnpg.io/instanceRole=primary -o name)" \
		-c postgres -- psql -XAtq -d tasks_db -c \
		"SELECT count(*) FROM pg_auth_members am JOIN pg_roles r ON r.oid = am.roleid JOIN pg_roles m ON m.oid = am.member WHERE m.rolname = 'vault' AND r.rolname IN ('tasks_rw', 'tasks_app') AND am.admin_option AND NOT am.inherit_option AND NOT am.set_option;"); \
	[ "$$count" = 2 ] || { echo "FAIL: vault memberships on tasks_rw/tasks_app are not ADMIN-only (make db-grants-check; make db-grants re-runs the pg-grants hook)"; exit 1; }
	@echo "vault has ADMIN-only membership in tasks_rw and tasks_app"

test-backup: ## WAL archiving works and at least one base backup completed
	@kubectl get cluster pg -n database -o json \
		| jq -e '.status.conditions[] | select(.type == "ContinuousArchiving") | .status == "True"' >/dev/null \
		|| { echo "FAIL: ContinuousArchiving is not True (bucket? sidecar OOM?)"; exit 1; }
	@kubectl get backups -n database -o json \
		| jq -e '[.items[] | select(.status.phase == "completed")] | length > 0' >/dev/null \
		|| { echo "FAIL: no completed backup yet (make db-backup)"; exit 1; }
	@echo "WAL archiving OK, completed backups present"

test-arc: ## ARC controller available, listener Ready, runner scale set registered
	kubectl wait --for=condition=Available deploy --all -n arc-systems --timeout=120s
	kubectl wait --for=condition=Ready pod -n arc-systems -l app.kubernetes.io/component=runner-scale-set-listener --timeout=120s
	@kubectl get autoscalingrunnersets -n arc-runners -o json | jq -e '.items | length >= 1' >/dev/null \
		|| { echo "FAIL: no AutoscalingRunnerSet in arc-runners (make argocd-refresh APP=arc-runners)"; exit 1; }
	@echo "ARC controller and listener ready, runner scale set present"

test-argocd: ## ArgoCD available, root and one Application per file in k8s/argocd/apps, all Synced and Healthy
	kubectl wait --for=condition=Available deploy --all -n argocd --timeout=120s
	@want=$$(( $$(grep -lxF 'kind: Application' k8s/argocd/apps/*.yaml | wc -l) + 1 )); \
	kubectl get applications -n argocd -o json \
		| jq -e --argjson want "$$want" '(.items | length) == $$want and all(.items[]; .status.sync.status == "Synced" and .status.health.status == "Healthy")' >/dev/null \
		|| { kubectl get applications -n argocd; echo "FAIL: expected $$want Applications, all Synced and Healthy (make argocd-platform-wait)"; exit 1; }
	@echo "root and every Application are Synced and Healthy"

test-workloads: ## tasks-api and its worker are available and the worker consumes the tasks queue
	kubectl wait --for=condition=Available deploy/tasks-api deploy/tasks-api-worker -n application --timeout=120s
	@consumers=$$(kubectl exec -n messaging rabbitmq-0 -c rabbitmq -- rabbitmqctl list_queues name consumers --no-table-headers --quiet 2>/dev/null \
		| awk -v q="$(TASKS_QUEUE)" '$$1 == q {print $$2}'); \
	[ "$${consumers:-0}" -ge 1 ] || { echo "FAIL: queue $(TASKS_QUEUE) has no consumer (tasks-api-worker not connected?)"; exit 1; }
	@echo "tasks-api and worker available, $(TASKS_QUEUE) has a consumer"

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
