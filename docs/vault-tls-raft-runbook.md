# Vault: переход на TLS и Raft, снапшоты

Ранбук для однократной миграции основного Vault (`vault-0`, namespace `vault`) с `tls_disable = 1` + `storage "file"`
на TLS + integrated storage (Raft) и для восстановления из Raft-снапшота.

Итоговое состояние в репозитории:

- `k8s/platform/vault/tls.yaml` — cert-manager: self-signed Issuer → CA `vault-ca` (секрет `vault-ca-keypair`, 10 лет) →
  CA Issuer → серверный сертификат `vault-server` (секрет `vault-tls`, 1 год, SAN: `vault*`, `*.vault-internal*`, `127.0.0.1`).
- `k8s/platform/vault/values.yaml` — HA-режим с Raft, `replicas: 1`, listener с TLS (`tls12`), тот же `seal "transit"`,
  https-пробы, `VAULT_CACERT` внутри пода.
- `make vault-ca-sync` — копирует только публичный `ca.crt` в `vault-ca` (Secret в `vault`, `application`,
  `vault-secrets-operator-system`, ConfigMap в `arc-runners`).
- Клиенты: VSO (`caCertSecret: vault-ca`), Vault Agent в чарте приложения (`tls-secret` + `ca-cert`),
  ARC/CI (`VAULT_CACERT`, `caCertificate` у `vault-action`), локальные туннели (`.vault/ca.crt`).
- Снапшоты: CronJob `vault/vault-snapshot` каждые 6 часов → бакет RustFS `vault-snapshots` (версионирование, ключ без
  удаления), алерты `VaultSnapshotJobFailed` / `VaultSnapshotTooOld` / `VaultSnapshotNeverSucceeded`.

Vault KMS (`vault-kms`, transit auto-unseal) остаётся на http и file storage — его не трогаем.

## Принятое окно простоя

Один listener на порту 8200 не может быть одновременно http и https, а уже запущенные sidecar'ы Vault Agent
сконфигурированы на `http://vault.vault.svc:8200`. Поэтому миграция идёт в одно окно обслуживания:

- Vault недоступен с шага 2.1 до шага 2.6 (обычно 5–10 минут).
- Уже работающие поды `tasks-api`/`tasks-worker` продолжают работать на выданных кредах (lease `tasks-api` — 1 час),
  но не могут их продлить, пока их не пересоздадут с новыми аннотациями (шаг 3).
- CA раскладывается заранее (шаг 1): для http-адреса CA игнорируется, поэтому подготовка клиентов безопасна.

## 0. Предусловия

```bash
make vault-status                 # оба Vault unsealed, vault-0: Storage Type file
kubectl get pods -n cert-manager  # cert-manager работает
export VAULT_TOKEN=...            # токен администратора (make vault-admin-login или root из Keychain: security find-generic-password -s vault-0-root -a devops-practice -w)
```

Нужны: `kubectl`, `helmfile`, `aws` CLI локально, доступ к ключу распечатывания `vault-kms` (Keychain, запись `vault-kms-0-unseal`).

## 1. Подготовка (без простоя)

```bash
make storage-apply                 # бакеты + versioning, IAM-политики и пользователи RustFS (Job rustfs-iam),
                                   # секреты database/pg-backup-s3 и vault/vault-snapshot-s3
make vault-apply                   # NetworkPolicy, cert-manager TLS, CronJob, PrometheusRule, затем vault-ca-sync
kubectl patch cronjob vault-snapshot -n vault -p '{"spec":{"suspend":true}}'   # до миграции снапшоты невозможны
kubectl get secret vault-tls vault-ca -n vault
for ns in application vault-secrets-operator-system; do kubectl get secret vault-ca -n "$ns"; done
kubectl get configmap vault-ca -n arc-runners
```

## 2. Окно обслуживания: бэкап file backend, migrate, TLS

### 2.1 Остановить Vault

```bash
kubectl scale statefulset vault -n vault --replicas=0
kubectl wait --for=delete pod/vault-0 -n vault --timeout=120s
```

### 2.2 Одноразовый под с PVC `data-vault-0`

```bash
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: vault-migrate
  namespace: vault
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 1000
    fsGroup: 1000
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: vault
      image: hashicorp/vault:2.0.4
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
      volumeMounts:
        - name: data
          mountPath: /vault/data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: data-vault-0
EOF
kubectl wait --for=condition=Ready pod/vault-migrate -n vault --timeout=120s
kubectl exec -n vault vault-migrate -- ls -la /vault/data     # ожидаем core/ logical/ sys/
```

### 2.3 Бэкап file backend (консистентный: Vault остановлен)

```bash
mkdir -p ~/vault-backups && chmod 700 ~/vault-backups
TS=$(date -u +%Y%m%dT%H%M%SZ)
kubectl exec -n vault vault-migrate -- tar czf - -C /vault/data . > ~/vault-backups/vault-file-$TS.tgz
tar tzf ~/vault-backups/vault-file-$TS.tgz | head
shasum -a 256 ~/vault-backups/vault-file-$TS.tgz | tee ~/vault-backups/vault-file-$TS.tgz.sha256
```

