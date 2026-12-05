.PHONY: arc-status

arc-status: ## Show ARC controller, listener, runner set and runner pods
	kubectl get pods -n arc-systems
	kubectl get autoscalingrunnerset,ephemeralrunner,pods -n arc-runners
