.PHONY: db-apply db-roles-wait db-grants db-grants-check db-migrate db-migration-new db-status db-psql db-backup db-backups db-wal db-wal-switch db-now db-restore-drill db-restore-status db-restore-psql db-restore-clean

BARMAN_PLUGIN := barman-cloud.cloudnative-pg.io
CLEAN_TARGET_TIME = $(shell printf '%s' '$(TARGET_TIME)' | tr -d '\r\n ')

db-apply: ## Hard-refresh the postgres Application (synced by ArgoCD) and wait until cluster pg is Ready
	@$(MAKE) --no-print-directory argocd-refresh APP=postgres
	kubectl wait --for=create cluster/pg -n database --timeout=300s
	kubectl wait --for=condition=Ready cluster/pg -n database --timeout=600s

db-roles-wait: ## Wait until CNPG has created roles tasks_app, tasks_rw and vault
	@for attempt in $$(seq 1 60); do \
		count=$$(kubectl exec -n database "$$(kubectl get pod -n database -l cnpg.io/cluster=pg,cnpg.io/instanceRole=primary -o name)" -c postgres -- \
			psql -XAtc "SELECT count(*) FROM pg_roles WHERE rolname IN ('tasks_app', 'tasks_rw', 'vault')" 2>/dev/null); \
		[ "$$count" = 3 ] && { echo "roles tasks_app, tasks_rw and vault exist"; exit 0; }; \
		sleep 5; \
	done; \
	echo "FAIL: roles tasks_app, tasks_rw and vault were not created in 300s (DatabaseRole status?)" >&2; exit 1

db-grants: ## Apply idempotent membership options for vault and default privileges for tasks_rw
	@kubectl exec -i -n database \
		"$$(kubectl get pod -n database -l cnpg.io/cluster=pg,cnpg.io/instanceRole=primary -o name)" \
		-c postgres -- psql -v ON_ERROR_STOP=1 -d tasks_db < k8s/platform/postgres/sql/tasks_rw.sql

db-grants-check: ## Show vault memberships; expect admin=t inherit=f set=f on tasks_rw and tasks_app, grantor postgres
	@kubectl exec -i -n database \
		"$$(kubectl get pod -n database -l cnpg.io/cluster=pg,cnpg.io/instanceRole=primary -o name)" \
		-c postgres -- psql -v ON_ERROR_STOP=1 -d tasks_db -c \
		"SELECT r.rolname AS role, g.rolname AS grantor, am.admin_option AS admin, am.inherit_option AS inherit, am.set_option AS set, m.rolinherit AS vault_rolinherit FROM pg_auth_members am JOIN pg_roles r ON r.oid = am.roleid JOIN pg_roles m ON m.oid = am.member JOIN pg_roles g ON g.oid = am.grantor WHERE m.rolname = 'vault' ORDER BY r.rolname, g.rolname;"

db-migrate: ## Run Alembic migrations with DB_* env (e.g. DB_RW_HOST=127.0.0.1 via kubectl port-forward svc/pg-rw -n database 5432)
	cd apps/api && uv run alembic upgrade head

db-migration-new: ## Create an Alembic revision (NAME=add_column REV_ID=0003)
	@[ -n "$(NAME)" ] && [ -n "$(REV_ID)" ] || { echo 'FAIL: NAME and REV_ID are required, e.g. make db-migration-new NAME=add_priority REV_ID=0003' >&2; exit 1; }
	cd apps/api && uv run alembic revision --rev-id "$(REV_ID)" -m "$(NAME)"

db-status: ## Check database status
	kubectl cnpg status pg -n database

db-psql: ## Enter into database
	kubectl cnpg psql pg -n database

db-backup: ## Take an on-demand base backup via barman plugin
	kubectl cnpg backup pg -n database --method=plugin --plugin-name=$(BARMAN_PLUGIN)

db-backups: ## List backups
	kubectl get backups -n database

db-wal: ## Show WAL position and archiver stats
	kubectl cnpg psql pg -n database -- -c "SELECT pg_current_wal_lsn(), pg_walfile_name(pg_current_wal_lsn());" -c "SELECT archived_count, failed_count, last_archived_wal, last_archived_time, last_failed_time FROM pg_stat_archiver;"

db-wal-switch: ## Close the current WAL segment so it gets archived now
	kubectl cnpg psql pg -n database -- -c "SELECT pg_switch_wal();"

db-now: ## Print current DB time in UTC (use as TARGET_TIME)
	@kubectl cnpg psql pg -n database -- -Atc "SELECT to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"');" | tr -d '\r'

db-restore-drill: ## PITR into new cluster pg-restore (TARGET_TIME=2026-01-01T00:00:00Z)
	@[[ "$(CLEAN_TARGET_TIME)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$$ ]] \
		|| { echo 'FAIL: TARGET_TIME in UTC is required, e.g. make db-restore-drill TARGET_TIME=$$(make -s db-now)' >&2; exit 1; }
	kubectl kustomize k8s/platform/postgres-restore \
		| sed 's|targetTime: .*|targetTime: "$(CLEAN_TARGET_TIME)"|' \
		| kubectl apply -f -

db-restore-status: ## Show restore cluster status
	kubectl cnpg status pg-restore -n database

db-restore-psql: ## Enter into restored database
	kubectl cnpg psql pg-restore -n database -- tasks_db

db-restore-clean: ## Delete the restore drill cluster
	kubectl delete -k k8s/platform/postgres-restore --ignore-not-found
