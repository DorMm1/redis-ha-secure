#!/bin/sh
# =============================================================================
# vault/bootstrap.sh - one-time Vault setup for ONE redis-ha-secure release.
#
# Creates (idempotently) the least-privilege policies and Kubernetes-auth roles the
# chart's pods log in with. Everything after this is automatic: the build Job generates
# every password IN Vault, and keeps the client role bound to the catalog's
# ServiceAccounts (each workload can only read its own clients/<ns>/<sa> path).
#
# Requirements: the `vault` CLI, VAULT_ADDR + a token allowed to manage policies and
# auth roles (VAULT_TOKEN, or `vault login`), POSIX sh. Runs anywhere, also inside a
# Vault pod:  kubectl exec -i -n vault vault-0 -- sh -s -- --namespace redis --release redis < vault/bootstrap.sh
#
#   --namespace <ns>          release namespace                                  (required)
#   --release <name>          Helm release name                                  (required)
#   --fullname <name>         redis-ha fullname (default: <release>-redis-ha, or <release>
#                             when it already contains "redis-ha"; = fullnameOverride)
#   --kv-mount <mount>        KV v2 mount                       (default: secret = vault.kv.mount)
#   --kv-path <path>          base path (default: redis-ha-secure/<ns>/<release> = vault.kv.path)
#   --auth-mount <mount>      Kubernetes auth mount             (default: kubernetes = vault.auth.mount)
#   --audience <aud>          token audience of the chart's pods (default: vault = vault.auth.audience)
#   --role-prefix <prefix>    (default: redis-ha-secure-<ns>-<release> = vault.auth.rolePrefix)
#   --redis-sa <name>         ServiceAccount of the Redis pods (default: <fullname>)
#   --enable-kv               enable the KV v2 mount if missing
#   --catalog-path <path>     externalCatalog: let the build role READ <kv-mount>/<path>
#                             (identity-manager's Redis catalog, e.g. identity-manager/redis/catalog)
#   --configure-auth          enable + configure the Kubernetes auth mount for a Vault running
#                             IN this cluster (kubernetes_host = https://kubernetes.default.svc,
#                             Vault's own pod token as token reviewer). Skip it when your
#                             platform already configured Kubernetes auth (the usual case).
#   --dry-run                 print the policies and roles, change nothing
# =============================================================================
set -eu

NS="" RELEASE="" FULLNAME="" KV_MOUNT=secret KV_PATH="" AUTH_MOUNT=kubernetes AUDIENCE=vault
PREFIX="" REDIS_SA="" ENABLE_KV=false CONFIGURE_AUTH=false DRY=false CATALOG_PATH=""
while [ $# -gt 0 ]; do
  case "$1" in
  --namespace) NS=$2; shift ;;
  --release) RELEASE=$2; shift ;;
  --fullname) FULLNAME=$2; shift ;;
  --kv-mount) KV_MOUNT=$2; shift ;;
  --kv-path) KV_PATH=$2; shift ;;
  --auth-mount) AUTH_MOUNT=$2; shift ;;
  --audience) AUDIENCE=$2; shift ;;
  --role-prefix) PREFIX=$2; shift ;;
  --redis-sa) REDIS_SA=$2; shift ;;
  --enable-kv) ENABLE_KV=true ;;
  --catalog-path) CATALOG_PATH=$2; shift ;;
  --configure-auth) CONFIGURE_AUTH=true ;;
  --dry-run) DRY=true ;;
  -h|--help) sed -n '2,32p' "$0" 2>/dev/null || true; exit 0 ;;
  *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
[ -n "$NS" ] && [ -n "$RELEASE" ] || { echo "--namespace and --release are required" >&2; exit 2; }
if [ -z "$FULLNAME" ]; then
  case "$RELEASE" in *redis-ha*) FULLNAME=$RELEASE ;; *) FULLNAME="${RELEASE}-redis-ha" ;; esac
fi
FULLNAME=$(printf '%s' "$FULLNAME" | cut -c1-63 | sed 's/-*$//')
SHORT=$(printf '%s' "$FULLNAME" | cut -c1-52 | sed 's/-*$//') # redis-ha-secure.fullname
KV_PATH=${KV_PATH:-redis-ha-secure/$NS/$RELEASE}
KV_PATH=${KV_PATH%/}
PREFIX=${PREFIX:-redis-ha-secure-$NS-$RELEASE}
REDIS_SA=${REDIS_SA:-$FULLNAME}
D="$KV_MOUNT/data/$KV_PATH"

log() { printf '[bootstrap] %s\n' "$*"; }
run() { if [ "$DRY" = true ]; then printf '[dry-run] %s\n' "$*"; else "$@"; fi; }

if [ "$DRY" = false ]; then
  command -v vault >/dev/null 2>&1 || { echo "vault CLI not found" >&2; exit 1; }
  vault token lookup >/dev/null 2>&1 || { echo "no valid Vault token (set VAULT_TOKEN or vault login)" >&2; exit 1; }
fi

