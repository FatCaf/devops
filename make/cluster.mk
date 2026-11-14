.PHONY: cluster-up cluster-down cluster-status tunnel

cluster-up: ## Create the minikube cluster
	minikube start \
		--driver=$(MINIKUBE_DRIVER) \
		--cpus=$(MINIKUBE_CPUS) \
		--memory=$(MINIKUBE_MEMORY) \
		--disk-size=$(MINIKUBE_DISK) \
		--kubernetes-version=$(K8S_VERSION) \
		--cni=$(MINIKUBE_CNI)
	kubectl wait --for=condition=Ready nodes --all --timeout=300s

cluster-down: ## Delete the whole cluster
	minikube delete

cluster-status: ## Show cluster and API status
	minikube status
	kubectl get nodes -o wide
	kubectl get --raw='/readyz?verbose'

tunnel: ## Tunnel for LoadBalancer services (keep it open)
	minikube tunnel
