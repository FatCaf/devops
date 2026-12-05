#!/usr/bin/env bash
set -euo pipefail

NS=database
SOURCE=pg
RESTORE=pg-restore
OBJECT_STORE=rustfs-store
STAGING=recover_live_keys
TABLE="${TABLE:-}"
KEY="${KEY:-id}"
DB="${DB:-tasks_db}"
KEEP_RESTORE="${KEEP_RESTORE:-0}"
TARGET_TIME="$(printf '%s' "${TARGET_TIME:-}" | tr -d '\r\n ')"
TIMEOUT="${PG_RESTORE_TIMEOUT:-900}s"
WAL_ARCHIVE_WAIT=60
IDENT_RE='[a-z_][a-z0-9_]{0,62}'
TIME_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

refuse_without_confirm() {
  [[ "${CONFIRM:-}" == yes ]] && return 0
  cat >&2 <<EOF
Refusing to run without CONFIRM=yes.

make db-recover-rows TABLE=<table|schema.table> TARGET_TIME=<UTC, e.g. 2026-12-05T18:57:48Z> [KEY=id] [DB=tasks_db] [KEEP_RESTORE=1] CONFIRM=yes will:
  1. check that WAL archiving works and TARGET_TIME is inside the recovery window of $OBJECT_STORE
  2. switch the WAL on $SOURCE and restore a new cluster $RESTORE at TARGET_TIME
  3. INSERT into the LIVE $SOURCE cluster every row of TABLE that exists in $RESTORE but whose KEY is missing in $SOURCE (one transaction)
  4. advance the KEY sequence if needed and delete $RESTORE (unless KEEP_RESTORE=1)
Updated rows are not touched, see docs/postgres-pitr-runbook.md.
EOF
  exit 2
}

PHASE_NAMES=()
PHASE_SECONDS=()
SCHEMA=public
NAME=""
QTABLE=""
QKEY=""
COLUMNS=""
RESTORE_APPLIED=0
LIVE_BEFORE=""
MISSING=""
LIVE_AFTER=""

run_phase() {
  local name="$1" started=$SECONDS
  shift
  log "$name"
  "$@"
  PHASE_NAMES+=("$name")
  PHASE_SECONDS+=("$((SECONDS - started))")
}

on_exit() {
  local status=$?
  ((status == 0)) && return 0
  ((RESTORE_APPLIED == 1)) || return 0
  printf '\nFailed after %s was created; it is left in place for inspection (make db-restore-psql).\nRemove it with: make db-restore-clean\n' "$RESTORE" >&2
}

validate_inputs() {
  [[ "$TABLE" =~ ^($IDENT_RE\.)?$IDENT_RE$ ]] || fail "TABLE must be <table> or <schema>.<table> in lower case, got '$TABLE'"
  [[ "$KEY" =~ ^$IDENT_RE$ ]] || fail "KEY must be a lower-case column name, got '$KEY'"
  [[ "$DB" =~ ^$IDENT_RE$ ]] || fail "DB must be a lower-case database name, got '$DB'"
  [[ "$TARGET_TIME" =~ $TIME_RE ]] || fail "TARGET_TIME must be UTC like 2026-12-05T18:57:48Z (make -s db-now), got '$TARGET_TIME'"
  [[ "$KEEP_RESTORE" =~ ^[01]?$ ]] || fail "KEEP_RESTORE must be 0 or 1"
  if [[ "$TABLE" == *.* ]]; then
    SCHEMA="${TABLE%%.*}"
    NAME="${TABLE#*.}"
  else
    NAME="$TABLE"
  fi
  QTABLE="\"$SCHEMA\".\"$NAME\""
  QKEY="\"$KEY\""
}

primary_pod() {
  kubectl get pod -n "$NS" -l "cnpg.io/cluster=$1,cnpg.io/instanceRole=primary" -o name
}

psql_on() {
  local cluster="$1" pod
  shift
  pod="$(primary_pod "$cluster")"
  [[ -n "$pod" ]] || fail "no primary pod for cluster $cluster in namespace $NS"
  kubectl exec -i -n "$NS" "$pod" -c postgres -- psql -X -q -v ON_ERROR_STOP=1 -d "$DB" "$@"
}

