.PHONY: lint lint-yaml lint-manifests lint-helm lint-rules lint-scripts test-scripts lint-terraform

CRDS_CATALOG := https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json
KUBECONFORM := kubeconform -strict -summary -schema-location default -schema-location '$(CRDS_CATALOG)'
MANIFEST_DIRS := k8s/argocd k8s/base k8s/smoke-tests k8s/platform/postgres k8s/platform/postgres-restore k8s/platform/object-storage/backup k8s/platform/vault \
	k8s/platform/trust-manager k8s/platform/redis k8s/platform/rabbitmq k8s/platform/arc k8s/platform/argocd k8s/apps/tasks-api/vso
PROMETHEUS_RULE_FILES := k8s/platform/postgres/prometheusrule.yaml k8s/platform/vault/prometheusrule.yaml
SHELL_SCRIPTS := $(wildcard scripts/*.sh scripts/tests/*.sh)
SCRIPT_TESTS := $(wildcard scripts/tests/*-test.sh)
TERRAFORM_ROOT_MODULES := infra/vault-bootstrap infra/vault

lint: lint-yaml lint-manifests lint-helm lint-rules lint-scripts lint-terraform ## Run the same checks as CI locally

lint-yaml: ## yamllint the whole repo
	yamllint --strict .

lint-manifests: ## kubeconform every kustomization, CRDs included
	@set -eo pipefail; for dir in $(MANIFEST_DIRS); do \
		echo "--- $$dir"; \
		kubectl kustomize "$$dir" | $(KUBECONFORM); \
	done

lint-helm: ## kubeconform of every Helm chart ArgoCD syncs, ArgoCD itself included (PyYAML via scripts/pyyaml.sh)
	set -o pipefail; ./scripts/render-argocd-helm.sh | $(KUBECONFORM) -skip CustomResourceDefinition

lint-rules: ## promtool check rules on every PrometheusRule spec (promtool $(PROMTOOL_VERSION) must be on PATH)
	@command -v promtool >/dev/null 2>&1 || { echo 'FAIL: promtool is missing; install Prometheus $(PROMTOOL_VERSION) tools (brew install prometheus) or rely on the CI rules job' >&2; exit 1; }
	@set -eo pipefail; for file in $(PROMETHEUS_RULE_FILES); do \
		echo "--- $$file"; \
		./scripts/pyyaml.sh -c 'import sys, yaml; yaml.safe_dump(yaml.safe_load(sys.stdin)["spec"], sys.stdout)' < "$$file" | promtool check rules; \
	done

lint-scripts: ## bash -n and shellcheck on scripts/*.sh
	@set -eo pipefail; for script in $(SHELL_SCRIPTS); do bash -n "$$script"; done
	shellcheck $(SHELL_SCRIPTS)

test-scripts: ## Unit tests for shell helpers in scripts/tests, no cluster needed
	@set -e; for test in $(SCRIPT_TESTS); do "$$test"; done

lint-terraform: ## terraform fmt -check and validate every root module, no backend access
	terraform fmt -check -recursive infra
	@set -eo pipefail; for dir in $(TERRAFORM_ROOT_MODULES); do \
		echo "--- $$dir"; \
		terraform -chdir="$$dir" init -backend=false -input=false >/dev/null; \
		terraform -chdir="$$dir" validate; \
	done

print-%:
	@echo '$($*)'
