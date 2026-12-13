#!/bin/sh
# =============================================================================
# vault/bootstrap.sh - one-time Vault setup for ONE redis-ha-secure release.
#
# Creates (idempotently) the least-privilege policies and Kubernetes-auth roles the
# chart's pods log in with. Everything after this is automatic: the build Job generates
# every password IN Vault, and keeps the client role bound to the catalog's
# ServiceAccounts (each workload can only read its own clients/<ns>/<sa> path).
#
# Requirements: POSIX sh + kubectl allowed to `exec` into the Vault server pod. Every vault
# command runs INSIDE that pod (its vault CLI and VAULT_ADDR, nothing to install here), after
# `vault login` with the root token (or any token allowed to manage policies and auth roles):
#   VAULT_ROOT_TOKEN=<token> vault/bootstrap.sh --namespace redis --release redis
# Without VAULT_ROOT_TOKEN the token is prompted for (no echo); non-interactive, the pod's
# existing login is used. The login token file in the pod (~/.vault-token) is removed on exit.
# --local uses the local vault CLI instead (VAULT_ADDR + VAULT_TOKEN or `vault login`); it is
# also the mode when kubectl is missing and vault is not, e.g. when piped into a Vault pod:
#   kubectl exec -i -n vault vault-0 -- sh -s -- --namespace redis --release redis < vault/bootstrap.sh
#
#   --vault-namespace <ns>    namespace of the Vault server pod                  (default: vault)
#   --vault-pod <pod>         Vault server pod (default: vault-0; deploy/<name> works too)
#   --vault-container <name>  its Vault container                                (default: vault)
#   --local                   run the local vault CLI, not kubectl exec
#   --namespace <ns>          release namespace                                  (required)
#   --release <name>          Helm release name                                  (required)
#   --fullname <name>         redis-ha fullname (default: <release>-redis-ha, or <release>
#                             when it already contains "redis-ha"; = fullnameOverride)
#   --kv-mount <mount>        KV v2 mount                       (default: secret = vault.kv.mount)
#   --kv-path <path>          base path (default: <ns>_<release> = vault.kv.path)
#   --auth-mount <mount>      Kubernetes auth mount             (default: kubernetes = vault.auth.mount)
#   --audience <aud>          token audience of the chart's pods (default: vault = vault.auth.audience)
#   --role-prefix <prefix>    (default: redis-ha-secure-<ns>-<release> = vault.auth.rolePrefix)
#   --redis-sa <name>         ServiceAccount of the Redis pods (default: <fullname>)
#   --enable-kv               enable the KV v2 mount if missing (without it: an error;
#                             a production Vault has no secret/ mount, only dev mode creates it)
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
VAULT_NS=vault VAULT_POD=vault-0 VAULT_CONTAINER=vault MODE=""
while [ $# -gt 0 ]; do
  case "$1" in
  --vault-namespace) VAULT_NS=$2; shift ;;
  --vault-pod) VAULT_POD=$2; shift ;;
  --vault-container) VAULT_CONTAINER=$2; shift ;;
  --local) MODE=local ;;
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
  -h|--help) sed -n '2,43p' "$0" 2>/dev/null || true; exit 0 ;;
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
KV_PATH=${KV_PATH:-${NS}_${RELEASE}}
KV_PATH=${KV_PATH%/}
PREFIX=${PREFIX:-redis-ha-secure-$NS-$RELEASE}
REDIS_SA=${REDIS_SA:-$FULLNAME}
D="$KV_MOUNT/data/$KV_PATH"

log() { printf '[bootstrap] %s\n' "$*"; }
# dry-run lines go to stderr: callers redirect the command's own output to /dev/null
run() { if [ "$DRY" = true ]; then printf '[dry-run] %s\n' "$*" >&2; else "$@"; fi; }

if [ -z "$MODE" ]; then
  if ! command -v kubectl >/dev/null 2>&1 && command -v vault >/dev/null 2>&1; then MODE=local; else MODE=exec; fi
fi
if [ "$MODE" = local ]; then
  vault_exec() { vault "$@"; }
else
  # -i: `vault policy write <name> -` reads the policy from stdin
  vault_exec() { kubectl exec -i -n "$VAULT_NS" "$VAULT_POD" -c "$VAULT_CONTAINER" -- vault "$@"; }
fi