Копия в RustFS (ключ `vault-snapshots` умеет только Put/Get/List):

```bash
kubectl port-forward -n backup svc/rustfs 19000:9000 &
AWS_ACCESS_KEY_ID=vault-snapshots \
AWS_SECRET_ACCESS_KEY="$(kubectl get secret vault-snapshot-s3 -n vault -o jsonpath='{.data.ACCESS_SECRET_KEY}' | base64 -d)" \
AWS_DEFAULT_REGION=us-east-1 \
aws --endpoint-url http://127.0.0.1:19000 s3 cp ~/vault-backups/vault-file-$TS.tgz s3://vault-snapshots/pre-raft/vault-file-$TS.tgz
kill %1
```

Данные зашифрованы барьером Vault, но всё равно храните архив как секрет (вне репозитория, `chmod 600`).

### 2.4 `vault operator migrate` (file → raft на том же PVC)

Старые данные file backend переносятся в подкаталог `file-backend-legacy` на том же томе и остаются там для отката.
`node_id` обязан совпадать с `VAULT_RAFT_NODE_ID` (`setNodeId: true` → имя пода `vault-0`).

```bash
kubectl exec -n vault vault-migrate -- sh -ec '
mkdir /vault/data/file-backend-legacy
find /vault/data -mindepth 1 -maxdepth 1 ! -name file-backend-legacy -exec mv {} /vault/data/file-backend-legacy/ \;
cat > /tmp/migrate.hcl <<EOF
storage_source "file" {
  path = "/vault/data/file-backend-legacy"
}

storage_destination "raft" {
  path    = "/vault/data"
  node_id = "vault-0"
}

cluster_addr = "https://vault-0.vault-internal:8201"
EOF
vault operator migrate -config=/tmp/migrate.hcl
ls -la /vault/data /vault/data/raft
'
```

Ожидаем `Success! All of the keys have been migrated.` и файлы `vault.db`, `raft/raft.db` в `/vault/data`.

```bash
kubectl delete pod vault-migrate -n vault --wait
```

### 2.5 Новый релиз Vault (TLS + Raft) и инжектор с https-адресом

```bash
helmfile -l name=vault diff
helmfile -l name=vault apply
kubectl scale statefulset vault -n vault --replicas=1     # helm не возвращает replicas, изменённые kubectl scale
kubectl wait --for=condition=Ready pod/vault-0 -n vault --timeout=300s
```

Распечатывание автоматическое через transit (`vault-kms`). Если `vault-0` висит в `sealed`, сначала
`make vault-status` и, при необходимости, `make vault-kms-unseal`.

### 2.6 Проверка сервера

```bash
kubectl exec -n vault vault-0 -- vault status                       # Sealed false, Storage Type raft, HA Enabled true, Seal Type transit
kubectl exec -n vault vault-0 -- env VAULT_TOKEN="$VAULT_TOKEN" vault operator raft list-peers   # vault-0 leader voter
kubectl exec -n vault vault-0 -- env VAULT_TOKEN="$VAULT_TOKEN" vault kv get secret/redis
kubectl exec -n vault vault-0 -- env VAULT_TOKEN="$VAULT_TOKEN" vault read database/creds/tasks-api
make vault-admin-login            # через туннель https://127.0.0.1:18200 с .vault/ca.crt: проверка цепочки и SAN 127.0.0.1
make test-vault
```

## 3. Переключение клиентов

```bash
helmfile -l name=vault-secrets-operator apply                 # VaultConnection default → https + caCertSecretRef vault-ca
kubectl rollout restart deployment -n vault-secrets-operator-system
kubectl get vaultstaticsecret -A                              # все Ready/синхронизированы
helmfile -l name=arc-devops apply                             # раннеры монтируют ConfigMap vault-ca в /etc/vault-ca
```

Приложение: смержить PR (аннотации `vault.hashicorp.com/tls-secret` и `ca-cert` в чарте, workflow на https и
Terraform-роль `vault-snapshot`). После синка ArgoCD поды пересоздаются, новые sidecar'ы получают
`VAULT_ADDR=https://vault.vault.svc:8200` + CA. Если ArgoCD не синкнул сам:

```bash
kubectl rollout restart deployment -n application
kubectl logs -n application deploy/tasks-api -c vault-agent --tail=20     # authentication successful, без x509 ошибок
```

CI: мерж в `main` запускает `vault-terraform` apply (https + `caCertificate`) и создаёт политику/роль `vault-snapshot`.

## 4. Включить снапшоты

```bash
kubectl exec -n vault vault-0 -- env VAULT_TOKEN="$VAULT_TOKEN" vault read auth/kubernetes/role/vault-snapshot
kubectl patch cronjob vault-snapshot -n vault -p '{"spec":{"suspend":false}}'
make vault-snapshot-now
```

Проверка в бакете:

