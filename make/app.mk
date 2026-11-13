.PHONY: app-vso-apply

app-vso-apply: ## Apply VaultAuth and VaultStaticSecret for tasks-api
	kubectl apply -k k8s/apps/tasks-api/vso
	kubectl wait --for=jsonpath='{.type}'=kubernetes.io/dockerconfigjson secret/ghcr-pull -n application --timeout=60s
