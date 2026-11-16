.PHONY: rabbitmq-vso-apply rabbitmq-apply test-rabbitmq test-queue

TASKS_QUEUE ?= tasks.work

rabbitmq-vso-apply: ## Apply VaultAuth and VaultStaticSecret for RabbitMQ
	kubectl apply -k k8s/platform/rabbitmq/vso
	kubectl wait --for=condition=Ready vaultstaticsecret/rabbitmq-secret -n messaging --timeout=60s
	@echo "RabbitMQ secret successfully synced from Vault"

rabbitmq-apply: ## Apply RabbitMQ network policies, dashboard, and helmfile release
	kubectl apply -f k8s/platform/rabbitmq/networkpolicy.yaml
	kubectl apply -f k8s/platform/rabbitmq/dashboard.yaml
	helmfile -e default -l name=rabbitmq apply
	kubectl rollout status statefulset/rabbitmq -n messaging --timeout=180s

test-rabbitmq: ## Test RabbitMQ pod health, queue list, and prometheus metrics
	kubectl wait --for=condition=Ready pod -n messaging -l app.kubernetes.io/name=rabbitmq --timeout=60s
	@echo "Checking rabbitmqctl status..."
	@kubectl exec -n messaging rabbitmq-0 -c rabbitmq -- rabbitmqctl status >/dev/null && echo "RabbitMQ status: OK"
	@echo "Verifying Prometheus rabbitmq exporter scraping..."
	@kubectl get --raw '/api/v1/namespaces/monitoring/services/http:kube-prometheus-stack-prometheus:9090/proxy/api/v1/query?query=rabbitmq_build_info' \
		| jq -e '[.data.result[] | select(.value[1] == "1")] | length >= 1' >/dev/null \
		|| { echo "FAIL: rabbitmq_build_info is not 1 in Prometheus"; exit 1; }
	@echo "RabbitMQ healthy and monitored"

test-queue: ## Practical drill: scale worker to 0, create 20 tasks, verify queue depth, scale worker to 1, verify completed
	@echo "Step 1: Scaling tasks-api-worker to 0..."
	kubectl scale deploy tasks-api-worker -n application --replicas=0
	kubectl rollout status deploy/tasks-api-worker -n application --timeout=60s
	@echo "Step 2: Publishing 20 tasks to API..."
	@for i in $$(seq 1 20); do \
		curl -sf -X POST -H "Host: api.local" -H "Content-Type: application/json" \
			-d "{\"title\":\"Practical Drill Task $$i\"}" http://127.0.0.1/tasks >/dev/null || exit 1; \
	done
	@echo "Published 20 tasks!"
	@echo "Step 3: Checking messages accumulated in RabbitMQ queue '$(TASKS_QUEUE)'..."
	@COUNT=$$(kubectl exec -n messaging rabbitmq-0 -c rabbitmq -- rabbitmqctl list_queues name messages --no-table-headers 2>/dev/null | awk -v q="$(TASKS_QUEUE)" '$$1 == q {print $$2}') && \
	echo "Messages in queue '$(TASKS_QUEUE)': $$COUNT" && \
	[ "$$COUNT" -ge 20 ] || { echo "FAIL: Expected at least 20 messages in queue, found $$COUNT"; exit 1; }
	@echo "Queue depth verified (>= 20 messages accumulated)!"
	@echo "Step 4: Starting tasks-api-worker (scaling to 1)..."
	kubectl scale deploy tasks-api-worker -n application --replicas=1
	kubectl rollout status deploy/tasks-api-worker -n application --timeout=60s
	@echo "Waiting for worker to consume messages..."
	@for i in $$(seq 1 40); do \
		REMAINING=$$(kubectl exec -n messaging rabbitmq-0 -c rabbitmq -- rabbitmqctl list_queues name messages --no-table-headers 2>/dev/null | awk -v q="$(TASKS_QUEUE)" '$$1 == q {print $$2}') ; \
		if [ "$$REMAINING" = "0" ]; then \
			echo "SUCCESS: All 20 tasks processed and queue is empty!"; \
			exit 0; \
		fi; \
		echo "Remaining in queue: $$REMAINING (waiting 2s)..."; \
		sleep 2; \
	done; \
	echo "FAIL: Worker did not finish processing tasks in time"; exit 1
