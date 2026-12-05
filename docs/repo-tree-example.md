# Пример файловой структуры репозитория

> Конкретный пример к [`repo-structure-plan.md`](repo-structure-plan.md): дерево + пример содержимого каждого файла.
> Историческая заметка (2026-12-05): helmfile из репозитория удалён, ArgoCD ставится `make argocd-install` и управляет собой из `k8s/argocd/apps/argocd.yaml`; разделы про `helmfile.yaml` ниже — образец ранней стадии.
>
> Это **образец, а не копипаста**: версии чартов помечены `<x.y.z>` — подставь актуальные из `helm search repo <chart>`. Разберись в каждой строке, прежде чем переносить.

---

## Дерево

```
devops-practice/
├── Makefile
├── versions.mk
├── make/
│   ├── cluster.mk
│   ├── platform.mk
│   ├── vault.mk
│   ├── smoke.mk
│   └── lint.mk
├── helmfile.yaml
├── k8s/
│   ├── base/
│   │   ├── kustomization.yaml
│   │   ├── namespaces.yaml
│   │   └── storageclass-retain.yaml
│   ├── platform/
│   │   ├── traefik/
│   │   │   └── values.yaml
│   │   ├── vault-kms/
│   │   │   └── values.yaml
│   │   └── vault/
│   │       └── values.yaml
│   └── smoke-tests/
│       ├── kustomization.yaml
│       ├── ingress-echo.yaml
│       ├── dnsutils.yaml
│       └── pvc-test.yaml
├── apps/                          ← появится на следующих этапах
│   ├── api/
│   │   ├── src/
│   │   ├── tests/
│   │   ├── Dockerfile
│   │   └── chart/
│   │       ├── Chart.yaml
│   │       ├── values.yaml
│   │       └── templates/
│   └── worker/
│       └── … (так же, как api)
├── docs/
│   ├── stage-1-kubernetes.md
│   ├── repo-structure-plan.md
│   └── repo-tree-example.md
├── .github/
│   └── workflows/
│       └── ci.yml
├── .yamllint
├── .gitignore
└── README.md
```

Как читать дерево:

| Папка | Вопрос, на который она отвечает |
|---|---|
| `Makefile`, `versions.mk`, `make/` | **Как** этим пользоваться (команды) |
| `k8s/base/` | Что должно существовать **до всего остального** |
| `helmfile.yaml` + `k8s/platform/` | Какой **сторонний** софт стоит в кластере и с какими настройками |
| `k8s/smoke-tests/` | Как **проверить**, что кластер рабочий (временное, удаляется) |
| `apps/` | **Наш** код и как его деплоить |
| `docs/` | Почему всё так устроено |
| `.github/`, `.yamllint` | Как ловить ошибки до кластера |

---

## Корень

### `Makefile`

```make
.DEFAULT_GOAL := help
SHELL := /bin/bash

include versions.mk
include make/*.mk

.PHONY: help up

help: ## Show all commands
	@grep -hE '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-20s\033[0m %s\n", $$1, $$2}'

up: cluster-up base-apply platform-apply ## Bring up everything (except Vault bootstrap)
```

- Отступы в рецептах Makefile — **только TAB**, пробелы дадут ошибку `missing separator`.
- `help` ищет строки вида `цель: ... ## описание` во всех подключённых файлах. Нет `##` — нет цели в `make help`.
- `$$1` — двойной `$`, потому что одинарный Make съест сам.

### `versions.mk`

```make
K8S_VERSION     ?= v1.37.0
MINIKUBE_DRIVER ?= docker
MINIKUBE_CPUS   ?= 4
MINIKUBE_MEMORY ?= 8192
MINIKUBE_DISK   ?= 30g
```

`?=` — «если не задано снаружи». Можно переопределить разово: `make cluster-up MINIKUBE_MEMORY=6144`.

### `.gitignore`

```gitignore
.idea/
.vscode/
.DS_Store
.env
*.vault-init.json
*.tgz
```

