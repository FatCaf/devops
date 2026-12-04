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
* **CLI Utilities**: `minikube`, `kubectl`, `helm`, `helmfile`, `jq`, `terraform`, `openssl`, `python3`, `nc`, `uv`.

---

## Fresh Cluster Setup

The whole stack is rebuilt from an empty minikube by one command. The only manual input is `bootstrap.env`.

### Step 1. Provide external secrets
```bash
cp bootstrap.env.example bootstrap.env
chmod 600 bootstrap.env
```

Fill in every key (the file is gitignored; `make up` refuses to start and names the missing keys):

| Key | Vault KV destination |
|---|---|
| `GITHUB_APP_ID`, `GITHUB_APP_INSTALLATION_ID`, `GITHUB_APP_PRIVATE_KEY_FILE` (path to the PEM) | `secret/arc/github-app` (`github_app_id`, `github_app_installation_id`, `github_app_private_key`) |
| `ARGOCD_REPO_URL`, `ARGOCD_REPO_USERNAME`, `ARGOCD_REPO_PASSWORD` (GitHub PAT) | `secret/argocd/repo-devops` (`type=git`, `url`, `username`, `password`) |
| `GHCR_USERNAME`, `GHCR_TOKEN` | `secret/ghcr/pull` (`username`, `token`) |

### Step 2. Build everything
```bash
make cluster-down   # only when replacing an existing cluster
make up
```

`make up` runs these steps in order, each of them is also a standalone target:

| Step | What it does |
|---|---|
| `bootstrap-env-check` | Validates `bootstrap.env`, the GitHub App PEM and the required CLI tools before anything is created |
| `cluster-up`, `base-apply`, `secrets` | Minikube with Calico, namespaces and StorageClass, generated RustFS root and Grafana admin secrets |
| `storage-iam-keys`, `storage-iam-sync` | Scoped RustFS user keys in `backup/rustfs-iam-users` and their consumer secrets (`database/pg-backup-s3`, `vault/vault-snapshot-s3`, `vault/vault-kms-backup-s3`) |
| `platform-core-apply` | Helm releases labelled `phase: core`: ArgoCD and vault-kms |
| `argocd-bootstrap` | Creates the `argocd/repo-devops` repository secret from `bootstrap.env` if absent (VSO takes it over later), applies the app-of-apps Application `root` (`k8s/argocd/root.yaml`) |
| `argocd-platform-wait` | Waits until `root` and its children in `k8s/argocd/apps` are Synced and Healthy, in sync waves: 0 `base`; 1 Traefik, cert-manager, CNPG, kube-prometheus-stack, ARC controller; 2 barman plugin; 3 RustFS (bucket and IAM Jobs run as PostSync hooks); 4 Postgres cluster `pg` |
| `vault-apply` | Vault NetworkPolicies, cert-manager TLS for vault and vault-kms, snapshot and vault-kms backup CronJobs, alerts, CA copied to consumer namespaces |
| `platform-vault-apply` | Primary Vault release (`phase: vault`) |
| `vault-ensure` | `vault-bootstrap` unless vault-0 is already initialised: inits vault-kms, transit auto-unseal, inits vault-0; keys and root tokens go to the login Keychain, account `devops-practice`: `vault-kms-0-unseal`, `vault-kms-0-root`, `vault-0-recovery`, `vault-0-root`. Legacy `*.vault-init.json` files of a previous cluster are moved to `~/vault-backups/<UTC timestamp>/` first |
| `db-roles-wait`, `db-grants` | Wait for managed roles, membership options for `vault` and default privileges for `tasks_rw` |
| `vault-terraform` | Applies `infra/vault-bootstrap` then `infra/vault` with the root token and the scoped `terraform-state-rw` RustFS key. Generates the Vault admin password into `.vault/admin-password`, enrols the admin in TOTP (QR code in `.vault/admin-totp.png`), and on the first run sets a random password for the postgres `vault` role as a SCRAM verifier; Vault rotates it right after creating the connection |
| `vault-kv-seed` | Generates `secret/redis`, `secret/rabbitmq` and `secret/rabbitmq-app` once, writes the `bootstrap.env` secrets, copies the scoped RustFS keys to `secret/ci/terraform-state` and `secret/ci/terraform-state-ro` for CI |
| `platform-vso-apply` | Vault Secrets Operator (`phase: vso`) |
| `redis-vso-apply`, `redis-apply`, `rabbitmq-vso-apply`, `rabbitmq-apply` | Secrets synced by VSO, then the Redis and RabbitMQ releases |
| `arc-apply`, `arc-runners-apply` | GitHub App secret via VSO, then the `arc-devops` runner scale set |
| `argocd-apply`, `argocd-wait` | Repository and GHCR secrets via VSO, Application `tasks-api`, wait for Synced and Healthy (migrations ran) |
| `vault-snapshot-now` | First Raft snapshot uploaded to RustFS |
| `vault-kms-backup-now` | First vault-kms file backend archive (`.tar.gz` + `.sha256`) uploaded to RustFS bucket `vault-kms-backups`; restoring it also needs the `vault-kms-0-unseal` Keychain item |

