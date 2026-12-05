# План: организация репозитория devops-practice

> Источник идей: https://github.com/danyapilovets/-httpbin-k8s-deployment (разобран 2026-11-09).
> Документ — план и обоснование. Файлы по нему пишешь сам.

---

## 1. Что в референсе сделано хорошо — берём

| Идея | Как у них | Почему стоит взять |
|---|---|---|
| **Makefile как единая точка входа** | `make mk-start`, `make flux-apply`, `make help` | Новый человек (и ты через месяц) не вспоминает команды: `make help` показывает всё. Команды с флагами живут в git, а не в shell history. |
| **`make help` из комментариев** | Цель `help` грепает строки `target: ## описание` и печатает таблицу | Документация команд не расходится с самими командами. |
| **Makefile разбит на куски по доменам** | Корневой `Makefile` делает `include` для `_cluster.mk`, `_flux.mk` | Корневой файл короткий; правила кластера, Flux, линтеров лежат отдельно. |
| **Разделение «что деплоим» и «куда/как»** | `apps/` — исходники чарта; `k8s/<cluster>/` — окружения, Flux, настройки кластера | Приложение не знает про окружения, окружения не содержат шаблонов. Это основа любого GitOps-репо. |
| **Kustomize как сборщик манифестов** | `kustomization.yaml` в каждой папке окружения | `kubectl apply -k <dir>` применяет ровно перечисленное; `kubectl kustomize <dir>` позволяет проверить сборку в CI. |
| **GitOps (у них через Flux)** | `GitRepository` + `Kustomization` с `prune: true` | Кластер сам тянет состояние из git; удалил файл — ресурс удалится. Идею берём, инструмент — ArgoCD (`Application` с `syncPolicy.automated.prune: true`), см. раздел 3. |
| **CI на каждый PR** | `yamllint`, `helm lint`, `kustomize build` | Сломанный YAML ловится до кластера. |
| **Безопасный базовый чарт** | `runAsNonRoot`, `readOnlyRootFilesystem`, `drop: [ALL]`, `allowPrivilegeEscalation: false`, `emptyDir` под `/tmp`, probes, requests/limits, `topologySpreadConstraints` | Это и есть baseline для своих чартов (FastAPI, worker). Можно взять как чек-лист. |
| **Версии инструментов зафиксированы в файле** | `.env` с `MINIKUBE_VERSION`, `FLUX_VERSION` | Воспроизводимость окружения. |

## 2. Что в референсе сделано плохо — не повторяем