### `.yamllint`

```yaml
extends: default

ignore: |
  apps/*/chart/templates/

rules:
  document-start: disable
  line-length:
    max: 140
  truthy:
    check-keys: false
```

- `apps/*/chart/templates/` — это не YAML, а Go-шаблоны (`{{ }}`), yamllint на них ругается.
- `truthy.check-keys: false` — иначе yamllint ругается на ключ `on:` в GitHub Actions.

### `README.md`

```markdown
# devops-practice

Local platform on Minikube: FastAPI + PostgreSQL (CloudNativePG) + Redis + RabbitMQ + Prometheus/Grafana + Vault.

## Requirements

Docker Desktop (>= 10 GB RAM), minikube, kubectl, helm, helmfile, yamllint, kubeconform.

## Quick start

    make help
    make up
    make tunnel        # in a separate terminal

Vault bootstrap: docs/stage-1-kubernetes.md, section 9.

## Documentation

- docs/stage-1-kubernetes.md
- docs/repo-structure-plan.md
- docs/repo-tree-example.md
```

---

## `make/` — команды по темам

### `make/cluster.mk`

```make
.PHONY: cluster-up cluster-down cluster-status tunnel

cluster-up: ## Create the minikube cluster
	minikube start \
		--driver=$(MINIKUBE_DRIVER) \
		--cpus=$(MINIKUBE_CPUS) \
		--memory=$(MINIKUBE_MEMORY) \
		--disk-size=$(MINIKUBE_DISK) \
		--kubernetes-version=$(K8S_VERSION)
	kubectl wait --for=condition=Ready nodes --all --timeout=300s

cluster-down: ## Delete the whole cluster
	minikube delete

cluster-status: ## Show cluster and API status
	minikube status
	kubectl get nodes -o wide
	kubectl get --raw='/readyz?verbose'

tunnel: ## Tunnel for LoadBalancer services (keep it open)
	minikube tunnel
```

### `make/platform.mk`

```make
.PHONY: base-apply platform-diff platform-apply

base-apply: ## Apply namespaces and StorageClass
	kubectl apply -k k8s/base

platform-diff: ## Show what helmfile would change
	helmfile diff

platform-apply: ## Apply all Helm releases
	helmfile apply
```

### `make/vault.mk`

```make
.PHONY: vault-status vault-kms-unseal vault-ui

vault-status: ## Show status of both Vaults
	-kubectl exec -n vault vault-kms-0 -- vault status
	-kubectl exec -n vault vault-0 -- vault status

vault-kms-unseal: ## Unseal vault-kms (prompts for the key)
	kubectl exec -it -n vault vault-kms-0 -- vault operator unseal

vault-ui: ## Port-forward primary Vault to http://127.0.0.1:8200 (keep it open)
	kubectl port-forward -n vault svc/vault 8200:8200
```

- `-` перед командой — не останавливать make при ошибке: `vault status` возвращает код `2`, когда Vault sealed, а нам нужно увидеть статус обоих.
- `vault operator unseal` **без аргумента** спрашивает ключ скрытым вводом — ключ не попадает ни в историю shell, ни в список процессов.
- `vault-ui` — доступ к Vault с ноутбука без Ingress: Vault внутренний сервис, наружу его не выставляем. Пока команда запущена, UI на `http://127.0.0.1:8200`, CLI — с `export VAULT_ADDR=http://127.0.0.1:8200`. Закрыл терминал — доступа нет.

### `make/smoke.mk`

```make
SMOKE_SELECTOR := app.kubernetes.io/part-of=smoke-tests

.PHONY: smoke-apply smoke-check smoke-delete

smoke-apply: ## Deploy smoke tests
	kubectl apply -k k8s/smoke-tests
	kubectl wait -n application --for=condition=Ready pod -l $(SMOKE_SELECTOR) --timeout=180s

smoke-check: ## Check ingress, DNS and storage (requires make tunnel)
	curl -fsS -H "Host: hello.local" http://127.0.0.1/
	@echo
	kubectl exec -n application dnsutils -- nslookup kube-dns.kube-system.svc.cluster.local
	kubectl exec -n application pvc-test -- cat /data/log

smoke-delete: ## Delete smoke tests
	kubectl delete -k k8s/smoke-tests --ignore-not-found
```