query_on() {
  psql_on "$1" -Atc "$2" | tr -d '\r'
}

preflight() {
  local archiving first now unique
  archiving="$(kubectl get cluster "$SOURCE" -n "$NS" -o json \
    | jq -r '.status.conditions[]? | select(.type == "ContinuousArchiving") | .status')"
  [[ "$archiving" == True ]] || fail "cluster $SOURCE has ContinuousArchiving='${archiving:-unknown}', WAL is not being archived"
  if kubectl get cluster "$RESTORE" -n "$NS" >/dev/null 2>&1; then
    fail "cluster $RESTORE already exists; inspect it or remove it with make db-restore-clean, then retry"
  fi
  first="$(kubectl get objectstore "$OBJECT_STORE" -n "$NS" \
    -o jsonpath="{.status.serverRecoveryWindow.$SOURCE.firstRecoverabilityPoint}")"
  [[ -n "$first" ]] || fail "ObjectStore $OBJECT_STORE has no completed base backup of $SOURCE yet (make db-backup)"
  [[ ! "$TARGET_TIME" < "$first" ]] || fail "TARGET_TIME $TARGET_TIME is before the first recoverable point $first"
  now="$(query_on "$SOURCE" "SELECT to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"');")"
  [[ "$TARGET_TIME" < "$now" ]] || fail "TARGET_TIME $TARGET_TIME is not in the past (database time is $now)"
  unique="$(query_on "$SOURCE" "SELECT count(*) FROM pg_index i JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = i.indkey[0] WHERE i.indrelid = to_regclass('$QTABLE') AND i.indisunique AND i.indnkeyatts = 1 AND a.attname = '$KEY';")"
  [[ "$unique" != 0 ]] || fail "$SCHEMA.$NAME does not exist in $SOURCE/$DB or $KEY is not a single-column primary key or unique key"
  COLUMNS="$(query_on "$SOURCE" "SELECT string_agg(quote_ident(attname), ', ' ORDER BY attnum) FROM pg_attribute WHERE attrelid = '$QTABLE'::regclass AND attnum > 0 AND NOT attisdropped AND attgenerated = '';")"
  printf 'first recoverable point %s, target %s, database time %s\n' "$first" "$TARGET_TIME" "$now"
}

archive_current_wal() {
  local segment archived waited=0
  segment="$(query_on "$SOURCE" "SELECT pg_walfile_name(pg_switch_wal());")"
  until [[ "$(query_on "$SOURCE" "SELECT coalesce(last_archived_wal >= '$segment', false) FROM pg_stat_archiver;")" == t ]]; do
    ((waited >= WAL_ARCHIVE_WAIT)) && fail "WAL segment $segment was not archived within ${WAL_ARCHIVE_WAIT}s"
    sleep 2
    waited=$((waited + 2))
  done
  archived="$(query_on "$SOURCE" "SELECT last_archived_wal FROM pg_stat_archiver;")"
  printf 'archived up to %s\n' "$archived"
}

restore_cluster() {
  RESTORE_APPLIED=1
  kubectl kustomize "$ROOT_DIR/k8s/platform/postgres-restore" \
    | sed "s|targetTime: .*|targetTime: \"$TARGET_TIME\"|" \
    | kubectl apply -f - >/dev/null
  kubectl wait --for=create "cluster/$RESTORE" -n "$NS" --timeout=60s >/dev/null
  kubectl wait --for=condition=Ready "cluster/$RESTORE" -n "$NS" --timeout="$TIMEOUT"
}

stage_live_keys() {
  [[ "$(query_on "$RESTORE" "SELECT to_regclass('$QTABLE') IS NOT NULL;")" == t ]] \
    || fail "$SCHEMA.$NAME does not exist in $RESTORE at $TARGET_TIME"
  psql_on "$RESTORE" -c "SET client_min_messages = warning; DROP TABLE IF EXISTS public.$STAGING; CREATE UNLOGGED TABLE public.$STAGING AS SELECT $QKEY AS k FROM $QTABLE WITH NO DATA;"
  LIVE_BEFORE="$(query_on "$SOURCE" "SELECT count(*) FROM $QTABLE;")"
  psql_on "$SOURCE" -c "COPY (SELECT $QKEY FROM $QTABLE) TO STDOUT" \
    | psql_on "$RESTORE" -c "COPY public.$STAGING FROM STDIN"
  psql_on "$RESTORE" -c "ANALYZE public.$STAGING;"
  MISSING="$(query_on "$RESTORE" "SELECT count(*) FROM $QTABLE t WHERE t.$QKEY IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.$STAGING l WHERE l.k = t.$QKEY);")"
  printf 'live rows in %s: %s, rows to recover from %s: %s\n' "$SOURCE" "$LIVE_BEFORE" "$RESTORE" "$MISSING"
}

