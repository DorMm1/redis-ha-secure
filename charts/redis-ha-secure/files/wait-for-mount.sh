#!/bin/bash
# =============================================================================
# wait-for-mount.sh - init container of the reload Job and the drift CronJob
# (image: alpine/k8s). Reads the acl-watch sidecar of every Redis pod
# (`kubectl logs`, read-only) and waits until Vault Agent has rendered the ACL revision
# this Job was started with ($ACL_DIR, rendered by this pod's own injected vault-agent-init
# from the same Vault path). Only after that does the main container run ACL LOAD, so an old
# file can never be (re)loaded.
#   MODE=wait   (reload): block until every pod reports the expected revision
#   MODE=report (drift) : write the current per-pod report to /shared/mounted.txt
# Pods still running the chart 1.x template (no vault-agent container: upgrade window)
# can never render the Vault revision. They are listed in /shared/legacy-pods and the
# reload Job applies the ACLs to them at runtime instead (their restart loads the file).
# =============================================================================
set -euo pipefail
: "${NAMESPACE:?}" "${FULLNAME:?}" "${REPLICAS:?}" "${MODE:=wait}" "${TIMEOUT_SECONDS:=600}"
export HOME=/tmp
ACL_DIR=${ACL_DIR:-/vault/secrets}
rev_of() { sed -n '1s/^user acl-revision .*#\([0-9a-f]\{64\}\).*$/\1/p' "$1"; }
want="acl-revision users=$(rev_of "$ACL_DIR/users.acl") sentinel=$(rev_of "$ACL_DIR/sentinel-users.acl")"
deadline=$(($(date +%s) + TIMEOUT_SECONDS))
log() { printf '%s [wait-for-mount] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
[ -n "$(rev_of "$ACL_DIR/users.acl")" ] || { log "ERROR: $ACL_DIR/users.acl (rendered from Vault) has no revision marker"; exit 1; }

# is_legacy <pod>: 0 = the pod runs the chart 1.x template (no vault-agent sidecar)
is_legacy() {
  local c
  c=$(kubectl get pod -n "$NAMESPACE" "$1" -o jsonpath='{.spec.containers[*].name}' 2>/dev/null) || return 1
  [ -n "$c" ] || return 1
  case " $c " in *" vault-agent "*) return 1 ;; *) return 0 ;; esac
}
: >/shared/legacy-pods

current() {
  local l
  l=$(kubectl logs -n "$NAMESPACE" "$1" -c acl-watch --tail=5 2>/dev/null | grep '^acl-revision ' | tail -n1) || true
  printf '%s' "$l"
}

if [ "$MODE" = report ]; then
  : >/shared/mounted.txt
  for i in $(seq 0 $((REPLICAS - 1))); do
    pod="${FULLNAME}-server-${i}"
    if is_legacy "$pod"; then
      echo "${pod} legacy-template" >>/shared/mounted.txt
    else
      echo "${pod} $(current "$pod")" >>/shared/mounted.txt
    fi
  done
  echo "expected ${want}" >>/shared/mounted.txt
  exit 0
fi

log "waiting for Vault Agent to render: ${want}"
# No Redis pod exists at all (StatefulSet scaled to 0, or pods not created yet during an
# upgrade that also scales up): nothing to reload, every pod reads the current Secret
# when it starts. A PARTIALLY missing set still waits (and fails): that cluster is degraded.
existing=0
for i in $(seq 0 $((REPLICAS - 1))); do
  out=$(kubectl get pod -n "$NAMESPACE" "${FULLNAME}-server-${i}" -o name 2>&1) || true
  case "$out" in *NotFound*) ;; *) existing=$((existing + 1)) ;; esac
done
if [ "$existing" -eq 0 ]; then
  log "no Redis pod exists: nothing to reload (pods render the current revision at start)"
  touch /shared/no-pods
  exit 0
fi
for i in $(seq 0 $((REPLICAS - 1))); do
  pod="${FULLNAME}-server-${i}"
  if is_legacy "$pod"; then
    echo "$i" >>/shared/legacy-pods
    log "${pod}: chart 1.x template (no Vault Agent), ACLs will be applied at runtime; its restart loads the Vault file"
    continue
  fi
  until [ "$(current "$pod")" = "$want" ]; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      log "ERROR: ${pod} still reports '$(current "$pod")'"
      exit 1
    fi
    sleep 5
  done
  log "${pod}: new ACL revision rendered"
done