| Проблема | Почему плохо | Как у нас |
|---|---|---|
| **Собранный `.tgz` чарта лежит в git** (`apps/httpbin/.charts/httpbin-0.1.0.tgz`) | Исходники и архив расходятся, если забыть `make helm-package`. Flux по умолчанию (`reconcileStrategy: ChartVersion`) пересобирает релиз только при смене `version` в `Chart.yaml`, так что правка без bump версии молча не доедет. | Ссылаемся на папку чарта напрямую: helmfile умеет локальный путь, ArgoCD рендерит чарт из папки в git на каждой ревизии. Архивы в git не храним. |
| **Скрытые папки `.helm/`, `.charts/`, `.github/` внутри подпапок** | Не видны в `ls`, путают; GitHub не считает вложенный `.github` своим — он работает лишь потому, что на него ссылаются по пути. | Обычные имена: `chart/`, CI — только в корневом `.github/workflows/`. |
| **dev / stage / prod — три одинаковых HelmRelease** | Окружения ничем не отличаются: нет своих values, реплик, ресурсов. Это копипаста, а не окружения. | Одно окружение (`minikube`). Второе добавляем, только когда у него появится реальная разница — через overlay/`environments` в helmfile. |
| **Образ `:latest`** (и `appVersion: "latest"`) | Невоспроизводимо: сегодня и завтра под тем же тегом разный образ; откат невозможен. | Только зафиксированные теги (лучше с digest). |
| **Хак с `binfmt` для эмуляции amd64** | Выбран образ только под amd64, и вместо замены образа кластер эмулирует архитектуру. К тому же `minikube ssh -- docker run` не сработает на нашем кластере: у нас runtime `containerd`, а не docker. | Выбирать multi-arch образы (для httpbin есть `mccutchen/go-httpbin`). На Apple Silicon проверять `docker manifest inspect <image>`. |
| **Устаревшие API Flux** (`helm.toolkit.fluxcd.io/v2beta1`, `source.toolkit.fluxcd.io/v1beta2`) | Deprecated; в новых версиях Flux удаляются. | Flux не используем. Для ArgoCD то же правило: только GA API (`argoproj.io/v1alpha1` у `Application` — текущая стабильная версия). |
| **Файл `.env` в git** | По соглашению `.env` — локальные секреты, и его почти везде игнорируют. Хранить там версии — ловушка: кто-то допишет туда токен и закоммитит. | Версии — в `versions.mk`; `.env` в `.gitignore`. |
| **`flux install` + `kubectl apply` вместо `flux bootstrap`** | Flux не управляет сам собой из git, его версия и настройки нигде не описаны. | ArgoCD ставится через helmfile (`make up`) с зафиксированной версией чарта и values в git. |
| **Опечатки и пустые файлы** (`httbin-chart`, пустой `apps/httpbin/README.md`) | Мелочь, но на ревью бросается в глаза. | Пустых README не держим. |
| **Ресурсы кластера 2 CPU / 2 GB** | Для одного httpbin хватает, для нашего стека нет. | 4 CPU / 8 GB, параметры в `versions.mk`. |

## 3. Решение: ArgoCD app-of-apps для платформы, helmfile для bootstrap

| | helmfile (push) | ArgoCD (pull, GitOps) |
|---|---|---|
| Что применяет | Bootstrap и всё, что связано с Vault: сам ArgoCD, vault-kms, Vault, VSO, redis, rabbitmq, ARC runners | Платформу через app-of-apps (`k8s/argocd/root.yaml` → `k8s/argocd/apps`): base, traefik, cert-manager, CNPG, barman plugin, kube-prometheus-stack, ARC controller, RustFS, Postgres; приложение `tasks-api` |
| Как применяется | `make up` / `make platform-*-apply` с твоей машины | Контроллер в кластере тянет git и синхронизирует |
| Цикл правки | Сохранил → `helmfile diff` → `apply` | Сохранил → commit → push → sync |
| Ручные шаги (bootstrap Vault) | Естественно ложатся между фазами `make up` | Не нужны: приложение получает секреты через VSO |

**Решение (2026-11-26):** Flux не используем — на целевой работе ArgoCD, и второй GitOps-инструмент только дублировал бы его. **Обновление (2026-12-04), slice 1:** платформа без связи с Vault переехала в ArgoCD app-of-apps. `make argocd-bootstrap` создаёт секрет репозитория из `bootstrap.env` (потом его забирает VSO) и применяет `root`; порядок задают sync waves и health check `Application` в `argocd-cm`, `make argocd-platform-wait` ждёт Synced/Healthy. **Обновление (2026-12-05), slice 2:** в app-of-apps переехали vault-kms, Vault, манифесты `k8s/platform/vault`, trust-manager (Bundle `vault-ca` вместо `make vault-ca-sync`), VSO, redis, rabbitmq, ARC runners, VSO-ресурсы ArgoCD и `tasks-api`. На helmfile остался только ArgoCD. Запечатанный Vault не Ready, поэтому `root` стоит на волне `vault-kms`, пока `make vault-ensure` проводит init/unseal; `make up` ждёт волны по частям (`argocd-pre-vault-wait`, `argocd-vault-wait`, `argocd-platform-wait`).

**Обновление (2026-12-05), slice 3:** helmfile удалён. ArgoCD ставится `make argocd-install` (`helm upgrade --install`, репозиторий, версия чарта и values читаются из `k8s/argocd/apps/argocd.yaml`) и дальше управляет собой через Application `argocd` (волна -2, без finalizer, `prune: false`). Гранты Postgres (`make db-roles-wait`, `make db-grants`) стали PostSync hook Job `pg-grants` в Application `postgres`. Таблицы выше про helmfile — история решения.

