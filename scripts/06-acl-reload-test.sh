#!/usr/bin/env bash
# 6. ACL update through the reload Job WITHOUT pod restarts:
#    a) add a catalog user -> helm upgrade -> user present on every node + Sentinel,
#       password generated in Vault (clients/<ns>/<sa>), user can authenticate
#    b) rotate the password in Vault (dual-password window), then revoke the old one,
#       applied by the acl-sync CronJob WITHOUT any deploy
#    c) remove the user -> gone everywhere
#    Throughout: pod UIDs, container restartCounts and redis/sentinel run_ids unchanged,
#    and no failover happened.
source "$(dirname "$0")/lib.sh"
mapfile -t VALUES < <(helm_values)
TMP=$(mktmpd)
trap 'rm -rf "$TMP"' EXIT

fingerprint() {
  local i out=""
  out+=$(kubectl -n "$NS" get pods -l "app=redis-ha,release=$RELEASE" \
    -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}:{range .status.containerStatuses[*]}{.name}/{.restartCount},{end}{"\n"}{end}')
  for i in $(seq 0 $((REPLICAS - 1))); do
    out+=$'\n'"redis$i=$(admin_redis "$i" INFO server | tr -d '\r' | grep '^run_id:')"
    out+=$'\n'"sentinel$i=$(admin_sentinel "$i" INFO server | tr -d '\r' | grep '^run_id:')"
  done
  printf '%s\n' "$out"
}
upgrade() { # <description> [extra values file]
  local extra=()
  [ -n "${2:-}" ] && extra=(-f "$2")
  local s=$(date +%s)
  if helm upgrade "$RELEASE" "$CHART" -n "$NS" "${VALUES[@]}" "${extra[@]}" --wait --timeout 15m >/dev/null; then
    ok "$1: helm upgrade + build/reload hooks in $(($(date +%s) - s))s"
  else
    bad "$1: helm upgrade failed"
    kubectl -n "$NS" logs "job/${FULL}-acl-reload" --all-containers --tail=40 || true
    summary; exit 1
  fi
}
user_everywhere() { # <user> <present|absent>
  local i t r has
  for i in $(seq 0 $((REPLICAS - 1))); do
    for t in redis sentinel; do
      # HAProxy mode: catalog users intentionally have no Sentinel account.
      [ "$t" = sentinel ] && [ "$HAPROXY" = 1 ] && continue
      if [ "$t" = redis ]; then r=$(admin_redis "$i" ACL USERS | tr -d '\r'); else r=$(admin_sentinel "$i" ACL USERS | tr -d '\r'); fi
      if grep -qx "$1" <<<"$r"; then has=present; else has=absent; fi
      [ "$has" = "$2" ] || return 1
    done
  done
}
# sync_now: run the acl-sync CronJob once (what its schedule does) and wait for it AND the
# acl-apply Job it starts when the revision changed (Job from the suspended <full>-acl-apply).
APPLY_CJ="${FULL}-acl-apply"
apply_jobs() { kubectl -n "$NS" get jobs -o name | grep "^job.batch/${APPLY_CJ:0:50}-[0-9]*$" | sort || true; }
sync_now() {
  local j="acl-sync-test-$(date +%s)" before new
  before=$(apply_jobs)
  kubectl -n "$NS" create job --from="cronjob/${FULL}-acl-sync" "$j" >/dev/null
  if ! kubectl -n "$NS" wait --for=condition=complete "job/$j" --timeout=600s >/dev/null; then
    bad "$1: acl-sync failed"; kubectl -n "$NS" logs "job/$j" --all-containers --tail=30 || true; return
  fi
  new=$(comm -13 <(printf '%s\n' "$before") <(apply_jobs) | tail -n1)
  if [ -z "$new" ]; then
    bad "$1: acl-sync started no acl-apply Job"; kubectl -n "$NS" logs "job/$j" --all-containers --tail=30 || true
  elif kubectl -n "$NS" wait --for=condition=complete "$new" --timeout=600s >/dev/null; then
    ok "$1: applied by the acl-sync CronJob -> ${new#job.batch/} (no deploy)"
  else
    bad "$1: ${new#job.batch/} failed"; kubectl -n "$NS" logs "$new" --all-containers --tail=30 || true
  fi
}
VPATH="$KV_MOUNT/$KV_BASE/clients/orders/orders-batch"
export VAULT_CMD="kubectl -n $VAULT_NS exec -i deploy/vault -- vault"
# PONG and no AUTH error (`default` is password-less: after a failed AUTH redis-cli would
# carry on unauthenticated, so PONG alone proves nothing)
auth_on() { [ "$(cli_as "$(pod "$1")" redis "$2" "$3" localhost 6379 PING 2>&1 | tr -d '\r')" = PONG ]; }
auth_ok() { auth_on "$(master_index)" "$1" "$2"; }

