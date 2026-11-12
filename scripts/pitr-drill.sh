#!/usr/bin/env bash
set -euo pipefail

NS=database
SOURCE=pg
RESTORE=pg-restore
DB=tasks_db
TABLE=pitr_drill
PLUGIN=barman-cloud.cloudnative-pg.io
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nFAIL: %s\n' "$*" >&2; exit 1; }

psql_source() {
  kubectl cnpg psql "$SOURCE" -n "$NS" -- "$DB" -Atc "$1" 2>/dev/null | tr -d '\r'
}

psql_restore() {
  kubectl cnpg psql "$RESTORE" -n "$NS" -- "$DB" -Atc "$1" 2>/dev/null | tr -d '\r'
}

has_completed_backup() {
  kubectl get backups -n "$NS" -o json \
    | jq -e --arg c "$SOURCE" '[.items[] | select(.spec.cluster.name == $c and .status.phase == "completed")] | length > 0' >/dev/null
}

wait_for_backup() {
  local name="$1" phase=""
  for _ in $(seq 1 100); do
    phase="$(kubectl get backup "$name" -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [[ "$phase" == "completed" ]] && return 0
    [[ "$phase" == "failed" ]] && fail "backup $name failed: $(kubectl get backup "$name" -n "$NS" -o jsonpath='{.status.error}')"
    sleep 3
  done
  fail "backup $name did not complete (phase: ${phase:-none})"
}

log "Removing leftovers from a previous drill"
kubectl delete -k "$ROOT_DIR/k8s/platform/postgres-restore" --ignore-not-found --wait=true >/dev/null
psql_source "DROP TABLE IF EXISTS $TABLE;" >/dev/null

if ! has_completed_backup; then
  log "No completed base backup yet, taking one"
  BACKUP="pitr-base-$(date +%s)"
  kubectl apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: $BACKUP
  namespace: $NS
spec:
  cluster:
    name: $SOURCE
  method: plugin
  pluginConfiguration:
    name: $PLUGIN
EOF
  wait_for_backup "$BACKUP"
fi

log "Writing good data"
psql_source "CREATE TABLE $TABLE (id int PRIMARY KEY, note text); INSERT INTO $TABLE VALUES (1, 'before disaster 1'), (2, 'before disaster 2');" >/dev/null

sleep 2
TARGET_TIME="$(psql_source "SELECT to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"');")"
[[ "$TARGET_TIME" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || fail "bad target time: '$TARGET_TIME'"
echo "TARGET_TIME=$TARGET_TIME"
sleep 5

log "Simulating the disaster and archiving the WAL segment"
psql_source "DROP TABLE $TABLE;" >/dev/null
psql_source "SELECT pg_switch_wal();" >/dev/null
sleep 10

log "Restoring into $RESTORE at $TARGET_TIME"
kubectl kustomize "$ROOT_DIR/k8s/platform/postgres-restore" \
  | sed "s|targetTime: .*|targetTime: \"$TARGET_TIME\"|" \
  | kubectl apply -f - >/dev/null
kubectl wait --for=condition=Ready "cluster/$RESTORE" -n "$NS" --timeout=600s

log "Verifying restored data"
ROWS="$(psql_restore "SELECT count(*) FROM $TABLE;")"
[[ "$ROWS" == "2" ]] || fail "expected 2 rows in $RESTORE.$TABLE, got '${ROWS:-none}'"
SOURCE_HAS_TABLE="$(psql_source "SELECT to_regclass('public.$TABLE') IS NOT NULL;")"
[[ "$SOURCE_HAS_TABLE" == "f" ]] || fail "$TABLE unexpectedly exists in $SOURCE"
echo "OK: $RESTORE has $ROWS rows in $TABLE, $SOURCE does not have the table"

if [[ "${KEEP_RESTORE:-0}" != "1" ]]; then
  log "Cleaning up $RESTORE (set KEEP_RESTORE=1 to keep it)"
  kubectl delete -k "$ROOT_DIR/k8s/platform/postgres-restore" --ignore-not-found >/dev/null
fi

printf '\nPITR drill passed\n'
