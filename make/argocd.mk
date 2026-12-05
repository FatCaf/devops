.PHONY: argocd-ui argocd-password argocd-status argocd-sync argocd-wait argocd-install argocd-bootstrap argocd-platform-wait argocd-pre-vault-wait argocd-vault-wait argocd-refresh argocd-pause argocd-resume

ARGOCD_PRE_VAULT_WAVE := 4
ARGOCD_VAULT_WAVE := 8

argocd-ui: ## Open ArgoCD UI via port-forward (http://localhost:8080)
	kubectl port-forward svc/argocd-server -n argocd 8080:443

argocd-password: ## Print initial admin password for ArgoCD
	@kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo

argocd-status: ## Show status of ArgoCD applications
	kubectl get applications -n argocd

argocd-sync: ## Trigger hard refresh and sync for tasks-api in ArgoCD
	kubectl annotate application tasks-api -n argocd argocd.argoproj.io/refresh=hard --overwrite

argocd-install: ## Bootstrap ArgoCD with helm, chart repo/version/values read from k8s/argocd/apps/argocd.yaml; afterwards ArgoCD manages itself
	@./scripts/argocd-install.sh

argocd-bootstrap: ## Create the argocd/repo-devops secret from bootstrap.env if absent, then apply the root app-of-apps Application
	@./scripts/argocd-bootstrap.sh

argocd-platform-wait: ## Wait until root and every Application are Synced and Healthy, or only waves <= WAVE (ARGOCD_PLATFORM_TIMEOUT, default 1800s)
	@./scripts/argocd-platform-wait.sh $(WAVE)

argocd-pre-vault-wait: ## Wait for the Applications that do not need Vault (sync waves <= ARGOCD_PRE_VAULT_WAVE)
	@./scripts/argocd-platform-wait.sh $(ARGOCD_PRE_VAULT_WAVE)

argocd-vault-wait: ## Wait for trust-manager, Vault platform manifests, vault-kms, vault and VSO (sync waves <= ARGOCD_VAULT_WAVE); needs vault-ensure
	@./scripts/argocd-platform-wait.sh $(ARGOCD_VAULT_WAVE)

argocd-refresh: ## Hard-refresh one Application (APP=postgres)
	@[ -n "$(APP)" ] || { echo 'FAIL: APP is required, e.g. make argocd-refresh APP=postgres' >&2; exit 1; }
	kubectl annotate application "$(APP)" -n argocd argocd.argoproj.io/refresh=hard --overwrite

argocd-pause: ## Turn off auto-sync of root and one Application before manual kubectl changes to it (APP=vault)
	@[ -n "$(APP)" ] || { echo 'FAIL: APP is required, e.g. make argocd-pause APP=vault' >&2; exit 1; }
	kubectl patch application root -n argocd --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
	kubectl patch application "$(APP)" -n argocd --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'

argocd-resume: ## Re-apply root and every child Application from the local k8s/argocd (restores auto-sync even when root's sync waits on a paused child); root then reconciles them to main
	kubectl apply -k k8s/argocd

argocd-wait: ## Wait until tasks-api is Synced, its sync (migration hook) succeeded and its Deployments are Available
	kubectl wait --for=jsonpath='{.status.sync.status}'=Synced application/tasks-api -n argocd --timeout=600s
	kubectl wait --for=jsonpath='{.status.operationState.phase}'=Succeeded application/tasks-api -n argocd --timeout=600s
	kubectl wait --for=condition=Available deploy --all -n application --timeout=300s
