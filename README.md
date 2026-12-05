# DevOps Practice Platform

A production-style platform on a single local **Minikube** node (macOS, Docker driver, Calico CNI with default-deny NetworkPolicies). It runs a FastAPI service `tasks-api` with its worker on a 3-instance CloudNativePG cluster, Redis and RabbitMQ, behind Traefik. Secrets come from HashiCorp Vault (transit auto-unseal, dynamic database credentials), backups go to S3-compatible RustFS, metrics to kube-prometheus-stack, and CI jobs run on in-cluster GitHub Actions runners (ARC). Everything inside the cluster is delivered by ArgoCD from this repository.

## Architecture

How changes get into the cluster:

```mermaid
flowchart LR
    dev["Developer"]

    subgraph laptop["Workstation (macOS)"]
        ansible["Ansible<br/>make host-setup / cluster-up"]
        make["make up"]
        keychain[("Keychain<br/>unseal keys, root tokens")]
    end

    subgraph github["GitHub"]
        repo[("FatCaf/devops<br/>main")]
        ci["ci.yml<br/>lint, kubeconform, gitleaks"]
        image["image.yml<br/>multi-arch build"]
        tfwf["vault-terraform.yml<br/>plan on PR, apply on main"]
        ghcr[("GHCR<br/>tasks-api image")]
    end

    subgraph k8s["Minikube cluster"]
        argocd["ArgoCD<br/>root app-of-apps"]
        runner["ARC runner<br/>arc-devops"]
        vault["Vault"]
        platform["Platform and app<br/>Applications, waves -2..10"]
    end

    dev -->|push / PR| repo
    repo --> ci
    repo --> image
    image -->|push| ghcr
    image -->|bump appVersion| repo
    repo --> tfwf
    tfwf -->|runs on| runner
    runner -->|"terraform, JWT auth"| vault

    ansible -->|creates| k8s
    make -->|helm install, root.yaml| argocd
    make -->|"init / unseal ceremony"| vault
    make <--> keychain

    argocd -->|watches main| repo
    argocd -->|syncs| platform
    platform -->|pulls image| ghcr
```

What talks to what at runtime:

```mermaid
flowchart LR
    client["Client"] -->|"HTTP via make tunnel"| traefik["Traefik"]

    subgraph app["ns application"]
        api["tasks-api<br/>+ Vault Agent"]
        worker["tasks-worker<br/>+ Vault Agent"]
    end

    subgraph data["Data"]
        pg[("CloudNativePG pg<br/>3 instances<br/>pg-rw / pg-ro")]
        redis[("Redis")]
        rmq[("RabbitMQ<br/>queue tasks.work")]
    end

    subgraph sec["ns vault"]
        vault["vault-0<br/>raft, TLS"]
        kms["vault-kms<br/>transit"]
        vso["Vault Secrets Operator"]
    end

    rustfs[("RustFS S3<br/>pg-backups, vault-snapshots,<br/>vault-kms-backups, terraform-state")]
    prom["Prometheus + Grafana"]

    traefik --> api
    api -->|"rw / ro pools"| pg
    api -->|cache| redis
    api -->|publish| rmq
    rmq -->|consume| worker
    worker --> pg

    api -.->|"dynamic DB creds,<br/>redis / rabbitmq passwords"| vault
    worker -.-> vault
    vault -->|auto-unseal| kms
    vault -->|"DB engine creates<br/>short-lived users"| pg
    vso -.->|"reads KV"| vault
    vso -->|"Secrets for redis, rabbitmq,<br/>ghcr pull, ArgoCD repo, ARC"| data

    pg -->|"WAL + daily base backup<br/>barman-cloud"| rustfs
    vault -->|"raft snapshot every 6h"| rustfs
    kms -->|"file backup daily"| rustfs

    prom -.->|scrapes| api
    prom -.->|scrapes| pg
    prom -.->|scrapes| redis
    prom -.->|scrapes| rmq
```

| Layer | Owner | What it does |
|---|---|---|
| Workstation and cluster | Ansible (`ansible/`) | Installs CLI tools with Homebrew, checks them against `versions.mk`, creates or starts minikube |
| Cluster bootstrap | `make up` | Namespaces, generated secrets, scoped RustFS keys, bootstrap `helm install` of ArgoCD, root Application |
| Everything in the cluster | ArgoCD app-of-apps | `root` (`k8s/argocd/root.yaml`) syncs one Application per file in `k8s/argocd/apps`, ArgoCD itself included |
| Vault unseal ceremony | Manual-by-script (`make vault-ensure`) | Initialises `vault-kms` and `vault`; unseal keys and root tokens go to the macOS login Keychain, never to files |
| Vault configuration | Terraform (`infra/`) | `infra/vault-bootstrap`: audit, admin with TOTP, GitHub JWT auth. `infra/vault`: KV, Kubernetes auth, database engine, policies. No secret values in Terraform |
| Secret values | `make vault-kv-seed` | Writes `bootstrap.env` values and generated passwords into Vault KV |
| Secret delivery | VSO and Vault Agent | Vault Secrets Operator syncs KV into Kubernetes Secrets; Vault Agent injects dynamic DB credentials into `tasks-api` |