## 4. Целевая структура

```
.
├── Makefile                      # include make/*.mk, цель help
├── versions.mk                   # K8S_VERSION, MINIKUBE_CPUS/MEMORY/DISK, версии инструментов
├── make/
│   ├── cluster.mk                # cluster-up, cluster-down, cluster-status, tunnel
│   ├── platform.mk               # base-apply, platform-diff, platform-apply
│   ├── vault.mk                  # vault-status, vault-kms-unseal (ключ спрашивает интерактивно)
│   ├── smoke.mk                  # smoke-apply, smoke-check, smoke-delete
│   └── lint.mk                   # lint (yamllint + helm lint + kustomize + kubeconform)
├── helmfile.yaml                 # все сторонние Helm-релизы, версии чартов зафиксированы
├── k8s/
│   ├── base/                     # то, что нужно до любых релизов
│   │   ├── kustomization.yaml
│   │   ├── namespaces.yaml
│   │   └── storageclass-retain.yaml
│   ├── platform/                 # values для сторонних чартов, по папке на компонент
│   │   ├── traefik/values.yaml
│   │   ├── vault-kms/values.yaml
│   │   ├── vault/values.yaml
│   │   └── …                     # потом: cloudnative-pg, rabbitmq, redis, kube-prometheus-stack
│   └── smoke-tests/
│       ├── kustomization.yaml
│       ├── ingress-echo.yaml
│       ├── dnsutils.yaml
│       └── pvc-test.yaml
├── apps/                         # своё приложение (следующие этапы)
│   ├── api/                      # FastAPI: src/, tests/, Dockerfile, chart/
│   └── worker/                   # src/, tests/, Dockerfile, chart/
├── docs/
│   ├── stage-1-kubernetes.md
│   └── repo-structure-plan.md
├── .github/workflows/ci.yml
├── .yamllint
├── .gitignore
└── README.md                     # что это, требования, quick start через make
```

### Почему так

- **`k8s/base` → `k8s/platform` → `apps`** — порядок зависимостей виден из структуры: базовые объекты, потом инфраструктура, потом приложение.
- **`k8s/platform/<component>/`** — папка на компонент, а не один большой values: рядом потом лягут доп. манифесты компонента (например, `Cluster` для CloudNativePG или `ServiceMonitor`).
- **Чарт приложения рядом с его кодом** (`apps/api/chart/`): меняешь API и его деплой в одном PR.
- **`kustomization.yaml` в `base` и `smoke-tests`**: применяется `kubectl apply -k`, проверяется `kubectl kustomize` в CI. Важно: в папке с `kustomization.yaml` нужно использовать `-k`, а не `-f` — иначе kubectl попробует применить сам `kustomization.yaml` как объект.

## 5. Makefile: какие цели нужны

| Цель | Что делает |
|---|---|
| `help` (по умолчанию) | Список целей из комментариев `## …` |
| `cluster-up` | `minikube start` с параметрами из `versions.mk` + ожидание `Ready` |
| `cluster-down` | `minikube delete` |
| `cluster-status` | `minikube status`, `kubectl get nodes`, `/readyz` |
| `tunnel` | `minikube tunnel` |
| `base-apply` | `kubectl apply -k k8s/base` |
| `platform-diff` / `platform-apply` | `helmfile diff` / `helmfile apply` |
| `vault-status` | `vault status` в обоих подах |
| `vault-kms-unseal` | спрашивает unseal key через `read -s` и делает unseal — ключ не попадает ни в историю, ни в Makefile |
| `smoke-apply` / `smoke-check` / `smoke-delete` | smoke-тесты и их проверки из `docs/stage-1-kubernetes.md` |
| `lint` | всё, что гоняет CI, локально |
| `up` | `cluster-up base-apply platform-apply` — весь путь одной командой (кроме bootstrap Vault) |