`platform-apply` still applies every helmfile release at once for day-2 changes. Platform components in `k8s/argocd/apps` change through git: commit, push, ArgoCD syncs `main`. `storage-apply` re-runs the RustFS bucket and IAM hooks, `db-apply` hard-refreshes the `postgres` Application and waits for `pg`.

All generated secrets and local files are never printed: Vault and Postgres receive them over stdin, `.vault/` is `0600`. Vault keys and root tokens live only in the login Keychain; `vault-terraform`, `vault-kv-seed` and `test-vault-config` read the root token from the `vault-0-root` item.

### Step 3. Start the network tunnel (separate terminal)
On macOS with the Docker driver, `minikube tunnel` routes `LoadBalancer` traffic (Traefik on ports 80/443):
```bash
make tunnel
```

### Step 4. Verify
```bash
make test
```

### Vault admin login
Scan `.vault/admin-totp.png` with an authenticator app once per cluster, then:
```bash
make vault-admin-login   # user admin_username from infra/vault-bootstrap/terraform.tfvars (VAULT_USER, defaults to $USER),
                         # password from .vault/admin-password, then the TOTP code
```

---

## Web UI Access

| Service | Command | URL | Credentials |
|---|---|---|---|
| **ArgoCD UI** | `make argocd-ui` | `http://localhost:8080` | `admin` / Password: `make argocd-password` |
| **Grafana** | `make monitoring-ui-grafana` | `http://localhost:3000` | `admin` / Password: `make grafana-password` |
| **Prometheus** | `make monitoring-ui-prometheus` | `http://localhost:9090` | None |
| **Vault UI** | `make vault-ui` | `https://localhost:8200` (self-signed CA: `make vault-ca-sync`, CA in `vault-ca` secret) | Userpass + TOTP (`make vault-admin-login`); break-glass: root token from Keychain item `vault-0-root` |
| **RustFS S3** | `make storage-ui` | `http://localhost:9001` | Keys from `kubectl get secret rustfs-root -n backup` |

---

## Testing and Verification Drills

```bash
make test          # Every non-destructive check: cluster, Helm, Traefik, certificates, Vault (seal, Raft/TLS, config,
                   # dynamic DB credentials), VSO, snapshots, vault-kms backups, monitoring, alerts, RustFS, Postgres, grants, backups,
                   # Redis, RabbitMQ, ARC, ArgoCD, tasks-api and worker
make test-queue    # Drill: stop the worker, queue 20 tasks, resume and drain (requires make tunnel)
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
make vault-resume       # After minikube stop/start only (after minikube delete run make up). Unseal KMS, reissue the autounseal token if it expired, wait for vault-0 to unseal via Transit
make tunnel             # In a separate terminal
```
