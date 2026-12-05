.PHONY: ansible-deps host-setup host-check ansible-lint

ANSIBLE_DIR := ansible
ANSIBLE_RUN := cd $(ANSIBLE_DIR) && uvx --python $(ANSIBLE_PYTHON) --from ansible-core

ansible-deps: ## Install the pinned Ansible collections into ansible/collections
	$(ANSIBLE_RUN) ansible-galaxy collection install -r requirements.yml -p collections

host-setup: ansible-deps ## Prepare the macOS workstation: Homebrew CLI tools checked against versions.mk, then minikube
	$(ANSIBLE_RUN) ansible-playbook site.yml

host-check: ansible-deps ## Dry run of host-setup: show what would be installed or started
	$(ANSIBLE_RUN) ansible-playbook site.yml --check --diff

ansible-lint: ansible-deps ## Syntax check and ansible-lint (production profile) for the Ansible playbooks
	$(ANSIBLE_RUN) ansible-playbook --syntax-check site.yml
	cd $(ANSIBLE_DIR) && uvx --python $(ANSIBLE_PYTHON) ansible-lint