master_before=$(master_index)
fp_before=$(fingerprint)
NEWUSER=system.serviceaccount.orders.orders-batch

info "a) add orders/orders-batch (read-only on orders:batch:)"
# Append the new user to the catalog currently deployed (JSON is valid YAML).
PY=$(command -v python3 || command -v python)
helm get values "$RELEASE" -n "$NS" -o json | "$PY" -c '
import json, sys
v = json.load(sys.stdin)
users = v.get("aclUsers", [])
users.append({"namespace": "orders", "serviceAccount": "orders-batch",
              "redis": [{"keyPrefix": "orders:batch:", "access": ["read"]}]})
print(json.dumps({"aclUsers": users}))' >"$TMP/add.yaml"
upgrade "add user" "$TMP/add.yaml"
check "$NEWUSER present on all redis nodes + sentinels" user_everywhere "$NEWUSER" present
pw=$(vault_val clients/orders/orders-batch password)
[ -n "$pw" ] && ok "password generated in Vault $VPATH" || bad "password missing in Vault"
kubectl -n orders get secret redis-acl-orders-batch >/dev/null 2>&1 && bad "a Kubernetes Secret was created for orders-batch" || ok "no Kubernetes Secret created for orders-batch"
check "$NEWUSER authenticates on the master" auth_ok "$NEWUSER" "$pw"
r=$(admin_redis 0 ACL DRYRUN "$NEWUSER" SET orders:batch:x 1 | tr -d '\r')
[ "$r" != OK ] && ok "$NEWUSER is read-only (SET denied)" || bad "$NEWUSER could write"

info "b) rotate orders-batch password in Vault (dual-password window), no deploy"
"$ROOT/scripts/rotate-password.sh" start "$VPATH" >/dev/null
newpw=$(vault_val clients/orders/orders-batch password)
sync_now "rotation start"
check "old password still accepted during the window" auth_ok "$NEWUSER" "$pw"
check "new password accepted" auth_ok "$NEWUSER" "$newpw"
"$ROOT/scripts/rotate-password.sh" finish "$VPATH" >/dev/null
[ -z "$(vault_val clients/orders/orders-batch password-previous)" ] && ok "password-previous removed from Vault" || bad "password-previous still in Vault"
sync_now "rotation finish"
if auth_ok "$NEWUSER" "$pw"; then bad "old password still accepted after finish"; else ok "old password rejected on the master after finish"; fi
for i in $(seq 0 $((REPLICAS - 1))); do
  auth_on "$i" "$NEWUSER" "$pw" && bad "old password accepted on node $i" || ok "old password rejected on node $i"
done
check "new password accepted after finish" auth_ok "$NEWUSER" "$newpw"
unset pw newpw

info "c) remove the user again"
upgrade "remove user"
check "$NEWUSER absent on all redis nodes + sentinels" user_everywhere "$NEWUSER" absent

info "no restarts, no failover"
fp_after=$(fingerprint)
if [ "$fp_before" = "$fp_after" ]; then
  ok "pod UIDs, container restartCounts and redis/sentinel run_ids unchanged across 2 upgrades + 2 syncs"
else
  bad "pods/processes changed:"; diff <(echo "$fp_before") <(echo "$fp_after") || true
fi
[ "$(master_index)" = "$master_before" ] && ok "master unchanged ($(pod "$master_before")): no failover" || bad "master changed"
kubectl -n "$VAULT_NS" exec deploy/vault -- vault kv metadata delete "$VPATH" >/dev/null 2>&1 || true
summary
