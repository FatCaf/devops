.PHONY: monitoring-ui-prometheus monitoring-ui-grafana

monitoring-ui-prometheus: ## Access to prometheus dashboard
	kubectl port-forward -n monitoring svc/kube-prometheus-stack-prometheus 9090:9090

monitoring-ui-grafana: ## Access to grafana dashboard
	kubectl port-forward -n monitoring svc/kube-prometheus-stack-grafana 3000:80

