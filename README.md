# devops-practice

Local platform on Minikube: Traefik ingress + FastAPI + PostgreSQL (CloudNativePG) + Redis + RabbitMQ + Prometheus/Grafana + Vault.

## Requirements

Docker Desktop (>= 10 GB RAM), minikube, kubectl, helm, helmfile, yamllint, kubeconform.

## Quick start

    make help
    make up
    make tunnel        # in a separate terminal

Vault bootstrap on a fresh cluster: `make vault-bootstrap`.

## Fresh cluster

Docker Desktop needs at least 9 GB of memory, minikube takes 8192 MB.

    make cluster-down
    make up                # cluster, namespaces, secrets, Helm releases, RustFS + bucket, Postgres
    make vault-bootstrap   # writes kms.vault-init.json and primary.vault-init.json
    make test              # non-destructive checks of the whole stack
    make test-pitr         # full point-in-time recovery drill (~1 min)
    make test-failover     # deletes the primary pod, measures switch time, waits for recovery
    make lint              # same checks as CI: yamllint, kubeconform, helmfile, promtool, shellcheck

After `make vault-bootstrap` move both `*.vault-init.json` files to a password manager and delete them.
Every bootstrap generates new keys, old ones do not work on a new cluster.

Grafana password (`make monitoring-ui-grafana`, user `admin`):

    kubectl get secret grafana-admin -n monitoring -o jsonpath='{.data.admin-password}' | base64 -d; echo

Restart without losing data (Vault, Postgres, backups stay on the volumes):

    minikube stop
    minikube start
    make vault-kms-unseal  # vault-0 unseals itself after that

The autounseal token has a 24h period. After a stop longer than that, vault-0 fails with `403 invalid token`
and needs a new token from vault-kms in Secret `vault/vault-kms-token`.

## Tests

| Target | Checks |
|---|---|
| `test-cluster` | node Ready, API `/readyz` |
| `test-helm` | every Helm release is `deployed` |
| `test-vault` | vault-kms unsealed, vault-0 unsealed via transit |
| `test-monitoring` | Grafana and Prometheus ready, `cnpg_collector_up` = 1 for 3 instances |
| `test-alerts` | rule group `cnpg.rules` loaded in Prometheus, no `CNPG*` alert firing |
| `test-storage` | RustFS rolled out, bucket job completed |
| `test-db` | `pg` healthy with 3 ready instances, table `tasks` exists |
| `test-backup` | WAL archiving works, at least one completed base backup |
| `test-pitr` | writes `pitr_drill`, drops it, restores `pg-restore` to the moment before, verifies rows, cleans up |
| `test-failover` | writes a marker, deletes the primary pod, prints switch time and timeline change, verifies the marker and a new write, waits for 3 ready instances and 2 streaming replicas |
| `smoke-check` | ingress, DNS and storage (needs `make smoke-apply` and `make tunnel`) |

## Documentation

- docs/repo-structure-plan.md
- docs/repo-tree-example.md
