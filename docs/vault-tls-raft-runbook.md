# Vault: переход на TLS и Raft, снапшоты

Ранбук для однократной миграции основного Vault (`vault-0`, namespace `vault`) с `tls_disable = 1` + `storage "file"`
на TLS + integrated storage (Raft) и для восстановления из Raft-снапшота.

Итоговое состояние в репозитории:

- `k8s/platform/vault/tls.yaml` — cert-manager: self-signed Issuer → CA `vault-ca` (секрет `vault-ca-keypair`, 10 лет) →
  CA Issuer → серверный сертификат `vault-server` (секрет `vault-tls`, 1 год, SAN: `vault*`, `*.vault-internal*`, `127.0.0.1`).
- `k8s/platform/vault/values.yaml` — HA-режим с Raft, `replicas: 1`, listener с TLS (`tls12`), тот же `seal "transit"`,
  https-пробы, `VAULT_CACERT` внутри пода.
- trust-manager, Bundle `vault-ca` (`k8s/platform/trust-manager/bundle.yaml`) — берёт только публичный `ca.crt` из
  `vault/vault-tls` и пишет Secret и ConfigMap `vault-ca` (ключ `ca.crt`) в `vault`, `application`,
  `vault-secrets-operator-system`, `arc-runners`; при перевыпуске CA обновляет их сам.
- Клиенты: VSO (`caCertSecret: vault-ca`), Vault Agent в чарте приложения (`tls-secret` + `ca-cert`),
  ARC/CI (`VAULT_CACERT`, `caCertificate` у `vault-action`), локальные туннели (`.vault/ca.crt`).
- Снапшоты: CronJob `vault/vault-snapshot` каждые 6 часов → бакет RustFS `vault-snapshots` (версионирование, ключ без
  удаления), алерты `VaultSnapshotJobFailed` / `VaultSnapshotTooOld` / `VaultSnapshotNeverSucceeded`.

С slice 2 всё перечисленное синкает ArgoCD (Applications `vault-platform`, `trust-manager`, `vault-kms`, `vault`,
`vault-secrets-operator`, `arc-runners` в `k8s/argocd/apps`); сам ArgoCD ставится `make argocd-install` (helm) и дальше управляет собой через Application `argocd`. Self-heal откатывает
ручные `kubectl scale`/`patch` над этими объектами, поэтому перед ними — `make argocd-pause APP=<имя>` (снимает
auto-sync с `root` и с этого Application), после — `make argocd-resume` (возвращает `automated` из git-файла
каждому Application на паузе, включая `root`, и они синкаются из git). Шаги ниже, где раньше был ручной `apply`, — это коммит в `main` и
синк соответствующего Application.

Vault KMS (`vault-kms`, transit auto-unseal) остаётся на file storage, но слушает только TLS: сертификат
`vault-kms-server` (секрет `vault-kms-tls`, тот же CA `vault-ca`), `seal "transit"` у `vault-0` ходит на
`https://vault-kms.vault.svc:8200` с `tls_ca_cert`. Его данные бэкапятся отдельно — см. раздел 6.1.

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

Нужны: `kubectl`, `aws` CLI локально, доступ к ключу распечатывания `vault-kms` (Keychain, запись `vault-kms-0-unseal`).

## 1. Подготовка (без простоя)

```bash
make storage-apply                 # бакеты + versioning, IAM-политики и пользователи RustFS (Job rustfs-iam),
                                   # секреты database/pg-backup-s3 и vault/vault-snapshot-s3
make argocd-refresh APP=vault-platform   # NetworkPolicy, cert-manager TLS, CronJob, PrometheusRule из main
make argocd-refresh APP=trust-manager    # Bundle vault-ca раскладывает CA
make argocd-pause APP=vault-platform     # иначе self-heal снимет suspend
kubectl patch cronjob vault-snapshot -n vault -p '{"spec":{"suspend":true}}'   # до миграции снапшоты невозможны
kubectl get secret vault-tls vault-ca -n vault
for ns in application vault-secrets-operator-system; do kubectl get secret vault-ca -n "$ns"; done
kubectl get configmap vault-ca -n arc-runners
```

