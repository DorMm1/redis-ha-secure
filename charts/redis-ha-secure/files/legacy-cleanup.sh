#!/bin/bash
# =============================================================================
# legacy-cleanup.sh - post-install / post-upgrade hook (image: alpine/k8s)
# Upgrade from chart 1.x: once every Redis pod runs the Vault-based template (vault-agent
# sidecar, Ready) and HAProxy no longer references the old auth Secret, delete the
# chart 1.x Kubernetes Secrets. Their passwords were imported into Vault by the build Job.
# Idempotent: nothing to do on fresh installs or after the first successful run.
# =============================================================================
set -euo pipefail
: "${NAMESPACE:?}" "${FULLNAME:?}" "${REPLICAS:?}" "${HAPROXY_ENABLED:?}" "${TIMEOUT_SECONDS:=600}"
export HOME=/tmp
log() { printf '%s [legacy-cleanup] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

exists() { kubectl get secret -n "$1" "$2" -o name >/dev/null 2>&1; }

todo=()
for s in ${NS_SECRETS:-}; do exists "$NAMESPACE" "$s" && todo+=("$NAMESPACE/$s"); done
for e in ${CLIENT_SECRETS:-}; do exists "${e%%/*}" "${e#*/}" && todo+=("$e"); done
if [ "${#todo[@]}" -eq 0 ]; then
  log "no chart 1.x Secret left: nothing to do"
  exit 0
fi
log "chart 1.x Secrets present: ${todo[*]}"

redis_converged() {
  local i pod c ready
  for i in $(seq 0 $((REPLICAS - 1))); do
    pod="${FULLNAME}-server-${i}"
    c=$(kubectl get pod -n "$NAMESPACE" "$pod" -o jsonpath='{.spec.containers[*].name}' 2>/dev/null) || return 1
    case " $c " in *" vault-agent "*) ;; *) return 1 ;; esac
    # Step-1 pods (values-vault-migration.yaml) still read $AUTH from the 1.x Secret.
    kubectl get pod -n "$NAMESPACE" "$pod" -o json | jq -e '[.spec.containers[], .spec.initContainers[]? | .env[]?.valueFrom.secretKeyRef // empty] | length == 0' >/dev/null || return 1
    ready=$(kubectl get pod -n "$NAMESPACE" "$pod" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null) || return 1
    [ "$ready" = True ] || return 1
  done
}
haproxy_converged() {
  [ "$HAPROXY_ENABLED" = "true" ] || return 0
  local d
  d=$(kubectl get deployment -n "$NAMESPACE" "${FULLNAME}-haproxy" -o json 2>/dev/null) || return 1
  # The 1.x template injected AUTH from the infra Secret into every HAProxy container.
  jq -e '[.spec.template.spec.containers[].env[]?.valueFrom.secretKeyRef // empty] | length == 0' <<<"$d" >/dev/null || return 1
  jq -e '(.status.observedGeneration // 0) >= .metadata.generation
         and (.status.updatedReplicas // 0) == .spec.replicas
         and (.status.availableReplicas // 0) == .spec.replicas
         and (.status.replicas // 0) == .spec.replicas' <<<"$d" >/dev/null
}

deadline=$(($(date +%s) + TIMEOUT_SECONDS))
until redis_converged && haproxy_converged; do
  if [ "$(date +%s)" -ge "$deadline" ]; then
    log "ERROR: Redis pods / HAProxy are not all on the Vault-based template yet. The old Secrets are kept; the next sync retries."
    exit 1
  fi
  sleep 10
done
log "every Redis pod runs the Vault-based template; HAProxy (if enabled) holds no Secret reference"

for e in "${todo[@]}"; do
  kubectl delete secret -n "${e%%/*}" "${e#*/}" --ignore-not-found >/dev/null
  log "deleted Secret ${e}"
done
log "done: no chart 1.x Secret left (credentials live in Vault only)"
