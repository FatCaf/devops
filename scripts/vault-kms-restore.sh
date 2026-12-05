#!/usr/bin/env bash
set -euo pipefail
umask 077

NS=vault
KMS_APP=vault-kms
KMS_STS=vault-kms
KMS_POD=vault-kms-0
KMS_PVC=data-vault-kms-0
PRIMARY_POD=vault-0
RESTORE_POD=vault-kms-restore
BACKUP_JOB_PREFIX=vault-kms-backup-
BACKUP_POD_LABEL=app.kubernetes.io/name=vault-kms-backup
BUCKET=vault-kms-backups
S3_USER=vault-kms-backups
S3_SECRET=vault-kms-backup-s3
RUSTFS_LOCAL_PORT="${RUSTFS_LOCAL_PORT:-19010}"
S3_ENDPOINT="http://127.0.0.1:$RUSTFS_LOCAL_PORT"
TIMEOUT="${VAULT_POD_TIMEOUT:-900}s"
BACKUP_NAME_PATTERN='^vault-kms-[0-9]{8}T[0-9]{6}Z\.tar\.gz$'

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

refuse_without_confirm() {
  [[ "${CONFIRM:-}" == yes ]] && return 0
  cat >&2 <<EOF
Refusing to run without CONFIRM=yes.

make vault-kms-restore CONFIRM=yes [BACKUP=vault-kms-<UTC ts>.tar.gz] will:
  1. download the latest (or the given) archive from RustFS bucket $BUCKET and verify its sha256
  2. pause ArgoCD auto-sync of root and $KMS_APP, scale $KMS_STS to 0, delete finished backup Jobs
  3. WIPE every file in PVC $KMS_PVC and extract the archive into it
  4. resume ArgoCD, unseal $KMS_POD with the Keychain key, restart $PRIMARY_POD and check transit auto-unseal
EOF
  exit 2
}

PHASE_NAMES=()
PHASE_SECONDS=()
WORK_DIR=""
FORWARD_PID=""
S3_SECRET_KEY=""
VAULT_IMAGE=""

run_phase() {
  local name="$1" started=$SECONDS
  shift
  log "$name"
  "$@"
  PHASE_NAMES+=("$name")
  PHASE_SECONDS+=("$((SECONDS - started))")
}

stop_rustfs_forward() {
  if [[ -n "$FORWARD_PID" ]]; then
    kill "$FORWARD_PID" 2>/dev/null || true
    FORWARD_PID=""
  fi
}

cleanup() {
  stop_rustfs_forward
  kubectl delete pod "$RESTORE_POD" -n "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  if [[ -n "$WORK_DIR" ]]; then
    rm -rf "$WORK_DIR"
  fi
}

start_rustfs_forward() {
  local waited=0
  kubectl port-forward -n backup svc/rustfs "$RUSTFS_LOCAL_PORT:9000" >/dev/null 2>&1 &
  FORWARD_PID=$!
  until nc -z 127.0.0.1 "$RUSTFS_LOCAL_PORT" 2>/dev/null; do
    ((waited >= 30)) && fail "port-forward to RustFS on $RUSTFS_LOCAL_PORT did not come up"
    sleep 1
    waited=$((waited + 1))
  done
}

s3() {
  AWS_ACCESS_KEY_ID="$S3_USER" AWS_SECRET_ACCESS_KEY="$S3_SECRET_KEY" AWS_DEFAULT_REGION=us-east-1 AWS_PAGER="" \
    aws --endpoint-url "$S3_ENDPOINT" "$@"
}

latest_backup() {
  s3 s3api list-objects-v2 --bucket "$BUCKET" --prefix vault-kms- --output json \
    | jq -r '[(.Contents // [])[] | .Key | select(endswith(".tar.gz"))] | sort | last // empty'
}

download_backup() {
  WORK_DIR="$(mktemp -d)"
  S3_SECRET_KEY="$(kubectl get secret "$S3_SECRET" -n "$NS" -o jsonpath='{.data.ACCESS_SECRET_KEY}' | base64 -d)"
  [[ -n "$S3_SECRET_KEY" ]] || fail "secret $NS/$S3_SECRET has no ACCESS_SECRET_KEY"
  start_rustfs_forward
  if [[ -z "${BACKUP:-}" ]]; then
    BACKUP="$(latest_backup)"
    [[ -n "$BACKUP" ]] || fail "no vault-kms-*.tar.gz in bucket $BUCKET"
  fi
  [[ "$BACKUP" =~ $BACKUP_NAME_PATTERN ]] || fail "BACKUP=$BACKUP is not a vault-kms-<UTC ts>.tar.gz name"
  printf 'Restoring %s\n' "$BACKUP"
  s3 s3 cp --only-show-errors "s3://$BUCKET/$BACKUP" "$WORK_DIR/$BACKUP"
  s3 s3 cp --only-show-errors "s3://$BUCKET/$BACKUP.sha256" "$WORK_DIR/$BACKUP.sha256"
  stop_rustfs_forward
  (cd "$WORK_DIR" && shasum -a 256 -c "$BACKUP.sha256")
  tar -tzf "$WORK_DIR/$BACKUP" >/dev/null || fail "$BACKUP is not a readable gzip tar archive"
}

stop_kms() {
  argocd_pause_app "$KMS_APP"
  kubectl scale statefulset "$KMS_STS" -n "$NS" --replicas=0 >/dev/null
  kubectl wait --for=delete "pod/$KMS_POD" -n "$NS" --timeout="$TIMEOUT"
}

wait_kms_running() {
  kubectl wait --for=create "pod/$KMS_POD" -n "$NS" --timeout="$TIMEOUT"
  kubectl wait --for=jsonpath='{.status.phase}'=Running "pod/$KMS_POD" -n "$NS" --timeout="$TIMEOUT"
}