## 2. Окно обслуживания: бэкап file backend, migrate, TLS

### 2.1 Остановить Vault

```bash
make argocd-pause APP=vault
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
git push origin main                                      # новые k8s/platform/vault/values.yaml в main
make argocd-resume                                        # vault синкается из git и возвращает replicas: 1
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
make argocd-refresh APP=vault-secrets-operator               # VaultConnection default → https + caCertSecretRef vault-ca
kubectl rollout restart deployment -n vault-secrets-operator-system
kubectl get vaultstaticsecret -A                              # все Ready/синхронизированы
make argocd-refresh APP=arc-runners                          # раннеры монтируют ConfigMap vault-ca в /etc/vault-ca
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
make argocd-resume                # vault-platform возвращает CronJob из git, suspend снимается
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
make argocd-pause APP=vault
kubectl scale statefulset vault -n vault --replicas=0
kubectl wait --for=delete pod/vault-0 -n vault --timeout=120s
git revert <коммит миграции> && git push origin main   # k8s/platform/vault/values.yaml: standalone + file + http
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
make argocd-resume                            # vault синкается из git (старые values) и возвращает replicas: 1
```

Если подкаталог `file-backend-legacy` повреждён — восстановить из архива:

```bash
kubectl exec -n vault vault-migrate -- sh -ec 'find /vault/data -mindepth 1 -maxdepth 1 -exec rm -rf {} +'
kubectl exec -i -n vault vault-migrate -- tar xzf - -C /vault/data < ~/vault-backups/vault-file-$TS.tgz
```

Клиенты: revert `k8s/platform/vault-secrets-operator/values.yaml` в `main` и `make argocd-refresh APP=vault-secrets-operator`;
аннотации CA в чарте приложения и `vault-ca` можно оставить — для http-адреса они безвредны. Workflow откатить
revert-коммитом.

## 6. Восстановление из Raft-снапшота (`vault-snapshot-restore`)

Снапшот зашифрован барьером и восстанавливается только тем же seal'ом: нужен работающий `vault-kms` с ключом
transit `autounseal`. Без `vault-kms` снапшоты бесполезны — его данные восстанавливаются по разделу 6.1.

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

## 6.1. Бэкап и восстановление `vault-kms`

Что бэкапится: CronJob `vault/vault-kms-backup` раз в сутки (02:45 UTC) монтирует PVC `data-vault-kms-0` только на
чтение (под садится на тот же узел, что и `vault-kms-0`), упаковывает file storage в `vault-kms-<UTC ts>.tar.gz`,
кладёт рядом `.sha256` и загружает оба файла в бакет RustFS `vault-kms-backups` (версионирование, отдельный
IAM-пользователь `vault-kms-backups` без права удаления, секрет `vault/vault-kms-backup-s3`). Разовый запуск —
`make vault-kms-backup-now`, проверка — `make test-vault-kms-backup`, алерты `VaultKmsBackupJobFailed` /
`VaultKmsBackupTooOld` / `VaultKmsBackupNeverSucceeded`.

Архив содержит данные, зашифрованные барьером `vault-kms`. Расшифровать их можно только ключом распечатывания из
Keychain (`vault-kms-0-unseal`, account `devops-practice`) от того же `vault operator init`. Для восстановления нужны
**оба**: архив из `vault-kms-backups` и ключ из Keychain; ключ в бакет не попадает, архив без ключа бесполезен.
Архив снимается с работающего `vault-kms`: file storage пишет каждую запись отдельным файлом, а меняются данные
редко (ключ transit создаётся один раз). Если автоанзил-токен выпущен после бэкапа, `make vault-resume` выпустит новый.

### Восстановление: `make vault-kms-restore`

```bash
make vault-kms-restore CONFIRM=yes                                   # последний архив из бакета
make vault-kms-restore CONFIRM=yes BACKUP=vault-kms-YYYYMMDDTHHMMSSZ.tar.gz
make test-vault
```