LOGGED_IN=false
cleanup() {
  [ -t 0 ] && stty echo 2>/dev/null
  [ "$LOGGED_IN" = true ] || return 0
  kubectl exec -n "$VAULT_NS" "$VAULT_POD" -c "$VAULT_CONTAINER" -- sh -c 'rm -f "$HOME/.vault-token"' >/dev/null 2>&1 \
    || echo "WARNING: remove ~/.vault-token in $VAULT_NS/$VAULT_POD (container $VAULT_CONTAINER) manually" >&2
}
trap cleanup EXIT
trap 'exit 130' INT TERM

if [ "$DRY" = false ]; then
  if [ "$MODE" = local ]; then
    command -v vault >/dev/null 2>&1 || { echo "vault CLI not found (drop --local to run it in the Vault pod)" >&2; exit 1; }
  else
    command -v kubectl >/dev/null 2>&1 || { echo "kubectl not found" >&2; exit 1; }
    vault_exec version >/dev/null 2>&1 \
      || { echo "cannot run vault in $VAULT_NS/$VAULT_POD (container $VAULT_CONTAINER): check --vault-namespace/--vault-pod/--vault-container and kubectl access" >&2; exit 1; }
    root_token=${VAULT_ROOT_TOKEN:-}
    if [ -z "$root_token" ] && [ -t 0 ]; then
      printf 'Vault root token: ' >&2
      stty -echo
      IFS= read -r root_token || true
      stty echo
      printf '\n' >&2
    fi
    if [ -n "$root_token" ]; then
      LOGGED_IN=true
      vault_exec login "$root_token" >/dev/null || { echo "vault login failed" >&2; exit 1; }
    fi
    unset root_token
  fi
  vault_exec token lookup >/dev/null 2>&1 || { echo "no valid Vault token (VAULT_ROOT_TOKEN, or VAULT_TOKEN / vault login with --local)" >&2; exit 1; }
fi

# ---------------------------------------------------------------- mounts
# The chart writes <mount>/data/<base>/...: a missing mount = HTTP 404 in the build Job.
if [ "$DRY" = true ]; then
  [ "$ENABLE_KV" = false ] || run vault_exec secrets enable -path="$KV_MOUNT" kv-v2
elif kv_opts=$(vault_exec read -field=options "sys/mounts/$KV_MOUNT" 2>&1); then
  case "$kv_opts" in
  *version:2*) log "KV v2 mount $KV_MOUNT/ exists" ;;
  *) echo "$KV_MOUNT/ is not a KV version 2 mount (options: $kv_opts): use another --kv-mount (= vault.kv.mount)" >&2; exit 1 ;;
  esac
else
  case "$kv_opts" in
  *"No secret engine mount"*)
    [ "$ENABLE_KV" = true ] || { echo "no secrets engine at $KV_MOUNT/: add --enable-kv, or --kv-mount <your KV v2 mount> (= vault.kv.mount)" >&2; exit 1; }
    vault_exec secrets enable -path="$KV_MOUNT" kv-v2 >/dev/null
    log "KV v2 mount $KV_MOUNT/ enabled" ;;
  *"not present"*) echo "$KV_MOUNT/ is a KV version 1 mount: use a KV v2 mount (--kv-mount = vault.kv.mount)" >&2; exit 1 ;;
  *) echo "cannot read sys/mounts/$KV_MOUNT: $kv_opts" >&2; exit 1 ;;
  esac
fi
if [ "$CONFIGURE_AUTH" = true ]; then
  if [ "$DRY" = false ] && vault_exec auth list 2>/dev/null | awk '{print $1}' | grep -qx "$AUTH_MOUNT/"; then
    log "auth mount $AUTH_MOUNT/ exists"
  else
    run vault_exec auth enable -path="$AUTH_MOUNT" kubernetes
  fi
  run vault_exec write "auth/$AUTH_MOUNT/config" kubernetes_host="https://kubernetes.default.svc" >/dev/null
fi
if [ "$DRY" = true ]; then
  ACCESSOR="auth_kubernetes_XXXXXXXX"
else
  ACCESSOR=$(vault_exec read -field=accessor "sys/auth/$AUTH_MOUNT") \
    || { echo "auth mount $AUTH_MOUNT/ not found (use --configure-auth or your platform's mount)" >&2; exit 1; }
fi
META="identity.entity.aliases.$ACCESSOR.metadata"

# ---------------------------------------------------------------- policies
policy() { # <name> ; HCL on stdin
  if [ "$DRY" = true ]; then printf '# ---- policy %s\n' "$1"; cat; return; fi
  vault_exec policy write "$1" - >/dev/null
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
  run vault_exec write "auth/$AUTH_MOUNT/role/$PREFIX-$1" \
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
