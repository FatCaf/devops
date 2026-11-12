SMOKE_SELECTOR := app.kubernetes.io/part-of=smoke-tests

.PHONY: smoke-apply smoke-check smoke-delete

smoke-apply: ## Deploy smoke tests
	kubectl apply -k k8s/smoke-tests
	kubectl wait -n application --for=condition=Ready pod -l $(SMOKE_SELECTOR) --timeout=180s

smoke-check: ## Check ingress, DNS and storage (requires make tunnel)
	curl -fsS -H "Host: hello.local" http://127.0.0.1/
	@echo
	kubectl exec -n application dnsutils -- nslookup kube-dns.kube-system.svc.cluster.local
	kubectl exec -n application pvc-test -- cat /data/log

smoke-delete: ## Delete smoke tests
	kubectl delete -k k8s/smoke-tests --ignore-not-found