### `make/lint.mk`

```make
.PHONY: lint

lint: ## Run the same checks as CI locally
	yamllint .
	kubectl kustomize k8s/base | kubeconform -strict -summary
	kubectl kustomize k8s/smoke-tests | kubeconform -strict -summary
```

`brew install yamllint kubeconform`.

---

## `helmfile.yaml`

```yaml
repositories:
  - name: traefik
    url: https://traefik.github.io/charts
  - name: hashicorp
    url: https://helm.releases.hashicorp.com

helmDefaults:
  wait: true
  timeout: 300
  createNamespace: false

releases:
  - name: traefik
    namespace: traefik
    chart: traefik/traefik
    version: 42.2.0
    values:
      - k8s/platform/traefik/values.yaml

  - name: vault-kms
    namespace: vault
    chart: hashicorp/vault
    version: "<x.y.z>"
    wait: false
    values:
      - k8s/platform/vault-kms/values.yaml

  - name: vault
    namespace: vault
    chart: hashicorp/vault
    version: "<x.y.z>"
    wait: false
    needs:
      - vault/vault-kms
    values:
      - k8s/platform/vault/values.yaml
```

- `createNamespace: false` — namespaces создаёт только `k8s/base`, один источник правды.
- `wait: false` у Vault — **обязательно**. Поды Vault не станут Ready, пока ты не сделаешь init/unseal, и с `wait: true` helmfile провисит 5 минут и упадёт с таймаутом.
- `needs: [vault/vault-kms]` — формат `<namespace>/<release>`; helmfile ставит `vault` только после `vault-kms`.

---

## `k8s/base/`

### `k8s/base/kustomization.yaml`

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization

resources:
  - namespaces.yaml
  - storageclass-retain.yaml
```

### `k8s/base/namespaces.yaml`

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: application
  labels:
    app.kubernetes.io/part-of: devops-practice
---
apiVersion: v1
kind: Namespace
metadata:
  name: database
  labels:
    app.kubernetes.io/part-of: devops-practice
---
apiVersion: v1
kind: Namespace
metadata:
  name: messaging
  labels:
    app.kubernetes.io/part-of: devops-practice
---
apiVersion: v1
kind: Namespace
metadata:
  name: monitoring
  labels:
    app.kubernetes.io/part-of: devops-practice
---
apiVersion: v1
kind: Namespace
metadata:
  name: traefik
  labels:
    app.kubernetes.io/part-of: devops-practice
---
apiVersion: v1
kind: Namespace
metadata:
  name: vault
  labels:
    app.kubernetes.io/part-of: devops-practice
```

### `k8s/base/storageclass-retain.yaml`

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: standard-retain
provisioner: k8s.io/minikube-hostpath
reclaimPolicy: Retain
volumeBindingMode: Immediate
```

`Immediate`, а не `WaitForFirstConsumer`: встроенный provisioner minikube в режиме `WaitForFirstConsumer` пытается прочитать объект ноды, а прав на это у его ServiceAccount нет (`nodes "minikube" is forbidden`) — PVC навсегда остаются `Pending`. На одной ноде разницы между режимами нет. Поле `volumeBindingMode` неизменяемое: чтобы поменять его у существующего класса, StorageClass нужно удалить и создать заново.

---

## `k8s/platform/` — values сторонних чартов

### `k8s/platform/traefik/values.yaml`

```yaml
ingressClass:
  enabled: true
  isDefaultClass: true
metrics:
  prometheus:
    entryPoint: metrics
