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

* **Docker Desktop**: Minimum 10 GB allocated RAM, 4 CPUs (not installed by Ansible; `make host-setup` checks it is running with enough resources).
* **Homebrew** and **uv** (`uvx` runs Ansible without a local install).
* **CLI Utilities**: `make host-setup` installs them from Homebrew and checks their versions against `versions.mk`: `minikube`, `kubectl`, `helm`, `jq`, `terraform`, `vault`, `awscli`, `gh`, `kubectl-cnpg`, plus the `make lint` tools `kubeconform`, `yamllint`, `shellcheck`, `promtool`, `gitleaks`. `openssl`, `python3`, `nc` ship with macOS.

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
| `cluster-up`, `base-apply`, `secrets` | Minikube with Calico via `ansible/playbooks/minikube.yml` (a running profile is left alone), namespaces and StorageClass, generated RustFS root and Grafana admin secrets |
| `storage-iam-keys`, `storage-iam-sync` | Scoped RustFS user keys in `backup/rustfs-iam-users` and their consumer secrets (`database/pg-backup-s3`, `vault/vault-snapshot-s3`, `vault/vault-kms-backup-s3`) |
| `argocd-install` | Bootstrap `helm upgrade --install` of ArgoCD; chart repo, version and values are read from `k8s/argocd/apps/argocd.yaml`, the Application through which ArgoCD then manages itself |
| `argocd-bootstrap` | Creates the `argocd/repo-devops` repository secret from `bootstrap.env` if absent (VSO takes it over later), applies the app-of-apps Application `root` (`k8s/argocd/root.yaml`) |
| `argocd-pre-vault-wait` | Waits until the children of `root` in sync waves -2 to 4 are Synced and Healthy with no sync operation running: -2 `argocd` itself; 0 `base`; 1 Traefik, cert-manager, CNPG, kube-prometheus-stack, ARC controller; 2 barman plugin; 3 RustFS (bucket and IAM Jobs run as PostSync hooks); 4 Postgres cluster `pg`, its managed roles and the `pg-grants` PostSync hook Job. Meanwhile `root` goes on with wave 5 (`vault-platform`: Vault NetworkPolicies, cert-manager TLS for vault and vault-kms, snapshot and vault-kms backup CronJobs, alerts; `trust-manager` with Bundle `vault-ca`) and wave 6 (`vault-kms`), then stops: a sealed Vault pod is not Ready, so `vault-kms` stays Progressing |
| `vault-ensure` | Waits for ArgoCD to start `vault-kms-0`, then runs `vault-bootstrap` on a fresh cluster (or `vault-resume` when Vault is initialised but sealed): inits vault-kms, transit auto-unseal, inits vault-0 once ArgoCD has created it in wave 7; keys and root tokens go to the login Keychain, account `devops-practice`: `vault-kms-0-unseal`, `vault-kms-0-root`, `vault-0-recovery`, `vault-0-root`. Legacy `*.vault-init.json` files of a previous cluster are moved to `~/vault-backups/<UTC timestamp>/` first |
| `argocd-vault-wait` | Waits for sync waves 5-8: `vault-platform`, `trust-manager`, `vault-kms`, `vault` and the Vault Secrets Operator |
| `vault-terraform` | Applies `infra/vault-bootstrap` then `infra/vault` with the root token and the scoped `terraform-state-rw` RustFS key. Generates the Vault admin password into `.vault/admin-password`, enrols the admin in TOTP (QR code in `.vault/admin-totp.png`), and on the first run sets a random password for the postgres `vault` role as a SCRAM verifier; Vault rotates it right after creating the connection |
| `vault-kv-seed` | Generates `secret/redis`, `secret/rabbitmq` and `secret/rabbitmq-app` once, writes the `bootstrap.env` secrets, copies the scoped RustFS keys to `secret/ci/terraform-state` and `secret/ci/terraform-state-ro` for CI |
| `argocd-platform-wait` | Waits until `root` and every child are Synced and Healthy. Wave 9 (`redis`, `rabbitmq`, `arc-runners`, `argocd-repo`, `tasks-api-vso`: Helm releases plus their VaultAuth/VaultStaticSecret objects) becomes Healthy once VSO can read the seeded KV; wave 10 is `tasks-api` |
| `argocd-wait` | `tasks-api` Synced, its migration hook succeeded, Deployments Available |

The raft snapshot and vault-kms backup CronJobs first run on their schedule; `make vault-snapshot-now` and `make vault-kms-backup-now` run them on demand; finished backup Jobs expire after an hour. `make vault-kms-restore CONFIRM=yes [BACKUP=vault-kms-<ts>.tar.gz]` restores vault-kms from the latest (or the given) archive, wiping its volume first, then unseals it with the `vault-kms-0-unseal` Keychain item and checks that vault-0 auto-unseals through transit (runbook section 6.1). `make db-recover-rows TABLE=<table> TARGET_TIME=<UTC> [KEY=id] CONFIRM=yes` brings back rows deleted by mistake: it restores `pg-restore` at `TARGET_TIME`, inserts into the live `pg` every row whose `KEY` is missing there in one transaction, then deletes `pg-restore` ([PostgreSQL PITR runbook](docs/postgres-pitr-runbook.md)).

