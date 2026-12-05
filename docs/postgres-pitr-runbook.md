# PostgreSQL: восстановление строк и PITR

Ранбук для инцидентов с данными в кластере CNPG `pg` (namespace `database`, база `tasks_db`). Бэкапы и WAL уходят
через Barman Cloud Plugin в `ObjectStore` `rustfs-store`; восстановление всегда идёт **рядом**, в отдельный кластер
`pg-restore` (`k8s/platform/postgres-restore`), а не поверх живого. Теория и устройство бэкапов —
[stage-2-postgresql.md, раздел 15](stage-2-postgresql.md) (локальный конспект).

## Что выбрать

| Что случилось | Что делать |
|---|---|
| Случайно удалили строки (`DELETE` без `WHERE`, баг в приложении), остальная база живёт | **A.** `make db-recover-rows` |
| Строки не удалены, а испорчены (`UPDATE` с неверным `WHERE`) | **A.** с `KEEP_RESTORE=1` и ручным `UPDATE` из `pg-restore` |
| Испорчена вся база (неудачная миграция, `DROP TABLE`, шифровальщик) | **B.** полный PITR в `pg-restore`, проверка, перенос данных |

## Предусловия

- Архивирование WAL работает: `kubectl get cluster pg -n database -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}'` → `True`; `make db-wal` показывает свежий `last_archived_time` и `failed_count` без роста.
- Есть `completed` base backup **старше** `TARGET_TIME`: `make db-backups`; нижняя граница —
  `kubectl get objectstore rustfs-store -n database -o jsonpath='{.status.serverRecoveryWindow.pg.firstRecoverabilityPoint}'`.
- Кластера `pg-restore` нет (`kubectl get cluster -n database`); остатки прошлых учений — `make db-restore-clean`.

RPO: WAL архивируется непрерывно, неархивированным остаётся только текущий сегмент; скрипт сам делает
`pg_switch_wal()` и ждёт его архивации, так что потерь нет. RTO на этом стенде: `pg-restore` готов примерно за минуту
(52 с на учениях), копирование строк — секунды.

## Как выбрать TARGET_TIME

`TARGET_TIME` — момент в UTC (`2026-12-05T18:57:48Z`), **за несколько секунд до** ошибки: восстановление остановится
перед первой транзакцией, закоммиченной после этого момента.

- Время ошибки бери из аудита или логов приложения (`kubectl logs` tasks-api, Grafana/Loki), из `log_statement` в логах Postgres, если включён.
- Если заметил ошибку сам — сразу выполни `make -s db-now` и запиши время; потом отними запас до момента ошибки.
- Ошибся в сторону «раньше» — потеряешь в `pg-restore` строки, созданные в этом промежутке, но `db-recover-rows`
  возьмёт только отсутствующие в `pg` ключи, живые данные не пострадают. Ошибся в сторону «позже» — в `pg-restore`
  уже будет удаление, и восстанавливать будет нечего (скрипт честно скажет `rows to recover: 0`).
- После `TARGET_TIME` в WAL должна быть хотя бы одна транзакция, иначе Postgres завершит восстановление ошибкой
  «recovery ended before configured recovery target was reached». При случайном удалении она есть — само удаление.

## A. Вернуть удалённые строки: `make db-recover-rows`

```bash
make db-recover-rows TABLE=tasks TARGET_TIME=2026-12-05T18:57:48Z CONFIRM=yes
make db-recover-rows TABLE=public.tasks TARGET_TIME=... KEY=id DB=tasks_db KEEP_RESTORE=1 CONFIRM=yes
```

Что делает `scripts/pg-recover-rows.sh`:

1. Без `CONFIRM=yes` только печатает план и выходит. Проверяет `TABLE`, `KEY`, `DB` (строгие идентификаторы в нижнем
   регистре) и формат `TARGET_TIME` до любого обращения к кластеру.
2. Preflight: `ContinuousArchiving=True`, `pg-restore` не существует, `TARGET_TIME` не раньше первой точки
   восстановления и в прошлом по часам базы, `KEY` — первичный или уникальный ключ из одной колонки.
3. `pg_switch_wal()` на `pg` и ожидание архивации сегмента.
4. `pg-restore` на `TARGET_TIME`, ожидание `Ready` (до 15 минут, `PG_RESTORE_TIMEOUT`).
5. Ключи живой таблицы потоком `COPY ... TO STDOUT` из `pg` → `COPY ... FROM STDIN` в UNLOGGED-таблицу
   `recover_live_keys` на `pg-restore` (без огромного `NOT IN`).
6. Строки `pg-restore`, ключей которых нет в `pg`, потоком через процесс скрипта (на диск не пишутся) уходят в
   `BEGIN; COPY tasks FROM STDIN; ... COMMIT` на primary `pg`. Перед `COMMIT` проверяется, что вставлено ровно
   столько строк, сколько посчитано; иначе транзакция откатывается целиком. Генерируемые колонки пропускаются.