ArgoCD sync waves:

| Wave | Applications |
|---|---|
| -2 | `argocd` (manages its own chart, `prune: false`, no finalizer) |
| -1 | `repo-ghcr-arc`, `repo-bitnami-oci` (OCI Helm repositories) |
| 0 | `base` (namespaces, StorageClass) |
| 1 | `traefik`, `cert-manager`, `cnpg`, `kube-prometheus-stack`, `arc-controller` |
| 2 | `plugin-barman-cloud` |
| 3 | `rustfs` (bucket and IAM PostSync hooks) |
| 4 | `postgres` (cluster `pg`, roles, NetworkPolicies, `pg-grants` PostSync Job) |
| 5 | `vault-platform` (TLS, NetworkPolicies, backup CronJobs, alerts), `trust-manager` (Bundle `vault-ca`) |
| 6-7 | `vault-kms`, `vault` (Progressing until `vault-ensure` unseals them) |
| 8 | `vault-secrets-operator` |
| 9 | `redis`, `rabbitmq`, `arc-runners`, `argocd-repo`, `tasks-api-vso` |
| 10 | `tasks-api` (chart in `apps/api/chart`, migration hook, API and worker) |

GitHub Actions (`.github/workflows`):

- `ci.yml`: yamllint, kubeconform of manifests and Helm charts, promtool, shellcheck, gitleaks, terraform fmt/validate.
- `image.yml`: builds the multi-arch `tasks-api` image to GHCR and bumps `appVersion` in `apps/api/chart/Chart.yaml`; ArgoCD rolls it out.
- `vault-terraform.yml`: for changes in `infra/vault`, runs `terraform plan` on pull requests and `apply` on `main`, on the in-cluster ARC runner `arc-devops`, authenticated to Vault with the GitHub JWT (roles `terraform-plan` and `terraform-apply`); state lives in RustFS.

## Requirements

- macOS with Homebrew, `uv` (Ansible runs through `uvx`) and Docker Desktop with at least 4 CPUs and 9 GB RAM (minikube takes `MINIKUBE_CPUS=4` and `MINIKUBE_MEMORY=8192` from `versions.mk`; `make cluster-up` checks this).
- Everything else is installed and version-checked by:

```bash
make host-setup   # Homebrew CLI tools checked against versions.mk, then minikube
make host-check   # dry run with diff
```

## Fresh cluster

1. Provide external secrets. The file is gitignored; `make bootstrap-env-check` (first step of `make up`) names missing keys and tools.

   ```bash
   cp bootstrap.env.example bootstrap.env
   chmod 600 bootstrap.env
   ```

   It holds the GitHub App for ARC (`GITHUB_APP_*`), the repository credentials for ArgoCD (`ARGOCD_REPO_*`) and the GHCR pull token (`GHCR_*`).

2. Build everything (`make cluster-down` first only when replacing an existing cluster):

   ```bash
   make up
   ```

   Each step is also a standalone target:

   | Step | What it does |
   |---|---|
   | `bootstrap-env-check` | Validates `bootstrap.env`, the GitHub App key and required CLI tools |
   | `cluster-up` | Minikube via `ansible/playbooks/minikube.yml`; a running profile is left alone |
   | `base-apply`, `secrets` | Namespaces, StorageClass, generated RustFS root and Grafana admin secrets |
   | `storage-iam-keys`, `storage-iam-sync` | Scoped RustFS users and their consumer secrets |
   | `argocd-install`, `argocd-bootstrap` | Bootstrap Helm install of ArgoCD, repository secret, root Application |
   | `argocd-pre-vault-wait` | Waits for waves up to 4 |
   | `vault-ensure` | Initialises fresh Vaults (or resumes sealed ones); keys go to the Keychain |
   | `argocd-vault-wait` | Waits for waves 5-8 |
   | `vault-terraform` | Applies `infra/vault-bootstrap` and `infra/vault`; admin password and TOTP QR code go to `.vault/` |
   | `vault-kv-seed` | Seeds KV from `bootstrap.env`, generated passwords and CI state keys |
   | `argocd-platform-wait`, `argocd-wait` | Every Application Synced and Healthy, `tasks-api` migrated and Available |

3. In a separate terminal, route LoadBalancer traffic to Traefik on `127.0.0.1`:

   ```bash
   make tunnel
   ```

4. Verify:

   ```bash
   make test
   ```

## Day-2 operations

### Web UIs

| Service | Command | URL | Credentials |
|---|---|---|---|
| ArgoCD | `make argocd-ui` | `http://localhost:8080` | `admin`, `make argocd-password` |
| Grafana | `make monitoring-ui-grafana` | `http://localhost:3000` | `admin`, `make grafana-password` |
| Prometheus | `make monitoring-ui-prometheus` | `http://localhost:9090` | none |
| Vault | `make vault-ui` | `https://127.0.0.1:8200` (CA in `.vault/ca.crt`) | `make vault-admin-login` |
| RustFS | `make storage-ui` | `http://127.0.0.1:9001` | `make storage-password` |
| RabbitMQ | `make rabbitmq-ui` | `http://localhost:15672` | `make rabbitmq-password` |

