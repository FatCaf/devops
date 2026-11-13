.PHONY: app-pull-secret

app-pull-secret: ## Create ghcr-pull secret in application (needs GHCR_PULL_TOKEN)
	@test -n "$$GHCR_PULL_TOKEN" || { echo "FAIL: export GHCR_PULL_TOKEN (classic PAT, read:packages only)"; exit 2; }
	@kubectl create secret docker-registry ghcr-pull -n application \
		--docker-server=ghcr.io --docker-username=fatcaf --docker-password="$$GHCR_PULL_TOKEN" \
		--dry-run=client -o yaml | kubectl apply -f -
