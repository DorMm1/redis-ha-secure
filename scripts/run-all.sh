#!/usr/bin/env bash
# Full live suite on one cluster (default: Docker Desktop with Linkerd), HAProxy mode.
# Starts the throw-away Vault (scripts/ci/vault-dev.sh) and bootstraps it for the release.
# Every step's output goes to $LOG; a summary line per script is appended to $SUMMARY.
#   KUBE_CONTEXT=docker-desktop scripts/run-all.sh
set -uo pipefail
cd "$(dirname "$0")/.."
here=$(pwd); command -v cygpath >/dev/null 2>&1 && here=$(cygpath -m "$here") # native helm on Windows
export KUBE_CONTEXT=${KUBE_CONTEXT:-docker-desktop}
export HAPROXY=1
export EXTRA_VALUES=${EXTRA_VALUES:-$here/charts/redis-ha-secure/values-demo.yaml}
export MESH_INJECT=${MESH_INJECT:-enabled}
LOG=${LOG:-/tmp/run-all.log}
SUMMARY=${SUMMARY:-/tmp/run-all.summary}
: >"$LOG"; : >"$SUMMARY"
step() { # <script>   (a failed deploy step aborts the run: everything after depends on it)
  local t0=$(date +%s)
  echo "######## $1 $(date -u +%FT%TZ)" >>"$LOG"
  "./scripts/$1" "${@:2}" >>"$LOG" 2>&1 </dev/null
  local rc=$?
  local res; res=$(grep -E "^$(basename "$1"): [0-9]+ passed, [0-9]+ failed" "$LOG" | tail -n1)
  printf '%s %-32s rc=%s %4ss  %s\n' "$(date -u +%TZ)" "$1" "$rc" "$(( $(date +%s) - t0 ))" "${res:-no summary line}" >>"$SUMMARY"
  if { [ "$1" = 02-deploy-verify.sh ] && grep -qE 'FAIL.* helm upgrade --install failed' <(tail -n 200 "$LOG"); } || { [ "$1" = ci/vault-dev.sh ] && [ "$rc" != 0 ]; }; then
    echo "ABORT: $1 failed" >>"$SUMMARY"; exit 1
  fi
}
step ci/vault-dev.sh "${NS:-redis}/${RELEASE:-redis}"
step 02-deploy-verify.sh
step 03-acl-dryrun.sh
step 04-default-user-rejected.sh
step 05-failover-test.sh
step 06-acl-reload-test.sh
step 07-haproxy-test.sh
echo "DONE $(date -u +%TZ)" >>"$SUMMARY"