### ArgoCD

Changes flow through git: commit, push, ArgoCD syncs `main`. `make argocd-status` lists Applications, `make argocd-refresh APP=<name>` forces a hard refresh. Before a manual `kubectl` change to a managed object (scaling a StatefulSet, suspending a CronJob) run `make argocd-pause APP=<name>`, otherwise self-heal reverts it; `make argocd-resume` restores auto-sync everywhere. ArgoCD upgrades itself: bump `targetRevision` in `k8s/argocd/apps/argocd.yaml` and push.

### Vault

- `make vault-status` shows both Vaults; `make vault-admin-login` logs in with userpass and TOTP (scan `.vault/admin-totp.png` once per cluster).
- Break-glass root token: Keychain item `vault-0-root`, account `devops-practice`.
- Vault configuration changes go through a pull request on `infra/vault` (plan in CI, apply on merge); `infra/vault-bootstrap` is applied locally with `make vault-terraform`.

### Restart without losing data

Postgres, Vault and RustFS data live on PVCs and survive a stop:

```bash
minikube stop
minikube start
make vault-resume   # unseal vault-kms from the Keychain, wait for vault-0 to auto-unseal
make tunnel
```

After `minikube delete` the volumes are gone: run `make up`.

## Backups and recovery

| What | How | Where (RustFS) | Schedule |
|---|---|---|---|
| Postgres WAL | CNPG barman-cloud plugin, continuous | `pg-backups` | continuous, `make db-wal-switch` on demand |
| Postgres base backup | `ScheduledBackup` | `pg-backups` (retention 7d) | daily 03:00, `make db-backup` on demand |
| Vault raft snapshot | CronJob | `vault-snapshots` | every 6 h, `make vault-snapshot-now` on demand |
| vault-kms file backend | CronJob | `vault-kms-backups` | daily 02:45, `make vault-kms-backup-now` on demand |

One-command restores:

- Rows deleted by mistake: `make db-recover-rows TABLE=<table> TARGET_TIME=<UTC> [KEY=id] CONFIRM=yes` restores `pg-restore` at `TARGET_TIME`, inserts the missing rows into `pg` in one transaction, then deletes `pg-restore`. `make db-now` prints a usable timestamp. See the [PostgreSQL PITR runbook](docs/postgres-pitr-runbook.md).
- Lost vault-kms: `make vault-kms-restore CONFIRM=yes [BACKUP=vault-kms-<ts>.tar.gz]` wipes the volume, restores the latest (or given) archive, unseals it from the Keychain and checks that vault-0 auto-unseals. See the [Vault runbook](docs/vault-tls-raft-runbook.md), section 6.1, which also covers restoring a raft snapshot.

Both restores were drilled on 2026-12-05 and took about a minute each.

## Testing and drills

```bash
make test          # all non-destructive checks: cluster, certificates, Vault, VSO, backups, monitoring,
                   # RustFS, Postgres, grants, Redis, RabbitMQ, ARC, ArgoCD, tasks-api and worker
make test-app      # smoke test of tasks-api through Traefik (needs make tunnel)
make test-queue    # drill: stop the worker, queue 20 tasks, resume and drain
make test-pitr     # drill: full point-in-time recovery into pg-restore
make test-failover # drill: delete the Postgres primary under load, measure switchover
make lint          # the same checks as CI: yamllint, kubeconform, Helm, promtool, shellcheck, terraform
make test-scripts  # unit tests for shell helpers, no cluster needed
make test-api      # tests and linter for apps/api
```

NetworkPolicy check (the `database` namespace is default-deny):

```bash
kubectl run np-probe -n default --rm -i --restart=Never --image=busybox:1.37 -- \
  nc -zv -w 3 pg-rw.database.svc.cluster.local 5432

kubectl run np-probe -n application --rm -i --restart=Never --image=busybox:1.37 \
  --labels=app.kubernetes.io/name=tasks-api -- \
  nc -zv -w 3 pg-rw.database.svc.cluster.local 5432
```

The first probe times out, the second connects.

## Repository layout

```text
.github/workflows/   CI, image build, Vault Terraform plan/apply
ansible/             workstation tools and minikube (host.yml, minikube.yml)
apps/api/            tasks-api source, Dockerfile and Helm chart
docs/                runbooks
infra/               Terraform for Vault: vault-bootstrap, vault
k8s/argocd/          root app-of-apps and one Application per component
k8s/base/            namespaces, StorageClass
k8s/platform/        manifests and Helm values per platform component
k8s/apps/            tasks-api VSO objects
k8s/plugins/         CNPG barman-cloud plugin
k8s/smoke-tests/     ingress, DNS and storage smoke tests
make/                Makefile modules (make help lists every target)
scripts/             bootstrap, Vault, drill and recovery scripts
versions.mk          pinned tool and cluster versions
```
