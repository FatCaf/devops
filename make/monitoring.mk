.PHONY: monitoring-ui-prometheus monitoring-ui-grafana grafana-password

monitoring-ui-prometheus: ## Access to prometheus dashboard (http://localhost:9090)
	kubectl port-forward -n monitoring svc/kube-prometheus-stack-prometheus 9090:9090

monitoring-ui-grafana: ## Access to grafana dashboard (http://localhost:3000)
	kubectl port-forward -n monitoring svc/kube-prometheus-stack-grafana 3000:80

grafana-password: ## Print grafana admin password
	@kubectl get secret grafana-admin -n monitoring -o jsonpath='{.data.admin-password}' | base64 -d; echo
