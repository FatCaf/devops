.PHONY: argocd-ui

argocd-ui: ## Open argocd ui
	kubectl port-forward svc/argocd-server -n argocd 8080:443
