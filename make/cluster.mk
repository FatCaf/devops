.PHONY: cluster-up cluster-down cluster-status tunnel

cluster-up: ansible-deps ## Create or start minikube with the versions.mk parameters (Ansible, leaves a running profile alone)
	$(ANSIBLE_RUN) ansible-playbook playbooks/minikube.yml

cluster-down: ## Delete the whole cluster
	minikube delete

cluster-status: ## Show cluster and API status
	minikube status
	kubectl get nodes -o wide
	kubectl get --raw='/readyz?verbose'

tunnel: ## Tunnel for LoadBalancer services (keep it open)
	minikube tunnel
