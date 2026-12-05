.PHONY: argocd-ui argocd-password argocd-status argocd-sync argocd-apply argocd-wait argocd-bootstrap argocd-platform-wait argocd-refresh

argocd-ui: ## Open ArgoCD UI via port-forward (http://localhost:8080)
	kubectl port-forward svc/argocd-server -n argocd 8080:443

argocd-password: ## Print initial admin password for ArgoCD
	@kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo

argocd-status: ## Show status of ArgoCD applications
	kubectl get applications -n argocd

argocd-sync: ## Trigger hard refresh and sync for tasks-api in ArgoCD
	kubectl annotate application tasks-api -n argocd argocd.argoproj.io/refresh=hard --overwrite

argocd-bootstrap: ## Create the argocd/repo-devops secret from bootstrap.env if absent, then apply the root app-of-apps Application
	@./scripts/argocd-bootstrap.sh

argocd-platform-wait: ## Wait until root and every platform Application are Synced and Healthy (ARGOCD_PLATFORM_TIMEOUT, default 1800s)
	@./scripts/argocd-platform-wait.sh

argocd-refresh: ## Hard-refresh one Application (APP=postgres)
	@[ -n "$(APP)" ] || { echo 'FAIL: APP is required, e.g. make argocd-refresh APP=postgres' >&2; exit 1; }
	kubectl annotate application "$(APP)" -n argocd argocd.argoproj.io/refresh=hard --overwrite

argocd-apply: ## Apply ArgoCD VSO auth, repo secret sync, and Application manifests
	kubectl apply -f k8s/platform/argocd/vaultauth.yaml
	kubectl apply -f k8s/platform/argocd/vss-repo.yaml
	kubectl apply -k k8s/apps/tasks-api/vso
	kubectl apply -f k8s/apps/tasks-api/argocd-app.yaml

argocd-wait: ## Wait until tasks-api is Synced, its sync (migration hook) succeeded and its Deployments are Available
	kubectl wait --for=jsonpath='{.status.sync.status}'=Synced application/tasks-api -n argocd --timeout=600s
	kubectl wait --for=jsonpath='{.status.operationState.phase}'=Succeeded application/tasks-api -n argocd --timeout=600s
	kubectl wait --for=condition=Available deploy --all -n application --timeout=300s