Без `CONFIRM=yes` цель только объясняет, что сделает, и выходит с ошибкой, ничего не трогая в кластере. С ним
`scripts/vault-kms-restore.sh`:

1. Через port-forward к RustFS (локальный порт `RUSTFS_LOCAL_PORT`, по умолчанию 19010) под пользователем
   `vault-kms-backups` (ключ из `vault/vault-kms-backup-s3`, передаётся только в вызовы `aws`) скачивает последний
   `vault-kms-*.tar.gz` или указанный `BACKUP` и его `.sha256` во временный каталог `mktemp -d`, проверяет sha256 и
   читаемость архива. Каталог удаляется при выходе, в `$HOME` ничего не пишется.
2. Снимает auto-sync с `root` и `vault-kms`, масштабирует StatefulSet в 0 и ждёт удаления `vault-kms-0`. Если PVC
   `data-vault-kms-0` нет — возвращает auto-sync (ArgoCD создаёт под и новый пустой PVC), ждёт `--for=create` и
   `Running`, затем снова останавливает.
3. Удаляет завершённые Job'ы `vault-kms-backup-*` (их поды держат `kubernetes.io/pvc-protection` на PVC) и падает,
   если какой-то бэкап ещё идёт.
4. Поднимает одноразовый под с образом из живого StatefulSet (uid 100 / gid 1000, restricted securityContext),
   очищает `/vault/data`, проверяет, что он пуст, потоком распаковывает архив, проверяет, что файлов больше нуля,
   удаляет под.
5. `argocd-resume`, ждёт `--for=create` и `Running` для `vault-kms-0`, запускает `scripts/vault-resume.sh`
   (распечатывание ключом из Keychain, проверка/перевыпуск автоанзил-токена).
6. Перезапускает `vault-0`, ждёт Ready и проверяет `vault status`: распечатан, seal `transit`. Печатает время по фазам.

### Ручной запасной путь

Те же шаги руками, если скрипт неприменим (имя архива — `KMS_BACKUP`, скачан и проверен как в п. 1 выше через
`aws --endpoint-url http://127.0.0.1:19000 s3 cp` и `shasum -a 256 -c` во временный каталог):

```bash
make argocd-pause APP=vault-kms
kubectl scale statefulset vault-kms -n vault --replicas=0
kubectl wait --for=delete pod/vault-kms-0 -n vault --timeout=180s
kubectl get jobs -n vault -o name | grep vault-kms-backup- | xargs -r kubectl delete -n vault   # иначе PVC держит pvc-protection
```

Если PVC потерян: `make argocd-resume`, `kubectl wait --for=create pod/vault-kms-0 -n vault --timeout=300s`, дождаться
`Running`, затем снова три команды выше. Далее временный под с образом `vault` из StatefulSet
(`kubectl get sts vault-kms -n vault -o jsonpath='{.spec.template.spec.containers[0].image}'`):

```bash
IMAGE="$(kubectl get sts vault-kms -n vault -o jsonpath='{.spec.template.spec.containers[0].image}')"
kubectl run vault-kms-restore -n vault --image="$IMAGE" --restart=Never --overrides='{
  "spec": {
    "securityContext": {"runAsNonRoot": true, "runAsUser": 100, "runAsGroup": 1000, "seccompProfile": {"type": "RuntimeDefault"}},
    "containers": [{
      "name": "restore", "image": "'"$IMAGE"'", "command": ["sleep", "3600"],
      "securityContext": {"allowPrivilegeEscalation": false, "capabilities": {"drop": ["ALL"]}},
      "volumeMounts": [{"name": "data", "mountPath": "/vault/data"}]
    }],
    "volumes": [{"name": "data", "persistentVolumeClaim": {"claimName": "data-vault-kms-0"}}]
  }
}'
kubectl wait --for=condition=Ready pod/vault-kms-restore -n vault --timeout=120s
kubectl exec -i -n vault vault-kms-restore -- \
  sh -ec 'find /vault/data -mindepth 1 -delete; tar -xzf - -C /vault/data; find /vault/data -type f | wc -l' \
  < "$KMS_BACKUP"
kubectl delete pod vault-kms-restore -n vault

make argocd-resume
kubectl wait --for=create pod/vault-kms-0 -n vault --timeout=300s    # сразу после resume пода ещё может не быть
kubectl wait --for=jsonpath='{.status.phase}'=Running pod/vault-kms-0 -n vault --timeout=300s
make vault-resume
kubectl delete pod vault-0 -n vault && make test-vault
```

