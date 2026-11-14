# DevOps Practice Platform

Production-parity local infrastructure platform running on **Minikube** (macOS, Docker driver, **Calico CNI** with NetworkPolicy isolation):
* **Ingress**: Traefik (LoadBalancer exposed on `127.0.0.1` via `minikube tunnel`).
* **Database**: CloudNativePG (high-availability 3-node PostgreSQL cluster, streaming replication, S3 WAL archiving, point-in-time recovery).
* **Object Storage**: RustFS (S3-compatible storage for database backups and Terraform state backend).
* **Secrets & Identity**: HashiCorp Vault (Transit auto-unseal, dynamic DB credentials, Vault Agent Injector, Vault Secrets Operator).
* **Monitoring**: Kube-Prometheus-Stack (Prometheus, Grafana with CNPG and Tasks-API dashboards, ServiceMonitors, Alert rules).
* **CI/CD**: Actions Runner Controller (ARC) backed by GitHub App with OIDC authentication.
* **GitOps**: ArgoCD (pull-based continuous delivery, automated secret syncing via VSO).
* **Application**: FastAPI `tasks-api` (non-root UID 10001, read-only rootfs, golden signals, dynamic Vault credentials).

---

## Requirements

* **Docker Desktop**: Minimum 10 GB allocated RAM, 4 CPUs.
* **CLI Utilities**: `minikube`, `kubectl`, `helm`, `helmfile`, `jq`, `terraform`, `uv`.

---

## Fresh Cluster Setup (Step-by-Step)

### Step 1. Start Cluster and Base Platform
```bash
# 1. Start Minikube with Calico CNI
make cluster-up

# 2. Deploy namespaces, object storage, database operator, and platform Helm releases
make up
```

### Step 2. Start Network Tunnel (in a separate terminal)
On macOS with Docker driver, `minikube tunnel` is required to route `LoadBalancer` traffic (Traefik on port 80/443):
```bash
make tunnel
```

### Step 3. Vault Bootstrap and PostgreSQL Grants
```bash
# 1. Initialize and unseal Vault (writes primary.vault-init.json and kms.vault-init.json)
make vault-bootstrap

# 2. Apply idempotent database roles and object grants
make db-grants

# 3. Interactively set initial password for the vault role (hashed via SCRAM on the client):
openssl rand -base64 32 | tr -d '\n' | pbcopy
make db-psql
# Inside psql session:
\password vault     # paste password from clipboard twice
\q
```

### Step 4. Apply Vault Terraform Modules
```bash
# Export environment variables:
export AWS_ACCESS_KEY_ID=$(kubectl get secret rustfs-root -n backup -o jsonpath='{.data.RUSTFS_ACCESS_KEY}' | base64 -d)
export AWS_SECRET_ACCESS_KEY=$(kubectl get secret rustfs-root -n backup -o jsonpath='{.data.RUSTFS_SECRET_KEY}' | base64 -d)
export VAULT_TOKEN=$(jq -r .root_token primary.vault-init.json)
export TF_VAR_admin_password="SuperSecretAdminPassword123!"
export TF_VAR_pg_vault_password="$(pbpaste)"

# 1) Apply bootstrap module (audit logging, GitHub Actions OIDC auth, admin policies):
VAULT_TF_DIR=infra/vault-bootstrap make vault-tf-local-init vault-tf-local-plan vault-tf-local-apply

# 2) Apply infrastructure roles (Kubernetes auth, VSO, Database dynamic engine, KV-v2):
VAULT_TF_DIR=infra/vault make vault-tf-local-init vault-tf-local-plan vault-tf-local-apply

# 3) Clear sensitive password from clipboard:
pbcopy </dev/null
```

### Step 5. Store Secrets in Vault KV
```bash
# 1) GitHub App secret for ARC runners:
kubectl exec -i -n vault vault-0 -- env VAULT_ADDR="http://127.0.0.1:8200" VAULT_TOKEN="$VAULT_TOKEN" \
  vault kv put secret/arc/github-app \
  github_app_id="5751777" \
  github_app_installation_id="181754790" \
  github_app_private_key=- < ~/Downloads/devops-practice-arc-runner.2026-11-13.private-key.pem

# 2) Repository credentials for ArgoCD GitOps:
kubectl exec -i -n vault vault-0 -- env VAULT_ADDR="http://127.0.0.1:8200" VAULT_TOKEN="$VAULT_TOKEN" \
  vault kv put secret/argocd/repo-devops \
  type="git" url="https://github.com/FatCaf/devops.git" username="FatCaf" password="<GITHUB_PAT>"

# 3) GHCR image pull secret:
kubectl exec -i -n vault vault-0 -- env VAULT_ADDR="http://127.0.0.1:8200" VAULT_TOKEN="$VAULT_TOKEN" \
  vault kv put secret/ghcr/pull username="fatcaf" token="<GHCR_TOKEN>"

# 4) S3 credentials for CI Terraform state:
kubectl exec -i -n vault vault-0 -- env VAULT_ADDR="http://127.0.0.1:8200" VAULT_TOKEN="$VAULT_TOKEN" \
  vault kv put secret/ci/terraform-state access_key_id="$AWS_ACCESS_KEY_ID" secret_access_key="$AWS_SECRET_ACCESS_KEY"
```

### Step 6. Launch ARC Runners and Deploy Application via ArgoCD
```bash
# 1) Start ARC runners:
make arc-apply

# 2) Apply ArgoCD application and VSO secrets:
make argocd-apply
```

---

## Web UI Access

| Service | Command | URL | Credentials |
|---|---|---|---|
| **ArgoCD UI** | `make argocd-ui` | `http://localhost:8080` | `admin` / Password: `make argocd-password` |
| **Grafana** | `make monitoring-ui-grafana` | `http://localhost:3000` | `admin` / Password: `make grafana-password` |
| **Prometheus** | `make monitoring-ui-prometheus` | `http://localhost:9090` | None |
| **Vault UI** | `make vault-ui` | `http://localhost:8200` | Token: root token from `primary.vault-init.json` |
| **RustFS S3** | `make storage-ui` | `http://localhost:9001` | Keys from `kubectl get secret rustfs-root -n backup` |

---

## Testing and Verification Drills

```bash
make test          # Comprehensive health check across cluster, database, and Vault
make test-app      # Automated smoke test of tasks-api endpoints via Traefik (requires make tunnel)
make test-failover # Automatic failover test of primary Postgres instance under load
make test-pitr     # Full point-in-time recovery (PITR) drill (~1 min)
make lint          # Linting for Kubernetes manifests, Terraform, Helm charts, and shell scripts
```

### NetworkPolicy Verification

Calico enforces strict default-deny NetworkPolicies:

```bash
# Negative test: unauthorized pod from default namespace cannot reach PostgreSQL (timed out):
kubectl run np-probe -n default --rm -i --restart=Never --image=busybox:1.37 -- \
  nc -zv -w 3 pg-rw.database.svc.cluster.local 5432

# Positive test: authorized pod with tasks-api label can reach PostgreSQL (open):
kubectl run np-probe -n application --rm -i --restart=Never --image=busybox:1.37 \
  --labels=app.kubernetes.io/name=tasks-api -- \
  nc -zv -w 3 pg-rw.database.svc.cluster.local 5432
```

---

## Restarting Without Losing Data

To stop and restart Minikube without data loss (data in Postgres, Vault, and RustFS persists on PVCs):
```bash
minikube stop
minikube start
make vault-kms-unseal   # Unseal KMS, primary Vault unseals automatically via Transit
make tunnel             # In a separate terminal
```
