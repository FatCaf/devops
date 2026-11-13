.PHONY: arc-apply arc-status

arc-apply: ## Apply VSO auth, GitHub App secret sync and network policy for ARC runners
	kubectl apply -k k8s/platform/arc
	kubectl wait --for=create secret/arc-github-app -n arc-runners --timeout=60s

arc-status: ## Show ARC controller, listener, runner set and runner pods
	kubectl get pods -n arc-systems
	kubectl get autoscalingrunnerset,ephemeralrunner,pods -n arc-runners