7. Если `max(KEY)` больше значения последовательности (`pg_get_serial_sequence`), она подтягивается `setval`.
8. Печатает только количества (живых до, восстановлено, живых после) и время фаз; `pg-restore` удаляется, с
   `KEEP_RESTORE=1` остаётся (удаляется только служебная таблица).

При ошибке после создания `pg-restore` скрипт оставляет его для разбора и пишет подсказку: `make db-restore-psql`,
затем `make db-restore-clean`. Повторный запуск безопасен: уже вернувшиеся строки не дублируются.

### Изменённые строки скрипт не возвращает

`db-recover-rows` сравнивает только наличие ключа. Строки, испорченные `UPDATE`, есть в обоих кластерах, поэтому
их нужно сравнить и вернуть вручную:

```bash
make db-recover-rows TABLE=tasks TARGET_TIME=... KEEP_RESTORE=1 CONFIRM=yes
PG="$(kubectl get pod -n database -l cnpg.io/cluster=pg,cnpg.io/instanceRole=primary -o name)"
kubectl exec -i -n database "$PG" -c postgres -- psql -X -v ON_ERROR_STOP=1 -d tasks_db -c "CREATE TABLE tasks_fix (LIKE tasks)"
kubectl exec -n database pg-restore-1 -c postgres -- psql -X -v ON_ERROR_STOP=1 -d tasks_db \
    -c "COPY (SELECT * FROM tasks WHERE <условие порчи>) TO STDOUT" \
  | kubectl exec -i -n database "$PG" -c postgres -- psql -X -v ON_ERROR_STOP=1 -d tasks_db -c "COPY tasks_fix FROM STDIN"
```

Посмотреть разницу (`SELECT ... FROM tasks t JOIN tasks_fix f USING (id) WHERE ...`) и обновить в одной транзакции:

```sql
BEGIN;
UPDATE tasks t SET title = f.title, status = f.status
FROM tasks_fix f
WHERE t.id = f.id AND (t.title, t.status) IS DISTINCT FROM (f.title, f.status);
COMMIT;
DROP TABLE tasks_fix;
```

Перед `UPDATE` убедись, что строки не меняли легитимно после ошибки: такие правки затрутся. Потом `make db-restore-clean`.

## B. Полный PITR кластера

1. Остановить запись в испорченную базу (`kubectl scale deploy -n application ... --replicas=0` после
   `make argocd-pause APP=tasks-api`), чтобы не плодить данные, которые потом придётся сводить.
2. `make db-restore-drill TARGET_TIME=...`, `kubectl wait --for=condition=Ready cluster/pg-restore -n database --timeout=900s`.
3. Проверить данные: `make db-restore-psql`.
4. Вернуть данные. Варианты для этого стенда:
   - **Рекомендуемый: восстановить рядом и скопировать обратно** — поштучно таблицами (`pg_dump -t ... | psql` или
     `COPY` поток, как в разделе A), в живой `pg` с его ролями, Vault-подключением и бэкапами.
   - **Переключить приложение на `pg-restore`** сегодня не поддерживается: адрес `pg-rw` зашит в
     `apps/api/chart/values.yaml` (`database.rwHost`) и в подключении Vault database secrets engine
     (`infra/vault/database.tf`), у `pg-restore` один инстанс и нет архивирования WAL и бэкапов. Для настоящего
     переключения нужен свой Service-алиас и перенастройка Vault — отдельная задача.
   - **Promote вместо `pg`** (пересоздать `pg` из бэкапа на `TARGET_TIME`) уничтожает всё после `TARGET_TIME`
     и требует нового `serverName` в `ObjectStore`, чтобы не смешать таймлайны; на этом стенде не автоматизировано.
5. Вернуть запись (`make argocd-resume`), сделать свежий base backup (`make db-backup`), `make db-restore-clean`.

Автоматические учения полного PITR: `make test-pitr` (таблица `pitr_drill`, около минуты).

## Учения 2026-12-05

- `make test-pitr` прошёл за 71 с.
- Реалистичный сценарий: 50 строк в `tasks`, `TARGET_TIME=18:57:48Z`, в 18:57:51 удалены 25 строк со статусом
  `completed`. `make db-restore-drill` — `pg-restore` готов через 52 с со всеми 50 строками; 25 недостающих строк
  вернулись в `pg` с исходными `id` за 1 с (`COPY (SELECT * FROM tasks WHERE id NOT IN (...)) TO STDOUT` →
  `COPY tasks FROM STDIN` на primary). Уборка: строки учений удалены, `make db-restore-clean`.
- Вывод: не хватало одной команды для возврата строк в живой кластер — появилась `make db-recover-rows`.
- Повтор тем же днём одной командой: 50 строк, `TARGET_TIME=19:05:03Z`, удалены 25, `make db-recover-rows
  TABLE=tasks TARGET_TIME=... CONFIRM=yes` — 61 с (из них восстановление `pg-restore` 57 с), в `pg` снова 50 строк
  с исходными `id`, `pg-restore` удалён. `make test-db test-db-grants test-backup` зелёные.