Правило: каждая цель — `.PHONY` и с `## описанием`, иначе её не будет в `make help`.

## 6. CI (`.github/workflows/ci.yml`)

| Job | Что проверяет | Чего нет в референсе |
|---|---|---|
| `yamllint` | синтаксис и стиль YAML | — |
| `kustomize` | `kubectl kustomize k8s/base`, `k8s/smoke-tests` собираются | — |
| `kubeconform` | собранные манифесты и `helmfile template` валидны по схемам Kubernetes | ✅ у них только «собирается», не «валидно» |
| `helm-lint` | свои чарты в `apps/*/chart` | — |
| `gitleaks` | в коммитах нет токенов/ключей | ✅ особенно важно с Vault |

Composite actions, как в референсе, для такого размера избыточны — обычные шаги в одном workflow.

## 7. Соглашения

- Версии фиксируются везде: чарты (`version:` в helmfile), образы (тег + digest), инструменты (`versions.mk`), Kubernetes.
- Секреты не попадают в git никогда; `.gitignore` закрывает `.env`, `*.vault-init.json`, `.idea/`, `.DS_Store`.
- Стандартные labels `app.kubernetes.io/name`, `/instance`, `/part-of`, `/component` на всех своих ресурсах.
- Свои чарты проходят baseline безопасности из раздела 1 (non-root, read-only FS, drop ALL, probes, requests/limits).
- Только multi-arch образы (мы на arm64).
- Один источник правды на объект: namespaces создаёт `k8s/base`, а не Helm (`createNamespace: false`).

## 8. План работ

- [ ] **R1. Почистить репо.** Сейчас в индексе `.idea/*`, `index.js`, `package.json`. `.idea/` — убрать из индекса (`git rm -r --cached .idea`) и добавить в `.gitignore`. `index.js`/`package.json` — удалить, если Node здесь не нужен (стек — Python).
- [ ] **R2. `.gitignore`** по разделу 7.
- [ ] **R3. `versions.mk` + `Makefile` + `make/cluster.mk`.** Проверка: `make help` показывает цели, `make cluster-status` работает.
- [ ] **R4. `k8s/base/` с `kustomization.yaml`.** Проверка: `kubectl kustomize k8s/base` собирается, `make base-apply` идемпотентен (второй запуск — `unchanged`).
- [ ] **R5. `helmfile.yaml` + `k8s/platform/traefik/values.yaml` + `make/platform.mk`.** Проверка: `make platform-diff` после `apply` пустой.
- [ ] **R6. `k8s/smoke-tests/` + `make/smoke.mk`.** Проверка: `make smoke-apply smoke-check smoke-delete`.
- [ ] **R7. Vault: `k8s/platform/vault-kms`, `k8s/platform/vault`, `make/vault.mk`.** Проверка: шаг 5 раздела 9 этапа 1.
- [ ] **R8. `.yamllint` + `make lint` + CI.** Проверка: `make lint` зелёный локально, workflow зелёный на PR.
- [ ] **R9. `README.md`:** назначение, требования, `make up`, ссылки на `docs/`.
- [ ] **Позже:** `apps/api`, `apps/worker` со своими чартами, деплой через ArgoCD.

Каждый пункт — отдельный коммит (Conventional Commits: `chore: …`, `feat(k8s): …`, `ci: …`).

📖 Makefile self-documenting help: https://marmelab.com/blog/2016/02/29/auto-documented-makefile.html
📖 Kustomize: https://kubectl.docs.kubernetes.io/references/kustomize/
📖 helmfile: https://helmfile.readthedocs.io/
📖 ArgoCD automated sync / prune: https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/
📖 kubeconform: https://github.com/yannh/kubeconform
📖 gitleaks: https://github.com/gitleaks/gitleaks
📖 Recommended labels: https://kubernetes.io/docs/concepts/overview/working-with-objects/common-labels/
📖 Pod Security Standards (baseline/restricted): https://kubernetes.io/docs/concepts/security/pod-security-standards/