insert_sql_head() {
  printf 'BEGIN;\nCOPY %s (%s) FROM STDIN;\n' "$QTABLE" "$COLUMNS"
}

insert_sql_tail() {
  cat <<EOF
\\.
SELECT 1 / (:ROW_COUNT = $MISSING)::int AS copy_complete \\gset
DO \$\$
DECLARE
  seq text := pg_get_serial_sequence('$QTABLE', '$KEY');
  top bigint;
  seq_last bigint;
BEGIN
  IF seq IS NULL THEN
    RETURN;
  END IF;
  SELECT max($QKEY) INTO top FROM $QTABLE;
  EXECUTE format('SELECT last_value FROM %s', seq) INTO seq_last;
  IF top > seq_last THEN
    PERFORM setval(seq, top);
    RAISE NOTICE 'sequence % advanced from % to %', seq, seq_last, top;
  END IF;
END
\$\$;
COMMIT;
EOF
}

copy_missing_rows() {
  if [[ "$MISSING" == 0 ]]; then
    printf 'nothing to recover\n'
    LIVE_AFTER="$LIVE_BEFORE"
    return 0
  fi
  {
    insert_sql_head
    psql_on "$RESTORE" -c "COPY (SELECT $COLUMNS FROM $QTABLE t WHERE t.$QKEY IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.$STAGING l WHERE l.k = t.$QKEY)) TO STDOUT"
    insert_sql_tail
  } | psql_on "$SOURCE" -f - \
    || fail "copy into $SOURCE failed or did not insert exactly $MISSING rows; the transaction was rolled back, $SOURCE is unchanged"
  LIVE_AFTER="$(query_on "$SOURCE" "SELECT count(*) FROM $QTABLE;")"
}

drop_staging() {
  psql_on "$RESTORE" -c "SET client_min_messages = warning; DROP TABLE IF EXISTS public.$STAGING;"
}

remove_restore() {
  kubectl delete -k "$ROOT_DIR/k8s/platform/postgres-restore" --ignore-not-found --wait=true >/dev/null
  RESTORE_APPLIED=0
}

print_summary() {
  local index total=0
  log "Recovered $MISSING rows into $SOURCE/$DB $SCHEMA.$NAME at $TARGET_TIME"
  printf '  live before %s, recovered %s, live after %s\n' "$LIVE_BEFORE" "$MISSING" "$LIVE_AFTER"
  for index in "${!PHASE_NAMES[@]}"; do
    printf '  %-40s %5ss\n' "${PHASE_NAMES[$index]}" "${PHASE_SECONDS[$index]}"
    total=$((total + PHASE_SECONDS[index]))
  done
  printf '  %-40s %5ss\n' "total" "$total"
  if [[ "$KEEP_RESTORE" == 1 ]]; then
    printf '  %s kept: make db-restore-psql, then make db-restore-clean\n' "$RESTORE"
  fi
}

main() {
  refuse_without_confirm
  validate_inputs
  require_commands kubectl jq sed
  trap on_exit EXIT
  run_phase "Preflight checks" preflight
  run_phase "Archive the current WAL of $SOURCE" archive_current_wal
  run_phase "Restore $RESTORE at $TARGET_TIME" restore_cluster
  run_phase "Stage live keys in $RESTORE" stage_live_keys
  run_phase "Copy missing rows into $SOURCE" copy_missing_rows
  if [[ "$KEEP_RESTORE" == 1 ]]; then
    run_phase "Drop staging table in $RESTORE" drop_staging
  else
    run_phase "Delete $RESTORE" remove_restore
  fi
  print_summary
}

main "$@"