# ---------------------------------------------------------------- mounts
if [ "$ENABLE_KV" = true ]; then
  if [ "$DRY" = false ] && vault secrets list 2>/dev/null | awk '{print $1}' | grep -qx "$KV_MOUNT/"; then
    log "KV mount $KV_MOUNT/ exists"
  else
    run vault secrets enable -path="$KV_MOUNT" kv-v2
  fi
fi
if [ "$CONFIGURE_AUTH" = true ]; then
  if [ "$DRY" = false ] && vault auth list 2>/dev/null | awk '{print $1}' | grep -qx "$AUTH_MOUNT/"; then
    log "auth mount $AUTH_MOUNT/ exists"
  else
    run vault auth enable -path="$AUTH_MOUNT" kubernetes
  fi
  run vault write "auth/$AUTH_MOUNT/config" kubernetes_host="https://kubernetes.default.svc" >/dev/null
fi
if [ "$DRY" = true ]; then
  ACCESSOR="auth_kubernetes_XXXXXXXX"
else
  ACCESSOR=$(vault read -field=accessor "sys/auth/$AUTH_MOUNT") \
    || { echo "auth mount $AUTH_MOUNT/ not found (use --configure-auth or your platform's mount)" >&2; exit 1; }
fi
META="identity.entity.aliases.$ACCESSOR.metadata"

# ---------------------------------------------------------------- policies
policy() { # <name> ; HCL on stdin
  if [ "$DRY" = true ]; then printf '# ---- policy %s\n' "$1"; cat; return; fi
  vault policy write "$1" - >/dev/null
  log "policy $1"
}

# Build Job: generates/imports passwords, renders the ACL files, maintains the client role
# (restricted to exactly the clients policy: it can never grant anything else).
policy "$PREFIX-build" <<EOF
path "$D/*" {
  capabilities = ["create", "read", "update"]
}
# Dynamic namespaces (projects.*.dynamicNamespaces): delete the credentials of instances
# that are gone (the build Job only deletes paths under a dynamic prefix).
path "$KV_MOUNT/metadata/$KV_PATH/clients/*" {
  capabilities = ["list", "delete"]
}
$( [ -n "$CATALOG_PATH" ] && printf '# externalCatalog: identity-manager'"'"'s Redis catalog (read only)\npath "%s/data/%s" {\n  capabilities = ["read"]\n}\n' "$KV_MOUNT" "${CATALOG_PATH%/}" )
path "auth/$AUTH_MOUNT/role/$PREFIX-clients" {
  capabilities = ["create", "read", "update"]
  allowed_parameters = {
    "bound_service_account_names"      = []
    "bound_service_account_namespaces" = []
    "token_policies"                   = ["$PREFIX-clients"]
    "token_ttl"                        = []
    "token_max_ttl"                    = []
    "audience"                         = []
  }
}
EOF

# Redis pods (injected Vault Agent): ACL + include files, exporter password, DR restore storage.
policy "$PREFIX-redis" <<EOF
path "$D/acl" { capabilities = ["read"] }
path "$D/infra/exporter-user" { capabilities = ["read"] }
path "$D/dr-storage" { capabilities = ["read"] }
EOF

# Reload Job + drift / acl-apply CronJobs: ACL files, acl-admin, runtime-auth passwords.
policy "$PREFIX-ops" <<EOF
path "$D/acl" { capabilities = ["read"] }
path "$D/infra/acl-admin" { capabilities = ["read"] }
path "$D/infra/replica-user" { capabilities = ["read"] }
path "$D/infra/sentinel-user" { capabilities = ["read"] }
path "$D/infra/sentinel-peer" { capabilities = ["read"] }
EOF

policy "$PREFIX-backup" <<EOF
path "$D/infra/backup-user" { capabilities = ["read"] }
path "$D/dr-storage" { capabilities = ["read"] }
EOF

# Catalog workloads: templated, every ServiceAccount reads ONLY its own path.
policy "$PREFIX-clients" <<EOF
path "$D/clients/{{$META.service_account_namespace}}/{{$META.service_account_name}}" {
  capabilities = ["read"]
}
EOF

# ---------------------------------------------------------------- roles
role() { # <suffix> <serviceaccount>
  run vault write "auth/$AUTH_MOUNT/role/$PREFIX-$1" \
    bound_service_account_names="$2" bound_service_account_namespaces="$NS" \
    audience="$AUDIENCE" token_policies="$PREFIX-$1" token_ttl=1h token_max_ttl=24h >/dev/null
  [ "$DRY" = true ] || log "role $PREFIX-$1 -> $NS/$2"
}
# acl-sync CronJob = the build step (its acl-apply Jobs run as acl-ops).
role build "$SHORT-acl-build,$SHORT-acl-sync"
role redis "$REDIS_SA"
role ops "$SHORT-acl-ops"
role backup "$SHORT-dr-backup"
# $PREFIX-clients is created and kept in sync by the build Job (catalog ServiceAccounts).

log "done. KV base: $KV_MOUNT/$KV_PATH  role prefix: $PREFIX"
log "chart values: vault.kv.mount=$KV_MOUNT vault.auth.mount=$AUTH_MOUNT vault.auth.audience=$AUDIENCE"
