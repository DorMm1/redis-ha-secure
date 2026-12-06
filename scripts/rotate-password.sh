#!/usr/bin/env bash
# rotate-password.sh - dual-password rotation of a credential stored in Vault (KV v2).
# No ACL SETUSER by hand, no pod restarts, no deploy: the acl-sync CronJob (or the next
# deploy) rebuilds the ACL files from Vault and the reload step applies them everywhere.
#
#   start  <kv-path>   password-previous := password, password := new random value
#                      -> next acl-sync: BOTH accepted on every node
#                         (equivalent of `ACL SETUSER u >new` on every node)
#   ...the workload's Vault Agent re-renders the new password (restart it if it only
#      reads the password at start)...
#   finish <kv-path>   delete password-previous
#                      -> next acl-sync: old password rejected on every node
#
# <kv-path> = <vault.kv.mount>/<vault.kv.path>/clients/<ns>/<sa>   catalog user
#             <vault.kv.mount>/<vault.kv.path>/infra/<identity>    infra user (acl-admin,
#             replica-user, sentinel-user, sentinel-peer, exporter-user, backup-user, ...)
#   e.g. secret/redis-ha-secure/redis/redis/clients/orders/orders-api
# Infra users: the reload step also switches masterauth / Sentinel auth-pass at runtime,
# acl-admin falls back to password-previous, the exporter reloads its password file.
#
# Needs the `vault` CLI with VAULT_ADDR + a token allowed to patch that path, or
# VAULT_CMD (e.g. VAULT_CMD="kubectl -n vault exec -i deploy/vault -- vault").
# Secret values never appear on a command line: they travel as JSON on stdin.
set -euo pipefail
export MSYS_NO_PATHCONV=1
step=${1:?start|finish} path=${2:?kv path, e.g. secret/redis-ha-secure/<ns>/<release>/clients/<ns>/<sa>}
read -r -a VAULT <<<"${VAULT_CMD:-vault}"
json_str() { local v=$1; v=${v//\\/\\\\}; v=${v//\"/\\\"}; printf '"%s"' "$v"; }
case "$step" in
start)
  old=$("${VAULT[@]}" kv get -field=password "$path" | tr -d '\r') || { echo "cannot read $path" >&2; exit 1; }
  [ -n "$old" ] || { echo "no 'password' at $path" >&2; exit 1; }
  new=$(head -c 96 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 40)
  printf '{"password": %s, "password-previous": %s}' "$(json_str "$new")" "$(json_str "$old")" \
    | "${VAULT[@]}" kv patch "$path" - >/dev/null
  unset old new
  echo "rotated $path: 'password' is new, 'password-previous' holds the old value."
  echo "The acl-sync CronJob applies it (or: kubectl create job --from=cronjob/<release>-redis-ha-acl-sync now), then roll the clients."
  ;;
finish)
  # KV v2 patch is a JSON merge patch: null deletes the key.
  printf '{"password-previous": null}' | "${VAULT[@]}" kv patch "$path" - >/dev/null
  echo "removed 'password-previous' from $path. The next acl-sync revokes the old password on every node."
  ;;
*) echo "usage: $0 start|finish <kv-path>" >&2; exit 2 ;;
esac