Everything except ArgoCD lives in `k8s/argocd/apps` and changes through git: commit, push, ArgoCD syncs `main`; `make argocd-refresh APP=<name>` forces a hard refresh. Before manual `kubectl` changes to an ArgoCD-managed object (scaling a Vault StatefulSet, suspending a CronJob), run `make argocd-pause APP=<name>`, otherwise self-heal reverts them; `make argocd-resume` restores auto-sync from git on root and every paused Application. ArgoCD upgrades itself: bump `targetRevision` in `k8s/argocd/apps/argocd.yaml` and push. `storage-apply` re-runs the RustFS bucket and IAM hooks, `db-apply` hard-refreshes the `postgres` Application and waits for `pg`, `db-grants` syncs it again to re-run the `pg-grants` hook.

The Vault CA (public part only) reaches its consumers through trust-manager: Bundle `vault-ca` (`k8s/platform/trust-manager/bundle.yaml`) reads `ca.crt` from `vault/vault-tls` and writes Secret and ConfigMap `vault-ca` (key `ca.crt`) into `vault`, `application`, `vault-secrets-operator-system` and `arc-runners`, and rewrites them when cert-manager renews the CA.

All generated secrets and local files are never printed: Vault and Postgres receive them over stdin, `.vault/` is `0600`. Vault keys and root tokens live only in the login Keychain; `vault-terraform`, `vault-kv-seed` and `test-vault-config` read the root token from the `vault-0-root` item.

### How the cluster is built

Only the steps that cannot live in git stay imperative in `make up`: the minikube cluster, namespaces and generated bootstrap secrets (`base-apply`, `secrets`, `storage-iam-*`), the bootstrap `helm` install of ArgoCD, the Vault init/unseal ceremony (`vault-ensure`, keys go to Keychain), Terraform for Vault (`vault-terraform`) and the KV seed (`vault-kv-seed`). Everything else is the app-of-apps `root` (`k8s/argocd/root.yaml`) syncing one Application per file in `k8s/argocd/apps`, in sync-wave order:

| Wave | Applications | Notes |
|---|---|---|
| -2 | `argocd` | ArgoCD manages its own Helm chart; no finalizer and `prune: false`, so deleting or breaking the Application never removes ArgoCD |
| -1 | repository secrets `repo-ghcr-arc`, `repo-bitnami-oci` | OCI Helm repositories |
| 0 | `base` | Namespaces, StorageClass |
| 1 | `traefik`, `cert-manager`, `cnpg`, `kube-prometheus-stack`, `arc-controller` | Operators and ingress |
| 2 | `plugin-barman-cloud` | CNPG backup plugin |
| 3 | `rustfs` | S3 storage; bucket and IAM PostSync hooks |
| 4 | `postgres` | Cluster `pg`, DatabaseRoles, NetworkPolicies, PostSync Job `pg-grants` (waits for the roles, then applies `k8s/platform/postgres/sql/tasks_rw.sql` as the CNPG superuser) |
| 5 | `vault-platform`, `trust-manager` | Vault TLS, NetworkPolicies, backup CronJobs, CA bundle |
| 6-7 | `vault-kms`, `vault` | Stay Progressing until `vault-ensure` unseals them |
| 8 | `vault-secrets-operator` | VSO |
| 9 | `redis`, `rabbitmq`, `arc-runners`, `argocd-repo`, `tasks-api-vso` | Healthy once VSO reads the seeded KV |
| 10 | `tasks-api` | Migration hook, API and worker |

### Workstation setup with Ansible

Ansible prepares the workstation (tools + minikube); ArgoCD owns everything inside the cluster.

```bash
make host-setup    # Homebrew CLI tools, version checks against versions.mk, then minikube
make host-check    # dry run with diff
make cluster-up    # only the minikube play (also the cluster step of make up)
make ansible-lint  # syntax check and ansible-lint, production profile
```

`ansible/playbooks/host.yml` (macOS only) requires Homebrew and a running Docker Desktop, installs missing formulae, then fails when `terraform` does not satisfy `~> TERRAFORM_VERSION`, `helm` has another major than `HELM_VERSION` or the `kubectl` client is more than one minor away from `K8S_VERSION`; other drift (`kubeconform`, `promtool`, `shellcheck`, `gitleaks`, `yamllint`) is a warning. `ansible/playbooks/minikube.yml` checks Docker CPUs and memory, leaves a running profile alone (warning when it differs from `versions.mk`), starts a stopped one and creates a missing one with the `versions.mk` flags. `host-setup` is not part of `make up`: `bootstrap-env-check` points to it when a tool is missing.

The stage-8 in-cluster playbooks were removed in favour of the ArgoCD app-of-apps (see PRs #13 and #14 in the history).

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
| **Vault UI** | `make vault-ui` | `https://localhost:8200` (self-signed CA in the `vault-ca` secret, distributed by trust-manager) | Userpass + TOTP (`make vault-admin-login`); break-glass: root token from Keychain item `vault-0-root` |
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
