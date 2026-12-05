.PHONY: test-redis test-cache

test-redis: ## Test Redis pod health, exporter metrics, and network policies
	kubectl wait --for=condition=Ready pod -n cache -l app.kubernetes.io/name=redis --timeout=60s
	@echo "Verifying redis-cli ping inside pod..."
	@kubectl get secret redis-password -n cache -o jsonpath='{.data.password}' | base64 -d \
		| kubectl exec -i -n cache redis-master-0 -c redis -- sh -c 'read -r REDISCLI_AUTH; export REDISCLI_AUTH; exec redis-cli ping' \
		| grep -q "PONG" && echo "Redis ping: OK" || { echo "FAIL: redis-cli ping did not return PONG"; exit 1; }
	@echo "Verifying Prometheus redis-exporter scraping..."
	@kubectl get --raw '/api/v1/namespaces/monitoring/services/http:kube-prometheus-stack-prometheus:9090/proxy/api/v1/query?query=redis_up' \
		| jq -e '[.data.result[] | select(.value[1] == "1")] | length >= 1' >/dev/null \
		|| { echo "FAIL: redis_up is not 1 in Prometheus"; exit 1; }
	@echo "Redis healthy and monitored"

test-cache: ## Test Cache-Aside behavior (MISS on first GET, HIT on second GET)
	@echo "Creating test task for cache drill..."
	@TASK_ID=$$(curl -sf -X POST -H "Host: api.local" -H "Content-Type: application/json" \
		-d '{"title":"Cache Drill Task"}' \
		http://127.0.0.1/tasks | jq -r .id) && \
	echo "Created task ID: $$TASK_ID" && \
	echo "Step 1: First GET (expecting X-Cache: MISS)..." && \
	FIRST_HEADER=$$(curl -s -o /dev/null -D - -H "Host: api.local" http://127.0.0.1/tasks/$$TASK_ID | grep -i "x-cache:" | tr -d '\r') && \
	echo "$$FIRST_HEADER" && \
	echo "$$FIRST_HEADER" | grep -qi "MISS" || { echo "FAIL: First request did not return MISS"; exit 1; } && \
	echo "Step 2: Second GET (expecting X-Cache: HIT)..." && \
	SECOND_HEADER=$$(curl -s -o /dev/null -D - -H "Host: api.local" http://127.0.0.1/tasks/$$TASK_ID | grep -i "x-cache:" | tr -d '\r') && \
	echo "$$SECOND_HEADER" && \
	echo "$$SECOND_HEADER" | grep -qi "HIT" || { echo "FAIL: Second request did not return HIT"; exit 1; } && \
	echo "SUCCESS: Cache-Aside pattern verified (MISS -> HIT)!"