ensure_pvc() {
  kubectl get pvc "$KMS_PVC" -n "$NS" >/dev/null 2>&1 && return 0
  printf 'PVC %s is missing, letting ArgoCD recreate the StatefulSet and an empty PVC\n' "$KMS_PVC"
  argocd_resume_all
  wait_kms_running
  stop_kms
  kubectl get pvc "$KMS_PVC" -n "$NS" >/dev/null || fail "PVC $KMS_PVC was not recreated"
}

delete_finished_backup_jobs() {
  local jobs active
  jobs="$(kubectl get jobs -n "$NS" -o json)"
  active="$(jq -r --arg prefix "$BACKUP_JOB_PREFIX" '[.items[] | select(.metadata.name | startswith($prefix)) | select((.status.active // 0) > 0) | .metadata.name] | join(" ")' <<<"$jobs")"
  [[ -z "$active" ]] || fail "backup Job(s) still running: $active; wait for them to finish and retry"
  jq -r --arg prefix "$BACKUP_JOB_PREFIX" '.items[] | select(.metadata.name | startswith($prefix)) | .metadata.name' <<<"$jobs" \
    | while read -r job; do kubectl delete job "$job" -n "$NS" --wait=true >/dev/null; done
  kubectl wait --for=delete pod -l "$BACKUP_POD_LABEL" -n "$NS" --timeout="$TIMEOUT" >/dev/null 2>&1 || true
  [[ -z "$(kubectl get pod -n "$NS" -l "$BACKUP_POD_LABEL" -o name)" ]] || fail "backup pods still hold PVC $KMS_PVC"
}

restore_pod_overrides() {
  jq -n --arg image "$VAULT_IMAGE" --arg pvc "$KMS_PVC" '{
    spec: {
      securityContext: {runAsNonRoot: true, runAsUser: 100, runAsGroup: 1000, seccompProfile: {type: "RuntimeDefault"}},
      containers: [{
        name: "restore", image: $image, command: ["sleep", "3600"],
        securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}},
        volumeMounts: [{name: "data", mountPath: "/vault/data"}]
      }],
      volumes: [{name: "data", persistentVolumeClaim: {claimName: $pvc}}]
    }
  }'
}

restore_volume() {
  local files
  VAULT_IMAGE="$(kubectl get statefulset "$KMS_STS" -n "$NS" -o jsonpath='{.spec.template.spec.containers[?(@.name=="vault")].image}')"
  [[ -n "$VAULT_IMAGE" ]] || fail "cannot read the vault container image from statefulset $KMS_STS"
  kubectl run "$RESTORE_POD" -n "$NS" --image="$VAULT_IMAGE" --restart=Never --overrides="$(restore_pod_overrides)" >/dev/null
  kubectl wait --for=condition=Ready "pod/$RESTORE_POD" -n "$NS" --timeout="$TIMEOUT"
  kubectl exec -n "$NS" "$RESTORE_POD" -- sh -ec 'find /vault/data -mindepth 1 -delete; ! find /vault/data -mindepth 1 | grep -q .' \
    || fail "could not wipe /vault/data in $KMS_PVC"
  kubectl exec -i -n "$NS" "$RESTORE_POD" -- tar -xzf - -C /vault/data <"$WORK_DIR/$BACKUP"
  files="$(kubectl exec -n "$NS" "$RESTORE_POD" -- sh -c 'find /vault/data -type f | wc -l' | tr -d '[:space:]')"
  ((files > 0)) || fail "no files in /vault/data after extracting $BACKUP"
  printf '%s files restored into %s\n' "$files" "$KMS_PVC"
  kubectl delete pod "$RESTORE_POD" -n "$NS" --wait=true >/dev/null
}

start_kms() {
  argocd_resume_all
  wait_kms_running
  "$ROOT_DIR/scripts/vault-resume.sh"
}

restart_primary() {
  kubectl delete pod "$PRIMARY_POD" -n "$NS" --wait=true >/dev/null
  kubectl wait --for=create "pod/$PRIMARY_POD" -n "$NS" --timeout="$TIMEOUT"
  kubectl wait --for=condition=Ready "pod/$PRIMARY_POD" -n "$NS" --timeout="$TIMEOUT"
  kubectl exec -n "$NS" "$PRIMARY_POD" -c vault -- vault status -format=json \
    | jq -e '.initialized and (.sealed | not) and .type == "transit"' >/dev/null \
    || fail "$PRIMARY_POD is not unsealed through the transit seal after restart"
  printf '%s restarted and auto-unsealed through transit\n' "$PRIMARY_POD"
}

print_summary() {
  local index total=0
  log "Restored $BACKUP"
  for index in "${!PHASE_NAMES[@]}"; do
    printf '  %-40s %5ss\n' "${PHASE_NAMES[$index]}" "${PHASE_SECONDS[$index]}"
    total=$((total + PHASE_SECONDS[index]))
  done
  printf '  %-40s %5ss\n' "total" "$total"
}

main() {
  refuse_without_confirm
  require_commands kubectl jq aws nc shasum tar security
  trap cleanup EXIT
  run_phase "Download and verify the archive" download_backup
  run_phase "Stop $KMS_APP" stop_kms
  run_phase "Ensure PVC $KMS_PVC exists" ensure_pvc
  run_phase "Delete finished backup Jobs" delete_finished_backup_jobs
  run_phase "Wipe and restore $KMS_PVC" restore_volume
  run_phase "Resume ArgoCD and unseal $KMS_APP" start_kms
  run_phase "Restart $PRIMARY_POD" restart_primary
  print_summary
}

main "$@"