resources:
  requests:
    cpu: 100m
    memory: 128Mi
  limits:
    memory: 256Mi
service:
  type: LoadBalancer
providers:
  kubernetesIngress:
    publishedService:
      enabled: true
```

Этот файл настраивает **установку самого Traefik**, а не правила маршрутизации (правила — это `kind: Ingress`, см. `smoke-tests/ingress-echo.yaml`). У чарта Traefik нет блока `controller:` — все ключи на верхнем уровне.

| Ключ | Дефолт чарта 42.2.0 | Зачем в файле |
|---|---|---|
| `ingressClass.enabled` / `isDefaultClass` | `true` / `true` | Совпадает с дефолтом, но пишем явно: IngressClass `traefik` и «класс по умолчанию» — контракт, на который опираются все Ingress в репо |
| `metrics.prometheus.entryPoint` | `metrics` | Явно фиксируем entrypoint метрик для Prometheus (этап мониторинга) |
| `resources` | `{}` | Единственное реальное отличие: контроллер не съест всю память ноды |
| `service.type` | `LoadBalancer` | Явно: через `minikube tunnel` Service получает `127.0.0.1` |
| `providers.kubernetesIngress.publishedService.enabled` | `true` | Явно: адрес Service Traefik попадает в `status` Ingress'ов |

Одна реплика — дефолт, её не пишем. Все ключи и дефолты: `helm show values traefik/traefik --version 42.2.0`.

Дашборд Traefik наружу не выставляем: `kubectl port-forward -n traefik deploy/traefik 8080:8080` → http://127.0.0.1:8080/dashboard/.

### `k8s/platform/vault-kms/values.yaml`

```yaml
injector:
  enabled: false

server:
  standalone:
    enabled: true
    config: |
      ui = true

      listener "tcp" {
        address         = "[::]:8200"
        cluster_address = "[::]:8201"
        tls_disable     = 1
      }

      storage "file" {
        path = "/vault/data"
      }
  dataStorage:
    enabled: true
    size: 1Gi
    storageClass: standard-retain
  resources:
    requests:
      cpu: 50m
      memory: 128Mi
    limits:
      memory: 256Mi
```

### `k8s/platform/vault/values.yaml`

```yaml
injector:
  enabled: true

server:
  standalone:
    enabled: true
    config: |
      ui = true

      listener "tcp" {
        address         = "[::]:8200"
        cluster_address = "[::]:8201"
        tls_disable     = 1
      }

      storage "file" {
        path = "/vault/data"
      }

      seal "transit" {
        address         = "http://vault-kms.vault.svc:8200"
        key_name        = "autounseal"
        mount_path      = "transit/"
        disable_renewal = "false"
      }
  extraSecretEnvironmentVars:
    - envName: VAULT_TOKEN
      secretName: vault-kms-token
      secretKey: token
  dataStorage:
    enabled: true
    size: 2Gi
    storageClass: standard-retain
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
    limits:
      memory: 512Mi
```

> ⚠️ Подвох с `VAULT_TOKEN`: переменная попадает в контейнер `vault-0` целиком, и CLI внутри пода тоже её видит. Если зайдёшь в `vault-0` и сделаешь `vault login <root_token>`, команды всё равно пойдут с **токеном от KMS-Vault** (переменная окружения важнее сохранённого логина) и получат `permission denied`. Внутри `vault-0` сначала `unset VAULT_TOKEN`, потом логинься. `vault status` и `vault operator init` токен не требуют.

Secret `vault-kms-token` в репо **не описывается** — создаётся командой из шага 3 раздела 9 `stage-1-kubernetes.md`.

---

## `k8s/smoke-tests/`

### `k8s/smoke-tests/kustomization.yaml`

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization

namespace: application

labels:
  - pairs:
      app.kubernetes.io/part-of: smoke-tests
    includeTemplates: true

resources:
  - ingress-echo.yaml
  - dnsutils.yaml
  - pvc-test.yaml
```

