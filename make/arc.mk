.PHONY: arc-apply arc-runners-apply arc-status

arc-apply: ## Apply VSO auth, GitHub App secret sync and network policy for ARC runners
	kubectl apply -k k8s/platform/arc
	kubectl wait --for=create secret/arc-github-app -n arc-runners --timeout=60s

arc-runners-apply: ## Apply the arc-devops runner scale set release; needs arc-apply first
	helmfile -l name=arc-devops apply

arc-status: ## Show ARC controller, listener, runner set and runner pods
	kubectl get pods -n arc-systems
	kubectl get autoscalingrunnerset,ephemeralrunner,pods -n arc-runners
