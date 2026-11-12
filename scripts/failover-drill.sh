#!/usr/bin/env bash
set -euo pipefail

NS=database
CLUSTER=pg
DB=tasks_db
TABLE=failover_drill
EXPECTED_INSTANCES=3
EXPECTED_REPLICAS=$((EXPECTED_INSTANCES - 1))
SWITCH_TIMEOUT_SECONDS="${SWITCH_TIMEOUT_SECONDS:-180}"
RECOVERY_TIMEOUT_SECONDS="${RECOVERY_TIMEOUT_SECONDS:-600}"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nFAIL: %s\n' "$*" >&2; exit 1; }

psql_primary() {
  kubectl cnpg psql "$CLUSTER" -n "$NS" -- "$DB" -Atc "$1" 2>/dev/null | tr -d '\r'
}

cluster_field() {
  kubectl get cluster "$CLUSTER" -n "$NS" -o jsonpath="{$1}" 2>/dev/null
}

pod_ready() {
  kubectl get pod "$1" -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null
}

pod_role() {
  kubectl get pod "$1" -n "$NS" -o jsonpath='{.metadata.labels.cnpg\.io/instanceRole}' 2>/dev/null
}

wait_until() {
  local timeout="$1" description="$2"
  shift 2
  local deadline=$((SECONDS + timeout))
  until "$@"; do
    ((SECONDS < deadline)) || fail "timed out after ${timeout}s waiting for $description"
    sleep 1
  done
}

cluster_healthy() {
  kubectl get cluster "$CLUSTER" -n "$NS" -o json 2>/dev/null \
    | jq -e --argjson n "$EXPECTED_INSTANCES" \
      '.status.phase == "Cluster in healthy state" and .status.readyInstances == $n' >/dev/null
}

new_primary_ready() {
  local current
  current="$(cluster_field .status.currentPrimary)" || return 1
  [[ -n "$current" && "$current" != "$OLD_PRIMARY" ]] || return 1
  [[ "$(pod_ready "$current")" == "True" ]] || return 1
  [[ "$(psql_primary 'SELECT pg_is_in_recovery();')" == "f" ]]
}

streaming_replicas() {
  psql_primary "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming';"
}

has_synchronous_standby() {
  local count
  count="$(streaming_replicas)" || return 1
  [[ "$count" =~ ^[0-9]+$ ]] && ((count >= 1))
}

has_all_streaming_replicas() {
  [[ "$(streaming_replicas)" == "$EXPECTED_REPLICAS" ]]
}

old_primary_is_ready_replica() {
  [[ "$(pod_role "$OLD_PRIMARY")" == "replica" && "$(pod_ready "$OLD_PRIMARY")" == "True" ]]
}

timeline_advanced() {
  local current
  current="$(cluster_field .status.timelineID)" || return 1
  [[ "$current" =~ ^[0-9]+$ ]] && ((current > TIMELINE_BEFORE))
}

log "Checking that $CLUSTER is healthy with $EXPECTED_INSTANCES ready instances"
cluster_healthy || fail "$CLUSTER is not healthy with $EXPECTED_INSTANCES ready instances (make test-db)"
OLD_PRIMARY="$(cluster_field .status.currentPrimary)"
TIMELINE_BEFORE="$(cluster_field .status.timelineID)"
[[ -n "$OLD_PRIMARY" ]] || fail "cannot read status.currentPrimary"
[[ "$TIMELINE_BEFORE" =~ ^[0-9]+$ ]] || fail "cannot read status.timelineID (got '$TIMELINE_BEFORE')"
echo "primary=$OLD_PRIMARY timeline=$TIMELINE_BEFORE"

log "Writing a marker row on the primary"
MARKER="failover-$(date +%s)"
psql_primary "CREATE TABLE IF NOT EXISTS $TABLE (id bigserial PRIMARY KEY, note text NOT NULL, created_at timestamptz NOT NULL DEFAULT now());" >/dev/null \
  || fail "cannot create $TABLE"
MARKER_ID="$(psql_primary "INSERT INTO $TABLE (note) VALUES ('$MARKER') RETURNING id;" | head -n1)" || true
[[ "$MARKER_ID" =~ ^[0-9]+$ ]] || fail "marker insert failed (got '$MARKER_ID')"
echo "marker=$MARKER id=$MARKER_ID"

log "Deleting primary pod $OLD_PRIMARY"
kubectl delete pod "$OLD_PRIMARY" -n "$NS" --wait=false >/dev/null
SWITCH_STARTED_AT=$SECONDS

log "Waiting for a new primary (timeout ${SWITCH_TIMEOUT_SECONDS}s)"
wait_until "$SWITCH_TIMEOUT_SECONDS" "a new ready primary" new_primary_ready
SWITCH_SECONDS=$((SECONDS - SWITCH_STARTED_AT))
NEW_PRIMARY="$(cluster_field .status.currentPrimary)"
echo "new primary=$NEW_PRIMARY, switch took ${SWITCH_SECONDS}s"

log "Verifying the marker row survived the failover"
MARKER_ROWS="$(psql_primary "SELECT count(*) FROM $TABLE WHERE note = '$MARKER';")" || true
[[ "$MARKER_ROWS" == "1" ]] || fail "expected marker $MARKER on $NEW_PRIMARY, got '${MARKER_ROWS:-none}' rows"
echo "OK: marker $MARKER is present on $NEW_PRIMARY"

log "Waiting for a synchronous standby before writing (dataDurability: required)"
wait_until "$SWITCH_TIMEOUT_SECONDS" "at least one streaming replica on $NEW_PRIMARY" has_synchronous_standby
WRITE_ID="$(psql_primary "INSERT INTO $TABLE (note) VALUES ('after-failover-$MARKER') RETURNING id;" | head -n1)" || true
[[ "$WRITE_ID" =~ ^[0-9]+$ ]] || fail "insert on new primary $NEW_PRIMARY failed (got '$WRITE_ID')"
echo "OK: new primary accepts writes (id=$WRITE_ID)"

log "Waiting for $OLD_PRIMARY to rejoin as a replica and $EXPECTED_INSTANCES instances ready (timeout ${RECOVERY_TIMEOUT_SECONDS}s)"
wait_until "$RECOVERY_TIMEOUT_SECONDS" "$OLD_PRIMARY to become a ready replica" old_primary_is_ready_replica
wait_until "$RECOVERY_TIMEOUT_SECONDS" "$CLUSTER to be healthy with $EXPECTED_INSTANCES ready instances" cluster_healthy
wait_until "$RECOVERY_TIMEOUT_SECONDS" "$EXPECTED_REPLICAS streaming replicas on $NEW_PRIMARY" has_all_streaming_replicas
wait_until "$RECOVERY_TIMEOUT_SECONDS" "status.timelineID to advance past $TIMELINE_BEFORE" timeline_advanced
TIMELINE_AFTER="$(cluster_field .status.timelineID)"

log "Replication on $NEW_PRIMARY"
kubectl cnpg psql "$CLUSTER" -n "$NS" -- -c "SELECT application_name, state, sync_state FROM pg_stat_replication ORDER BY application_name;"

log "Summary"
echo "primary:  $OLD_PRIMARY -> $NEW_PRIMARY"
echo "timeline: $TIMELINE_BEFORE -> $TIMELINE_AFTER"
echo "switch:   ${SWITCH_SECONDS}s"

printf '\nFailover drill passed\n'