Замечания:

- На minikube PV — hostPath: заново созданный PVC с тем же именем получает тот же каталог на узле, поэтому удаление
  PVC там не настоящая потеря данных. Восстановление всё равно сначала очищает том, так что результат — ровно архив.
- StorageClass `standard-retain` оставляет старый PV в состоянии `Released`. Это последний источник данных, если
  архива нет: его можно вручную вернуть в работу (снять `claimRef`) или смонтировать для копирования.
- `make argocd-resume` патчит `automated` из git-файла каждому Application, у которого он снят (`root` и
  поставленные на паузу). Повторный apply только `root` не помогал: его sync ждал `vault-kms` на паузе (OutOfSync,
  health Progressing) и не возвращал ему `automated`. `kubectl apply -k k8s/argocd` тоже не годится: он вешает
  `last-applied-configuration`, и `root` остаётся OutOfSync.

### Учения 2026-12-05

PVC `data-vault-kms-0` удалён вручную, восстановление по старой версии этого раздела. Хронология (UTC): бэкап 17:53,
удаление PVC 17:54, архив залит 18:01, `vault-kms` распечатан 18:04:34, `vault-0` перезапущен и распечатан через
transit, маркер в KV на месте — 18:04:53. Итого ~11 минут вместе с разбором проблем. `make test-vault`,
`test-vault-kms-backup`, `test-vso` зелёные, все Application Healthy.

Что сломалось:

1. Удаление PVC зависло: поды завершённых Job'ов `vault-kms-backup` держали `pvc-protection`. Теперь у Job'ов
   бэкапа и снапшотов `ttlSecondsAfterFinished: 3600`, а восстановление удаляет их само.
2. На minikube hostPath новый PVC переиспользует тот же каталог, поэтому «потеря» PVC данные не стёрла; восстановление
   очищает том до распаковки.
3. `kubectl wait` сразу после `argocd-resume` падал: пода ещё не было. Нужен `--for=create` перед ожиданием `Running`.
4. `make argocd-resume` (повторный apply только `root`) не вернул auto-sync `vault-kms`; пришлось патчить вручную.
   Исправлено: `argocd-resume` патчит `automated` из git каждому Application на паузе.

Повторные учения тем же днём одной командой `make vault-kms-restore CONFIRM=yes` после удаления PVC: 60 секунд
(скачивание 2 с, новый PVC 10 с, очистка и заливка 33 с, распечатывание 1 с, рестарт `vault-0` 14 с), маркер на
месте, `vault-0` распечатан через transit.

## 7. Эксплуатация TLS

- cert-manager перевыпускает `vault-tls` за 30 дней до истечения, но Vault перечитывает сертификат только по SIGHUP:
  `kubectl exec -n vault vault-0 -- kill -HUP 1` (или `kubectl delete pod vault-0 -n vault`, распечатается сам).
- То же для `vault-kms-tls`: `kubectl exec -n vault vault-kms-0 -- kill -HUP 1`. Удаление пода `vault-kms-0`
  оставляет его sealed — после него `make vault-resume`.
- CA действует 10 лет. При его перевыпуске (`kubectl delete secret vault-ca-keypair -n vault`) trust-manager сам обновит `vault-ca` во всех namespace; нужен
  перезапуск VSO, приложений и Vault.
- Локальная работа: `scripts/with-vault-tunnels.sh` сам кладёт CA в `.vault/ca.crt` (в `.gitignore`) и выставляет
  `VAULT_CACERT`; браузеру для `make vault-ui` нужно доверить этот CA.