```bash
kubectl port-forward -n backup svc/rustfs 19000:9000 &
AWS_ACCESS_KEY_ID=vault-snapshots \
AWS_SECRET_ACCESS_KEY="$(kubectl get secret vault-snapshot-s3 -n vault -o jsonpath='{.data.ACCESS_SECRET_KEY}' | base64 -d)" \
AWS_DEFAULT_REGION=us-east-1 \
aws --endpoint-url http://127.0.0.1:19000 s3 ls s3://vault-snapshots/
kill %1
```

## 5. Откат (если шаг 2.5/2.6 не прошёл)

Всё, что было записано в Vault после миграции (новые leases, KV-изменения), при откате теряется; динамические
кредиты БД, выданные новым Vault, останутся в Postgres до ручного отзыва.

```bash
kubectl scale statefulset vault -n vault --replicas=0
kubectl wait --for=delete pod/vault-0 -n vault --timeout=120s
git stash -- k8s/platform/vault/values.yaml   # или git checkout <коммит до миграции> -- k8s/platform/vault/values.yaml
helmfile -l name=vault apply                  # standalone + file + http
```

Вернуть данные file backend: заново создать под `vault-migrate` манифестом из шага 2.2, затем:

```bash
kubectl exec -n vault vault-migrate -- sh -ec '
rm -rf /vault/data/vault.db /vault/data/raft
find /vault/data/file-backend-legacy -mindepth 1 -maxdepth 1 -exec mv {} /vault/data/ \;
rmdir /vault/data/file-backend-legacy
ls -la /vault/data
'
kubectl delete pod vault-migrate -n vault --wait
kubectl scale statefulset vault -n vault --replicas=1
```

Если подкаталог `file-backend-legacy` повреждён — восстановить из архива:

```bash
kubectl exec -n vault vault-migrate -- sh -ec 'find /vault/data -mindepth 1 -maxdepth 1 -exec rm -rf {} +'
kubectl exec -i -n vault vault-migrate -- tar xzf - -C /vault/data < ~/vault-backups/vault-file-$TS.tgz
```

Клиенты: `git stash`/checkout `k8s/platform/vault-secrets-operator/values.yaml` и `helmfile -l name=vault-secrets-operator apply`;
аннотации CA в чарте приложения и `vault-ca` можно оставить — для http-адреса они безвредны. Workflow откатить
revert-коммитом.

## 6. Восстановление из Raft-снапшота (`vault-snapshot-restore`)

Снапшот зашифрован барьером и восстанавливается только тем же seal'ом: нужен работающий `vault-kms` с ключом
transit `autounseal`. Без `vault-kms` снапшоты бесполезны — его данные (`data-vault-kms-0`) и
ключ распечатывания из Keychain (`vault-kms-0-unseal`) нужно бэкапить отдельно.

```bash
kubectl port-forward -n backup svc/rustfs 19000:9000 &
export AWS_ACCESS_KEY_ID=vault-snapshots AWS_DEFAULT_REGION=us-east-1
export AWS_SECRET_ACCESS_KEY="$(kubectl get secret vault-snapshot-s3 -n vault -o jsonpath='{.data.ACCESS_SECRET_KEY}' | base64 -d)"
aws --endpoint-url http://127.0.0.1:19000 s3 ls s3://vault-snapshots/
SNAP=vault-YYYYMMDDTHHMMSSZ.snap
aws --endpoint-url http://127.0.0.1:19000 s3 cp "s3://vault-snapshots/$SNAP" ~/vault-backups/
kill %1

kubectl exec -i -n vault vault-0 -- sh -c 'cat > /tmp/restore.snap' < ~/vault-backups/$SNAP
kubectl exec -n vault vault-0 -- vault operator raft snapshot inspect /tmp/restore.snap
kubectl exec -n vault vault-0 -- env VAULT_TOKEN="$VAULT_TOKEN" vault operator raft snapshot restore /tmp/restore.snap
kubectl exec -n vault vault-0 -- rm -f /tmp/restore.snap
kubectl exec -n vault vault-0 -- vault status
```

`-force` нужен только при восстановлении в кластер с другим набором ключей (например, после `vault-bootstrap` с
нуля) — тогда работают ключи/токены из снапшота, а не новые. После restore перезапустить клиентов
(`kubectl rollout restart deployment -n application`), чтобы получить токены, валидные в восстановленном состоянии.

## 7. Эксплуатация TLS

- cert-manager перевыпускает `vault-tls` за 30 дней до истечения, но Vault перечитывает сертификат только по SIGHUP:
  `kubectl exec -n vault vault-0 -- kill -HUP 1` (или `kubectl delete pod vault-0 -n vault`, распечатается сам).
- CA действует 10 лет. При его перевыпуске (`kubectl delete secret vault-ca-keypair -n vault`) — `make vault-ca-sync`,
  перезапуск VSO, приложений и Vault.
- Локальная работа: `scripts/with-vault-tunnels.sh` сам кладёт CA в `.vault/ca.crt` (в `.gitignore`) и выставляет
  `VAULT_CACERT`; браузеру для `make vault-ui` нужно доверить этот CA.
