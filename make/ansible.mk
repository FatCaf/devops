.PHONY: ansible-deps ansible-up ansible-check ansible-update ansible-lint

ANSIBLE_DIR := ansible
ANSIBLE_RUN := cd $(ANSIBLE_DIR) && uvx --from ansible-core --with kubernetes
COMPONENT ?=

ansible-deps: ## Install the pinned Ansible collections into ansible/collections
	$(ANSIBLE_RUN) ansible-galaxy collection install -r requirements.yml -p collections

ansible-up: ansible-deps ## Install the stage-8 stack on an empty minikube with Ansible (no Vault)
	$(ANSIBLE_RUN) ansible-playbook site.yml

ansible-check: ansible-deps ## Dry run of the Ansible stack: show what would change
	$(ANSIBLE_RUN) ansible-playbook site.yml --check --diff

ansible-update: ansible-deps ## Re-run one component playbook, e.g. make ansible-update COMPONENT=07-redis
	@test -n "$(COMPONENT)" || { echo "usage: make ansible-update COMPONENT=07-redis"; exit 1; }
	$(ANSIBLE_RUN) ansible-playbook playbooks/$(COMPONENT).yml

ansible-lint: ## Syntax check and ansible-lint for the Ansible playbooks
	$(ANSIBLE_RUN) ansible-playbook --syntax-check site.yml
	cd $(ANSIBLE_DIR) && uvx ansible-lint