- `namespace: application` — Kustomize проставит namespace всем объектам, в самих файлах его писать не нужно.
- `labels` + `includeTemplates: true` — метка ляжет и на объекты, и на поды из Deployment. По ней `make smoke-apply` ждёт готовности только smoke-подов.

### `k8s/smoke-tests/ingress-echo.yaml`

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: echo
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: echo
  template:
    metadata:
      labels:
        app.kubernetes.io/name: echo
    spec:
      containers:
        - name: echo
          image: registry.k8s.io/e2e-test-images/agnhost:2.39
          args: ["netexec", "--http-port=8080"]
          ports:
            - containerPort: 8080
          readinessProbe:
            httpGet:
              path: /
              port: 8080
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
            limits:
              memory: 64Mi
---
apiVersion: v1
kind: Service
metadata:
  name: echo
spec:
  selector:
    app.kubernetes.io/name: echo
  ports:
    - port: 80
      targetPort: 8080
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: echo
spec:
  ingressClassName: traefik
  rules:
    - host: hello.local
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: echo
                port:
                  number: 80
```

Цепочка, которую тут видно целиком: **Ingress** (`hello.local`) → **Service** `echo:80` → поды с label `app.kubernetes.io/name: echo` на порт `8080`.

### `k8s/smoke-tests/dnsutils.yaml`

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: dnsutils
spec:
  containers:
    - name: dnsutils
      image: registry.k8s.io/e2e-test-images/jessie-dnsutils:1.3
      command: ["sleep", "3600"]
      resources:
        requests:
          cpu: 10m
          memory: 16Mi
        limits:
          memory: 64Mi
  restartPolicy: Always
```

### `k8s/smoke-tests/pvc-test.yaml`

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: pvc-test
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 1Gi
---
apiVersion: v1
kind: Pod
metadata:
  name: pvc-test
spec:
  containers:
    - name: writer
      image: busybox:1.36
      command: ["sh", "-c", "date >> /data/log && sleep 3600"]
      volumeMounts:
        - name: data
          mountPath: /data
      resources:
        requests:
          cpu: 10m
          memory: 8Mi
        limits:
          memory: 32Mi
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: pvc-test
```

Почему `date >>`, а не `echo hello >`: при каждом старте пода в файл **дописывается** строка. Удалил под (`kubectl delete pod -n application pvc-test`), снова `make smoke-apply` → в `/data/log` уже **две** строки. Это и есть доказательство, что данные пережили под.

`storageClassName` не указан специально — проверяем, что работает default (`standard`).

---

## `.github/workflows/ci.yml`

```yaml
name: CI

on:
  push:
    branches: [main]
  pull_request:

jobs:
  yamllint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: pip install yamllint
      - run: yamllint .

  manifests:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Install kubeconform
        run: |
          curl -sSL https://github.com/yannh/kubeconform/releases/download/v0.6.7/kubeconform-linux-amd64.tar.gz | tar xz
          sudo mv kubeconform /usr/local/bin/
      - run: kubectl kustomize k8s/base | kubeconform -strict -summary
      - run: kubectl kustomize k8s/smoke-tests | kubeconform -strict -summary

  gitleaks:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - uses: gitleaks/gitleaks-action@v2
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
```

- `kubectl` на раннерах `ubuntu-latest` уже установлен.
- `fetch-depth: 0` у gitleaks — сканировать всю историю, а не только последний коммит: секрет, удалённый в следующем коммите, всё равно остаётся в истории.

---

## Как этим пользоваться (весь путь)

```bash
make help
make up                         # кластер + base + все релизы
make tunnel                     # отдельный терминал

# bootstrap Vault — stage-1-kubernetes.md, раздел 9, шаги 1–4
make vault-status

make smoke-apply
make smoke-check
make smoke-delete

make lint
```

После `minikube` рестарта (не `delete`): `make cluster-up` → `make vault-kms-unseal` → primary откроется сам.
