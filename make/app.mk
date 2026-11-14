APP_IMAGE ?= ghcr.io/fatcaf/tasks-api
APP_TAG ?= $(shell git describe --always --dirty 2>/dev/null || echo "latest")

.PHONY: app-build app-logs app-restart app-vso-apply test-api test-app lint-chart

app-build: ## Build docker image locally
	docker build -t $(APP_IMAGE):$(APP_TAG) apps/api

app-logs: ## Follow application logs in JSON format
	kubectl logs -n application -l app.kubernetes.io/name=tasks-api -f --prefix

app-restart: ## Rolling restart of tasks-api deployment
	kubectl rollout restart deploy/tasks-api -n application
	kubectl rollout status deploy/tasks-api -n application

app-vso-apply: ## Apply VaultAuth and VaultStaticSecret for tasks-api
	kubectl apply -k k8s/apps/tasks-api/vso
	kubectl wait --for=jsonpath='{.type}'=kubernetes.io/dockerconfigjson secret/ghcr-pull -n application --timeout=60s

test-api: ## Run tests and linter locally in apps/api
	cd apps/api && uv sync --frozen && uv run pytest && uv run ruff check . && uv run ruff format --check .

test-app: ## Smoke test live application endpoints via Traefik (requires make tunnel)
	@echo "Checking /readyz endpoint..."
	@curl -sf -H "Host: api.local" http://127.0.0.1/readyz || (echo "Failed /readyz. Is 'make tunnel' running?" && exit 1)
	@echo "Creating test task..."
	@curl -sf -X POST -H "Host: api.local" -H "Content-Type: application/json" \
		-d '{"title":"Smoke test","description":"Automated make test-app"}' \
		http://127.0.0.1/tasks | grep -q "Smoke test" && echo "POST /tasks OK"
	@echo "All API tests passed!"

lint-chart: ## Lint tasks-api Helm chart
	helm lint apps/api/chart
