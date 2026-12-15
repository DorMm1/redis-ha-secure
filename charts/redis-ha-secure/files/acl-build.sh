#!/bin/bash
# =============================================================================
# acl-build.sh - pre-install / pre-upgrade hook (image: alpine/k8s: bash, curl, jq, kubectl)
#
# Vault (KV v2) is the ONLY credential store. This Job never creates a Kubernetes Secret.
#  1. Logs in to Vault (Kubernetes auth, projected ServiceAccount token).
#  2. Upgrade from chart 1.x: imports the passwords of the old Kubernetes Secrets into
#     Vault, only where Vault has none (nothing changes for running clients).
#  3. Ensures every infra identity has a password in <base>/infra/<identity>
#     (generated ONCE, existing values are never changed).
#  4. Ensures every catalog user has <base>/clients/<ns>/<sa> (password generated ONCE,
#     connection info kept current) and keeps the Vault client role bound to the
#     catalog's ServiceAccounts. Dynamic namespaces (projects.*.dynamicNamespaces): one
#     user per live <prefix>-<ID> namespace for SA <service>-<ID>; credentials of vanished
#     instances are deleted and the dynamic NetworkPolicy / Linkerd objects follow them.
#  5. Hashes the passwords (SHA-256) and renders users.acl / sentinel-users.acl (every
#     line starts with `reset`) plus the include files, and writes them to <base>/acl.
#     Vault Agent in every Redis pod renders them; the reload Job runs ACL LOAD.
#
# Never prints secret material. Plaintext only exists in Vault and in the memory-backed
# /work emptyDir of this pod.
# =============================================================================
set -euo pipefail
umask 077

: "${NAMESPACE:?}" "${RELEASE:?}" "${MASTER_GROUP:?}" "${FULLNAME:?}" "${REPLICAS:?}"
: "${SENTINEL_PORT:?}" "${HAPROXY_ENABLED:?}" "${HAPROXY_PORT:?}"
: "${VAULT_ADDR:?}" "${VAULT_AUTH_MOUNT:?}" "${VAULT_ROLE:?}" "${KV_MOUNT:?}" "${KV_BASE:?}"
: "${CLIENT_ROLE:?}" "${CLIENT_POLICY:?}" "${LEGACY_IMPORT:?}" "${NEED_DR:?}"
CATALOG=/catalog/catalog.tsv
LEGACY_CATALOG=/catalog/legacy-catalog.tsv
IDENTITIES=/catalog/identities.txt
LEGACY_KEYS=/catalog/legacy-keys.tsv
W=/work
mkdir -p "$W/infra"
export HOME=/tmp

log() { printf '%s [acl-build] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
die() { log "ERROR: $*"; exit 1; }

genpw() { local p; p=$(head -c 96 /dev/urandom | base64 | tr -dc 'A-Za-z0-9'); printf '%s' "${p:0:40}"; }
sha() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

# Quote a value for redis.conf / sentinel.conf (sdssplitargs double-quote rules).
conf_quote() { local v=$1; v=${v//\\/\\\\}; v=${v//\"/\\\"}; printf '"%s"' "$v"; }

# -----------------------------------------------------------------------------
# Vault HTTP API (curl). The token travels in a header file, never on the command line.
# -----------------------------------------------------------------------------
CURL_OPTS=(-sS --connect-timeout 10 --max-time 30 --retry 3 --retry-connrefused)
[ -n "${VAULT_CACERT:-}" ] && CURL_OPTS+=(--cacert "$VAULT_CACERT")
printf 'X-Vault-Request: true\n' >"$W/headers"
[ -n "${VAULT_NAMESPACE:-}" ] && printf 'X-Vault-Namespace: %s\n' "$VAULT_NAMESPACE" >>"$W/headers"

# vapi <method> <api-path> [json-body-file]: response body in $W/resp, HTTP code on stdout
vapi() {
  local args=("${CURL_OPTS[@]}" -o "$W/resp" -w '%{http_code}' -X "$1" -H "@$W/headers")
  [ -n "${3:-}" ] && args+=(-H 'Content-Type: application/json' --data-binary "@$3")
  local code
  code=$(curl "${args[@]}" "${VAULT_ADDR%/}/v1/$2") || code=000
  printf '%s' "${code:-000}"
}
verr() { jq -r '(.errors // []) | join("; ")' "$W/resp" 2>/dev/null | head -c 300; }

# acl-apply Jobs (acl-sync only). job_state <job>: Complete | Failed | "" (still running)
job_state() {
  kubectl get job -n "$NAMESPACE" "$1" -o jsonpath='{.status.conditions[*].type}' 2>/dev/null \
    | tr ' ' '\n' | grep -xE 'Complete|Failed' | head -n1
}
# wait_job <job>: 0 = Complete, 1 = Failed or timed out
wait_job() {
  local end=$(($(date +%s) + ${APPLY_WAIT_SECONDS:-900})) s
  while [ "$(date +%s)" -lt "$end" ]; do
    s=$(job_state "$1")
    [ "$s" = Complete ] && return 0
    [ "$s" = Failed ] && return 1
    sleep 3
  done
  return 1
}
# wait_applies: wait until no acl-apply Job is running (0), or time out (1)
wait_applies() {
  local end=$(($(date +%s) + ${APPLY_WAIT_SECONDS:-900})) running
  while :; do
    running=$(kubectl get jobs -n "$NAMESPACE" -l app.kubernetes.io/component=acl-apply \
      -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.conditions[*].type}{"\n"}{end}' 2>/dev/null \
      | awk -F'\t' '$1 != "" && $2 !~ /(Complete|Failed)/ {print $1}')
    [ -z "$running" ] && return 0
    [ "$(date +%s)" -lt "$end" ] || return 1
    log "waiting for running acl-apply Job(s): $(echo "$running" | tr '\n' ' ')"
    sleep 3
  done
}

vault_login() {
  local jwt=/var/run/secrets/vault.hashicorp.com/serviceaccount/token code
  [ -s "$jwt" ] || die "no projected ServiceAccount token at $jwt"
  jq -n --arg role "$VAULT_ROLE" --rawfile jwt "$jwt" '{role: $role, jwt: ($jwt | rtrimstr("\n"))}' >"$W/login.json"
  code=$(vapi POST "auth/${VAULT_AUTH_MOUNT}/login" "$W/login.json")
  rm -f "$W/login.json"
  [ "$code" = 200 ] || die "Vault login (auth/${VAULT_AUTH_MOUNT}, role ${VAULT_ROLE}) failed: HTTP ${code} $(verr). Was vault/bootstrap.sh run for this release?"
  printf 'X-Vault-Token: %s\n' "$(jq -r .auth.client_token "$W/resp")" >>"$W/headers"
  rm -f "$W/resp"
}

# kv_get <rel>: 0 = found (data object in $W/kv.json), 1 = absent. Any other error ABORTS:
# a transient error must never look like "missing", which would regenerate a live password.
kv_get() {
  local code
  code=$(vapi GET "${KV_MOUNT}/data/${KV_BASE}/$1")
  case "$code" in
  200)
    jq -r '.data.metadata.version // 0' "$W/resp" >"$W/kv.version"
    if jq -e '.data.data != null' "$W/resp" >/dev/null; then jq '.data.data' "$W/resp" >"$W/kv.json"; rm -f "$W/resp"; return 0; fi
    echo '{}' >"$W/kv.json"; rm -f "$W/resp"; return 1 ;; # deleted version
  404) echo '{}' >"$W/kv.json"; echo 0 >"$W/kv.version"; rm -f "$W/resp"; return 1 ;;
  *) die "Vault read ${KV_MOUNT}/${KV_BASE}/$1 failed: HTTP ${code} $(verr)" ;;
  esac
}
kv_val() { jq -r --arg k "$1" '.[$k] // empty' "$W/kv.json"; }

# kv_put <rel> <data-json-file> [cas]: cas=0 -> create only (fails if someone else created it).
kv_put() {
  local code
  if [ -n "${3:-}" ]; then
    jq --argjson cas "$3" '{data: ., options: {cas: $cas}}' "$2" >"$W/put.json"
  else
    jq '{data: .}' "$2" >"$W/put.json"
  fi
  code=$(vapi POST "${KV_MOUNT}/data/${KV_BASE}/$1" "$W/put.json")
  rm -f "$W/put.json" "$W/resp"
  if [ "$code" = 400 ] && [ -n "${3:-}" ] && [ "${KV_CAS_SOFT:-}" = 1 ]; then return 2; fi
  [ "$code" != 404 ] || die "Vault write ${KV_MOUNT}/${KV_BASE}/$1 failed: HTTP 404 - no KV v2 mount ${KV_MOUNT}/ (vault.kv.mount; vault/bootstrap.sh --enable-kv creates it)"
  [ "$code" = 200 ] || [ "$code" = 204 ] || die "Vault write ${KV_MOUNT}/${KV_BASE}/$1 failed: HTTP ${code}"
}

# kv_sync <rel> <data-json-file>: write only when the content differs (no version churn).
kv_sync() {
  if kv_get "$1" && [ "$(jq -S . "$W/kv.json")" = "$(jq -S . "$2")" ]; then return 1; fi
  kv_put "$1" "$2"
  return 0
}

# -----------------------------------------------------------------------------
# Legacy (chart 1.x) Kubernetes Secrets: read-only, for the one-time import.
# load_secret <ns> <name>: 0 = exists (JSON in $W/sec.json), 1 = NotFound/Forbidden.
# -----------------------------------------------------------------------------
load_secret() {
  rm -f "$W/sec.json"
  [ "$LEGACY_IMPORT" = "true" ] || { echo '{}' >"$W/sec.json"; return 1; }
  [ -n "$2" ] && [ "$2" != "-" ] || { echo '{}' >"$W/sec.json"; return 1; }
  if kubectl get secret "$2" -n "$1" -o json >"$W/sec.json" 2>"$W/err"; then return 0; fi
  echo '{}' >"$W/sec.json"
  if grep -qE 'NotFound|Forbidden' "$W/err"; then return 1; fi
  die "cannot read legacy Secret $1/$2: $(head -c 300 "$W/err")"
}
sec_key() { jq -r --arg k "$1" '.data[$k] // empty' "$W/sec.json" | base64 -d; }

log "vault=${VAULT_ADDR} kv=${KV_MOUNT}/${KV_BASE} role=${VAULT_ROLE} namespace=${NAMESPACE}"
vault_login

# The catalog this build renders from. A deploy records it in <base>/acl. acl-sync
# (APPLY_CRONJOB set) runs only when its catalog IS the deployed one (checked here,
# before any write) and writes the ACL revision with check-and-set on the version it
# read: a sync that started before/while a deploy (old catalog ConfigMap) never undoes it.
cat_sha=$(sha256sum <"$CATALOG" | cut -d' ' -f1)
if [ -n "${APPLY_CRONJOB:-}" ]; then
  kv_get acl || die "no ACL revision in Vault yet: deploy the chart first"
  if [ "$(kv_val catalog-sha)" != "$cat_sha" ]; then
    log "the catalog differs from the last deploy's (a deploy is running or pending): nothing done, the deploy applies it"
    exit 0
  fi
  cp "$W/kv.version" "$W/acl.version"
fi

LEGACY=false
if load_secret "$NAMESPACE" "${LEGACY_INFRA_SECRET:-}"; then
  LEGACY=true
  cp "$W/sec.json" "$W/legacy-infra.json"
  log "legacy (chart 1.x) infra Secret ${LEGACY_INFRA_SECRET} found: importing missing passwords into Vault, legacy compatibility users enabled"
fi
TRANSITION=${TRANSITION:-false}
if [ "$TRANSITION" = true ]; then
  [ "$LEGACY" = true ] || die "values-vault-migration.yaml is only for step 1 of the upgrade from 1.x, but the 1.x infra Secret ${LEGACY_INFRA_SECRET} does not exist. Remove the file."
  log "upgrade from 1.x, step 1: \`default\` keeps its 1.x password until step 2 (deploy without values-vault-migration.yaml)"
elif [ "$LEGACY" = true ]; then
  # Pods still on the 1.x template run Sentinel with protected-mode yes: a direct switch to
  # the password-less default would break their probes and the rollout. Refuse early.
  for i in $(seq 0 $((REPLICAS - 1))); do
    c=$(kubectl get pod -n "$NAMESPACE" "${FULLNAME}-server-${i}" -o jsonpath='{.spec.containers[*].name}' 2>/dev/null) || continue
    case " $c " in
    *" vault-agent "*) ;;
    *) die "pod ${FULLNAME}-server-${i} runs the chart 1.x template. Upgrade in two steps: first WITH values-vault-migration.yaml, then without it (README 'Upgrading from 1.x'). Nothing was changed." ;;
    esac
  done
fi
# legacy_hash <key>: "#<sha> [#<sha previous>]" of a key of the 1.x infra Secret
legacy_hash() {
  local cur prev
  cp "$W/legacy-infra.json" "$W/sec.json"
  cur=$(sec_key "$1"); prev=$(sec_key "$1-previous")
  [ -n "$cur" ] || die "1.x infra Secret ${LEGACY_INFRA_SECRET} has no key $1"
  printf '#%s' "$(sha "$cur")"
  [ -z "$prev" ] || printf ' #%s' "$(sha "$prev")"
  rm -f "$W/sec.json"
}

# -----------------------------------------------------------------------------
# 1. Infra identities: <base>/infra/<identity> {password, password-previous?}
# -----------------------------------------------------------------------------
while read -r id; do
  [ -n "$id" ] || continue
  if ! kv_get "infra/$id" || [ -z "$(kv_val password)" ]; then
    src=generated
    old_key=$(awk -F'\t' -v id="$id" '$1 == id {print $2}' "$LEGACY_KEYS")
    cur="" prev=""
    if [ "$LEGACY" = true ] && [ -n "$old_key" ]; then
      cp "$W/legacy-infra.json" "$W/sec.json"
      cur=$(sec_key "$old_key"); prev=$(sec_key "${old_key}-previous")
      [ -n "$cur" ] && src="imported from Secret ${LEGACY_INFRA_SECRET}"
    fi
    [ -n "$cur" ] || cur=$(genpw)
    jq -n --arg p "$cur" --arg pp "$prev" '{password: $p} + (if $pp != "" then {"password-previous": $pp} else {} end)' >"$W/new.json"
    kv_put "infra/$id" "$W/new.json" 0
    rm -f "$W/new.json"
    log "infra identity ${id}: ${src} (Vault infra/${id})"
    kv_get "infra/$id" || die "infra/$id vanished"
  fi
  kv_val password >"$W/infra/$id"
  kv_val password-previous >"$W/infra/$id.previous"
  [ -s "$W/infra/$id" ] || die "infra/$id has an empty password"
done <"$IDENTITIES"
rm -f "$W/kv.json"

# "#<sha(current)> [#<sha(previous)>]" of an identity, "nopass" for "-"
infra_hashes() {
  [ "$1" != "-" ] || { printf 'nopass'; return; }
  [ -s "$W/infra/$1" ] || die "no password loaded for identity $1"
  local h="#$(sha "$(cat "$W/infra/$1")")"
  if [ -s "$W/infra/$1.previous" ]; then h="$h #$(sha "$(cat "$W/infra/$1.previous")")"; fi
  printf '%s' "$h"
}

# -----------------------------------------------------------------------------
# 2. Operator-provided secrets (dr-storage): import or require.
# -----------------------------------------------------------------------------
import_whole_secret() { # <rel> <secret> : copy every key of a legacy Secret
  if ! kv_get "$1" && load_secret "$NAMESPACE" "$2"; then
    jq '.data | map_values(@base64d)' "$W/sec.json" >"$W/new.json"
    kv_put "$1" "$W/new.json" 0
    rm -f "$W/new.json" "$W/sec.json"
    log "imported legacy Secret $2 into Vault $1"
  fi
}
if [ "$NEED_DR" = "true" ]; then
  import_whole_secret dr-storage "${LEGACY_DR_SECRET:-}"
  kv_get dr-storage && jq -e 'keys | any(startswith("RCLONE_CONFIG_"))' "$W/kv.json" >/dev/null \
    || die "dr.* is enabled but Vault ${KV_MOUNT}/${KV_BASE}/dr-storage has no RCLONE_CONFIG_* keys. Write them once: vault kv put ${KV_MOUNT}/${KV_BASE}/dr-storage RCLONE_CONFIG_S3_TYPE=s3 ..."
fi
rm -f "$W/kv.json"

# -----------------------------------------------------------------------------
# 3. Catalog -> ACL bodies, client credentials
# -----------------------------------------------------------------------------
: >"$W/redis.body"
: >"$W/sentinel.body"
sentinel_addrs=""
for i in $(seq 0 $((REPLICAS - 1))); do
  sentinel_addrs="${sentinel_addrs:+$sentinel_addrs,}${FULLNAME}-announce-${i}.${NAMESPACE}.svc:${SENTINEL_PORT}"
done
cat "$CATALOG" >"$W/catalog.tsv"
if [ "$LEGACY" = true ]; then cat "$LEGACY_CATALOG" >>"$W/catalog.tsv"; fi

# -----------------------------------------------------------------------------
# 3-. External catalog (externalCatalog: identity-manager publishes it to Vault).
#     {"version": 1, "static": [{namespace, serviceAccount, rules}],
#      "dynamic": [{prefix, service, rules}]}  ->  app / dyn lines like the chart renders,
#     plus this cluster's acl.appUserExtraRules and Sentinel discovery rules.
#     Missing or invalid -> abort: an empty catalog would remove every user.
# -----------------------------------------------------------------------------
: >"$W/ext-clients"
if [ -n "${EXTERNAL_CATALOG_PATH:-}" ]; then
  code=$(vapi GET "${KV_MOUNT}/data/${EXTERNAL_CATALOG_PATH}")
  [ "$code" = 200 ] || die "external catalog ${KV_MOUNT}/${EXTERNAL_CATALOG_PATH}: HTTP ${code} $(verr) (published by identity-manager's redis-catalog Job; build role needs read: vault/bootstrap.sh --catalog-path)"
  jq -r '.data.data.catalog // empty' "$W/resp" >"$W/ext.json"
  rm -f "$W/resp"
  jq -e '.version == 1 and (.static | type == "array") and (.dynamic | type == "array")' "$W/ext.json" >/dev/null 2>&1 \
    || die "external catalog ${EXTERNAL_CATALOG_PATH}: not a version 1 catalog"
  # Every rule string is the model "resetkeys ... -@all ...": no password, all-keys/channels
  # or all-commands tokens may ever come from outside this cluster.
  bad_rule=$(set -f; jq -r '[.static[], .dynamic[]] | map(.rules) | .[]' "$W/ext.json" | while read -r rules; do
    case "$rules" in "resetkeys "*" -@all "*) ;; *) echo "not resetkeys ... -@all: ${rules:0:80}"; continue ;; esac
    for tok in $rules; do
      case "$tok" in
      on | off | nopass | resetpass | reset | allkeys | allchannels | allcommands | +@all | '~*' | '&*' | '%R~*' | '%W~*' | '%RW~*' | '<'* | '>'* | '#'* | '!'*)
        echo "forbidden token '${tok}'" ;;
      esac
    done
  done | head -n1)
  [ -z "$bad_rule" ] || die "external catalog ${EXTERNAL_CATALOG_PATH}: ${bad_rule}"
  bad_name=$(jq -r '(.static[] | "\(.namespace) \(.serviceAccount)"), (.dynamic[] | "\(.prefix) \(.service)")' "$W/ext.json" \
    | grep -vE '^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])? [a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$' | head -n1 || true)
  [ -z "$bad_name" ] || die "external catalog ${EXTERNAL_CATALOG_PATH}: invalid namespace/prefix or ServiceAccount '${bad_name}'"
  jq -r --arg up "$USERNAME_PREFIX" --arg ex "${APP_EXTRA_RULES:-}" --arg sr "${SENTINEL_CLIENT_RULES:--}" '
    def r: .rules + (if $ex != "" then " " + $ex else "" end);
    (.static[] | ["app", "\($up).\(.namespace).\(.serviceAccount)", .namespace, .serviceAccount,
                  "redis-acl-\(.serviceAccount)", "-", "password", r, $sr] | join("\t")),
    (.dynamic[] | ["dyn", .prefix, .service, $up, r, $sr] | join("\t"))' "$W/ext.json" >>"$W/catalog.tsv"
  jq -r '.static[] | "\(.namespace)\t\(.serviceAccount)"' "$W/ext.json" >"$W/ext-clients"
  log "external catalog ${EXTERNAL_CATALOG_PATH}: $(jq '.static | length' "$W/ext.json") static users, $(jq '.dynamic | length' "$W/ext.json") dynamic templates"
  rm -f "$W/ext.json"
fi

# -----------------------------------------------------------------------------
# 3a. Dynamic namespaces (projects.*.dynamicNamespaces). A "dyn" line is a template:
#     dyn <prefix> <service> <usernamePrefix> <redisRules> <sentinelRules>
#     Every ACTIVE namespace <prefix>-<ID> becomes one user for ServiceAccount
#     <service>-<ID> (the same <ID>), exactly like a static catalog user. Terminating
#     namespaces are left out, so running this after a delete revokes the instance.
# -----------------------------------------------------------------------------
: >"$W/dyn-instances" # <ns> TAB <sa> of every live dynamic user
awk -F'\t' '$1 == "dyn" {print $2}' "$W/catalog.tsv" | sort -u >"$W/dyn-prefixes"
if [ -s "$W/dyn-prefixes" ]; then
  kubectl get namespaces -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.phase}{"\n"}{end}' >"$W/namespaces" 2>"$W/err" \
    || die "cannot list namespaces (needed for projects.*.dynamicNamespaces): $(head -c 300 "$W/err")"
  awk -F'\t' '$1 == "app" {print $3 "/" $4}' "$W/catalog.tsv" >"$W/static-users"
  grep -v $'^dyn\t' "$W/catalog.tsv" >"$W/expanded.tsv" || true
  while IFS=$'\t' read -r kind prefix svc uprefix rrules srules; do
    [ "$kind" = dyn ] || continue
    while IFS=$'\t' read -r ns phase; do
      [ "$phase" = Active ] || continue
      case "$ns" in "${prefix}-"?*) ;; *) continue ;; esac
      id=${ns#"${prefix}-"}
      sa="${svc}-${id}"
      if grep -qxF "${ns}/${sa}" "$W/static-users"; then continue; fi # declared statically too
      printf 'app\t%s.%s.%s\t%s\t%s\t-\t-\tpassword\t%s\t%s\n' "$uprefix" "$ns" "$sa" "$ns" "$sa" "$rrules" "$srules" >>"$W/expanded.tsv"
      printf '%s\t%s\n' "$ns" "$sa" >>"$W/dyn-instances"
    done <"$W/namespaces"
  done <"$W/catalog.tsv"
  mv "$W/expanded.tsv" "$W/catalog.tsv"
  log "dynamic namespaces ($(tr '\n' ' ' <"$W/dyn-prefixes" | sed 's/ $//')): $(grep -c . "$W/dyn-instances" || true) live instance user(s)"
  rm -f "$W/namespaces" "$W/static-users" "$W/err"
fi
# External-catalog static users get their network access the same way as dynamic instances
# (Helm cannot render them: they are only known at runtime).
cat "$W/ext-clients" >>"$W/dyn-instances"

napps=0
: >"$W/client-sas"
: >"$W/client-nss"
: >"$W/client-pairs"
while IFS=$'\t' read -r kind f1 f2 f3 f4 f5 f6 f7 f8; do
  [ -n "${kind:-}" ] || continue
  case "$kind" in
  infra)
    target=$f1 user=$f2 id=$f3 rules=$f4
    if [ "$id" = "-" ] && [ "$TRANSITION" = true ]; then
      # Step 1 of the upgrade from 1.x: the subchart still authenticates with the 1.x
      # password (Redis default + haproxy-user: default-password, Sentinel default:
      # sentinel-default-password), exactly as in 1.x.
      k=$LEGACY_KEY_DEFAULT
      if [ "$target" = sentinel ] && [ "$user" = default ]; then k=$LEGACY_KEY_SENTINEL_DEFAULT; fi
      line="user ${user} reset on $(legacy_hash "$k") ${rules}"
    else
      line="user ${user} reset on $(infra_hashes "$id") ${rules}"
    fi
    if [ "$target" = redis ]; then echo "$line" >>"$W/redis.body"; else echo "$line" >>"$W/sentinel.body"; fi
    ;;
  fixed)
    # acl.devUser (DEV ONLY): the hash is rendered from the values, no Vault involved.
    target=$f1 user=$f2 hash=$f3 rules=$f4
    [ "$target" = redis ] || die "fixed user ${user}: only target redis is supported"
    echo "user ${user} reset on ${hash} ${rules}" >>"$W/redis.body"
    log "fixed user ${user} (acl.devUser, DEV ONLY) added"
    ;;
  app)
    user=$f1 ns=$f2 sa=$f3 cred=$f4 pwsec=$f5 pwkey=$f6 rrules=$f7 srules=$f8
    rel="clients/${ns}/${sa}"
    kv_get "$rel" || true
    cp "$W/kv.json" "$W/client.json"
    cur=$(kv_val password)
    prev=$(kv_val password-previous)
    if [ -z "$cur" ]; then
      src=generated
      # Upgrade from 1.x: the password the workload already uses.
      if [ "$pwsec" != "-" ] && load_secret "$ns" "$pwsec"; then
        cur=$(sec_key "$pwkey"); prev=$(sec_key "${pwkey}-previous"); src="imported from Secret ${ns}/${pwsec}"
      elif load_secret "$ns" "$cred"; then
        cur=$(sec_key password); prev=$(sec_key password-previous); src="imported from Secret ${ns}/${cred}"
      fi
      [ -n "$cur" ] || { cur=$(genpw); src=generated; }
      log "user ${user}: password ${src} (Vault ${rel})"
    fi
    # Desired document: keep any extra keys the owner added, refresh connection info.
    jq --arg u "$user" --arg p "$cur" --arg pp "$prev" --arg hap "$HAPROXY_ENABLED" \
      --arg host "${FULLNAME}-haproxy.${NAMESPACE}.svc" --arg port "$HAPROXY_PORT" \
      --arg mg "$MASTER_GROUP" --arg sa "$sentinel_addrs" '
        del(."redis-address", .host, .port, ."sentinel-master-name", ."sentinel-addresses", ."password-previous")
        + {username: $u, password: $p}
        + (if $pp != "" then {"password-previous": $pp} else {} end)
        + (if $hap == "true"
           then {host: $host, port: $port, "redis-address": ($host + ":" + $port)}
           else {"sentinel-master-name": $mg, "sentinel-addresses": $sa} end)' "$W/client.json" >"$W/desired.json"
    if kv_sync "$rel" "$W/desired.json"; then log "user ${user}: Vault ${rel} updated"; fi
    rm -f "$W/client.json" "$W/desired.json" "$W/kv.json"
    h="#$(sha "$cur")"
    [ -n "$prev" ] && h="$h #$(sha "$prev")"
    unset cur prev
    echo "user ${user} reset on ${h} ${rrules}" >>"$W/redis.body"
    if [ "$srules" != "-" ]; then
      echo "user ${user} reset on ${h} ${srules}" >>"$W/sentinel.body"
    fi
    echo "$sa" >>"$W/client-sas"
    echo "$ns" >>"$W/client-nss"
    echo "${ns}/${sa}" >>"$W/client-pairs"
    napps=$((napps + 1))
    ;;
  *) die "unknown catalog line type '$kind'" ;;
  esac
done <"$W/catalog.tsv"

# -----------------------------------------------------------------------------
# 4. Vault client role: catalog ServiceAccounts may log in; the templated policy
#    (bootstrap.sh) limits each one to its OWN clients/<ns>/<sa> path.
#    token_policies is sent as a STRING: Vault < 1.21 matches a JSON list against the
#    policy's allowed_parameters as one value and denies it (403).
# -----------------------------------------------------------------------------
if [ "$napps" -gt 0 ]; then
  jq -n --rawfile sas "$W/client-sas" --rawfile nss "$W/client-nss" --arg pol "$CLIENT_POLICY" --arg aud "${CLIENT_AUDIENCE:-}" '
    {bound_service_account_names: ($sas | split("\n") | map(select(. != "")) | unique),
     bound_service_account_namespaces: ($nss | split("\n") | map(select(. != "")) | unique),
     token_policies: $pol, token_ttl: "1h", token_max_ttl: "24h"}
    + (if $aud != "" then {audience: $aud} else {} end)' >"$W/role.json"
  code=$(vapi GET "auth/${VAULT_AUTH_MOUNT}/role/${CLIENT_ROLE}")
  same=false
  if [ "$code" = 200 ]; then
    cur_role=$(jq -S '.data | {bound_service_account_names, bound_service_account_namespaces, token_policies} | map_values(sort)' "$W/resp")
    want_role=$(jq -S '{bound_service_account_names, bound_service_account_namespaces, token_policies: [.token_policies]} | map_values(sort)' "$W/role.json")
    [ "$cur_role" = "$want_role" ] && same=true
  fi
  if [ "$same" = false ]; then
    code=$(vapi POST "auth/${VAULT_AUTH_MOUNT}/role/${CLIENT_ROLE}" "$W/role.json")
    [ "$code" = 200 ] || [ "$code" = 204 ] || die "cannot update Vault role auth/${VAULT_AUTH_MOUNT}/role/${CLIENT_ROLE}: HTTP ${code} $(verr)"
    log "Vault client role ${CLIENT_ROLE} bound to ${napps} catalog ServiceAccount(s)"
  fi
  rm -f "$W/role.json" "$W/resp"
fi

# -----------------------------------------------------------------------------
# 4b. Dynamic instances that are gone: delete their Vault credentials (all versions).
#     Only paths under a dynamic prefix that no current user owns; static paths are
#     never touched. Needs list/delete on <mount>/metadata/<base>/clients (bootstrap.sh).
# -----------------------------------------------------------------------------
if [ -s "$W/dyn-prefixes" ]; then
  code=$(vapi LIST "${KV_MOUNT}/metadata/${KV_BASE}/clients")
  case "$code" in
  200) jq -r '.data.keys[]' "$W/resp" | sed 's:/$::' >"$W/vault-nss" ;;
  404) : >"$W/vault-nss" ;;
  *) log "WARNING: cannot list ${KV_BASE}/clients (HTTP ${code}): stale dynamic credentials are not pruned. Re-run vault/bootstrap.sh"; : >"$W/vault-nss" ;;
  esac
  while read -r vns; do
    owned=false
    while read -r p; do case "$vns" in "${p}-"?*) owned=true ;; esac; done <"$W/dyn-prefixes"
    [ "$owned" = true ] || continue
    [ "$(vapi LIST "${KV_MOUNT}/metadata/${KV_BASE}/clients/${vns}")" = 200 ] || continue
    jq -r '.data.keys[]' "$W/resp" >"$W/vault-sas"
    while read -r vsa; do
      case "$vsa" in */ | "") continue ;; esac
      grep -qxF "${vns}/${vsa}" "$W/client-pairs" && continue
      code=$(vapi DELETE "${KV_MOUNT}/metadata/${KV_BASE}/clients/${vns}/${vsa}")
      if [ "$code" = 204 ] || [ "$code" = 200 ]; then
        log "dynamic instance gone: deleted Vault clients/${vns}/${vsa}"
      else
        log "WARNING: cannot delete Vault clients/${vns}/${vsa}: HTTP ${code} $(verr)"
      fi
    done <"$W/vault-sas"
  done <"$W/vault-nss"
  rm -f "$W/vault-nss" "$W/vault-sas" "$W/resp"
fi

# -----------------------------------------------------------------------------
# 4c. Network access of the live dynamic instances (NetworkPolicy + Linkerd), the
#     dynamic twin of the Helm-managed static client policies. Deleted when none is live.
# -----------------------------------------------------------------------------
ACCESS=/catalog/dynamic-access.json
if [ -s "$ACCESS" ] && jq -e '.networkPolicy != null or .meshTLSAuthentication != null' "$ACCESS" >/dev/null; then
  if [ -s "$W/dyn-instances" ]; then
    owner=$(jq -r .owner "$ACCESS")
    uid=$(kubectl get configmap -n "$NAMESPACE" "$owner" -o jsonpath='{.metadata.uid}' 2>/dev/null) || uid=""
    jq --rawfile inst "$W/dyn-instances" --arg uid "$uid" --arg owner "$owner" '
      ($inst | split("\n") | map(select(. != "") | split("\t"))) as $i
      | [ (.networkPolicy | select(. != null)
           | .spec.ingress[0].from = ($i | map(.[0]) | unique
               | map({namespaceSelector: {matchLabels: {"kubernetes.io/metadata.name": .}}}))),
          (.meshTLSAuthentication | select(. != null)
           | .spec.identityRefs = ($i | map({kind: "ServiceAccount", name: .[1], namespace: .[0]}))) ]
        + .authorizationPolicies
      | map(if $uid != "" then .metadata.ownerReferences = [{apiVersion: "v1", kind: "ConfigMap", name: $owner, uid: $uid}] else . end)
      | {apiVersion: "v1", kind: "List", items: .}' "$ACCESS" >"$W/access.json"
    kubectl apply --server-side --force-conflicts --field-manager=redis-ha-secure-acl-build -f "$W/access.json" >"$W/err" 2>&1 \
      || die "cannot apply the dynamic client access objects: $(head -c 400 "$W/err")"
    log "dynamic client access: $(jq '.items | length' "$W/access.json") object(s) applied for $(grep -c . "$W/dyn-instances") instance(s)"
  else
    jq -r '[.networkPolicy, .meshTLSAuthentication] + .authorizationPolicies | .[] | select(. != null)
           | "\(.kind) \(.metadata.name)"' "$ACCESS" >"$W/access.list"
    while read -r kind name; do
      kubectl delete -n "$NAMESPACE" "$kind" "$name" --ignore-not-found >/dev/null 2>"$W/err" \
        || log "WARNING: cannot delete ${kind}/${name}: $(head -c 200 "$W/err")"
    done <"$W/access.list"
  fi
  rm -f "$W/access.json" "$W/access.list" "$W/err"
fi

# -----------------------------------------------------------------------------
# 5. Include files (replication + Sentinel credentials)
# -----------------------------------------------------------------------------
{
  echo "masteruser replica-user"
  echo "masterauth $(conf_quote "$(cat "$W/infra/replica-user")")"
} >"$W/redis-infra.conf"
{
  echo "sentinel auth-user ${MASTER_GROUP} sentinel-user"
  echo "sentinel auth-pass ${MASTER_GROUP} $(conf_quote "$(cat "$W/infra/sentinel-user")")"
  echo "sentinel sentinel-user sentinel-peer"
  echo "sentinel sentinel-pass $(conf_quote "$(cat "$W/infra/sentinel-peer")")"
} >"$W/sentinel-infra.conf"

# Guard rails (redis/redis#11063): `default` is never a privileged identity, so Sentinel
# and replication MUST authenticate with the dedicated users.
grep -q '^sentinel auth-user ' "$W/sentinel-infra.conf" || die "sentinel auth-user missing"
grep -q '^masteruser replica-user' "$W/redis-infra.conf" || die "masteruser missing"
for u in default acl-admin exporter-user replica-user sentinel-user; do
  grep -q "^user ${u} " "$W/redis.body" || die "users.acl lacks required user ${u}"
done
for u in default acl-admin sentinel-peer; do
  grep -q "^user ${u} " "$W/sentinel.body" || die "sentinel-users.acl lacks required user ${u}"
done
for f in redis.body sentinel.body; do
  [ "$TRANSITION" = true ] || grep -E '^user default ' "$W/$f" | grep -q ' nopass ' || die "$f: default must be nopass"
  if grep -E '^user default ' "$W/$f" | grep -qE '(~\*|allkeys|&\*|allchannels|\+@all)'; then die "$f: the password-less default must not get keys, channels or +@all"; fi
done
dups=$(cut -d' ' -f2 "$W/redis.body" | sort | uniq -d)
[ -z "$dups" ] || die "duplicate ACL users: ${dups}"

# -----------------------------------------------------------------------------
# 6. Revision markers + <base>/acl
#    The marker is a disabled user whose only "password hash" is the SHA-256 of the
#    file body + include file. It lets the reload / drift Jobs prove which revision
#    every node has loaded (ACL LIST) and which revision Vault Agent has rendered.
# -----------------------------------------------------------------------------
rev_r=$(cat "$W/redis.body" "$W/redis-infra.conf" | sha256sum | cut -d' ' -f1)
rev_s=$(cat "$W/sentinel.body" "$W/sentinel-infra.conf" | sha256sum | cut -d' ' -f1)
{ echo "user acl-revision reset off resetkeys resetchannels -@all #${rev_r}"; cat "$W/redis.body"; } >"$W/users.acl"
{ echo "user acl-revision reset off resetkeys resetchannels -@all #${rev_s}"; cat "$W/sentinel.body"; } >"$W/sentinel-users.acl"
jq -n --rawfile u "$W/users.acl" --rawfile s "$W/sentinel-users.acl" \
  --rawfile ri "$W/redis-infra.conf" --rawfile si "$W/sentinel-infra.conf" \
  --arg rr "$rev_r" --arg rs "$rev_s" --arg legacy "$LEGACY" --arg cs "$cat_sha" '
  {"users.acl": $u, "sentinel-users.acl": $s, "redis-infra.conf": $ri, "sentinel-infra.conf": $si,
   "revision-redis": $rr, "revision-sentinel": $rs, "legacy-compat": $legacy, "catalog-sha": $cs}' >"$W/acl.json"
if [ -n "${APPLY_CRONJOB:-}" ]; then
  # acl-sync: compare with (and CAS on) the revision read at the start. Never change the
  # revision while an acl-apply Job runs: it waits for the revision IT rendered.
  wait_applies || die "an acl-apply Job is still running after ${APPLY_WAIT_SECONDS:-900}s"
  kv_get acl || die "Vault acl vanished"
  if [ "$(jq -S . "$W/kv.json")" = "$(jq -S . "$W/acl.json")" ]; then
    changed=unchanged
  else
    rc=0; KV_CAS_SOFT=1 kv_put acl "$W/acl.json" "$(cat "$W/acl.version")" || rc=$?
    if [ "$rc" = 2 ]; then
      # Another acl-sync (e.g. a second dynamic namespace) or a deploy won: rebuild on top.
      attempt=${SYNC_ATTEMPT:-1}
      [ "$attempt" -lt 10 ] || die "Vault acl keeps changing concurrently (${attempt} attempts)"
      log "Vault acl changed concurrently: rebuilding (attempt $((attempt + 1)))"
      rm -rf "${W:?}"/*
      sleep $((attempt + RANDOM % 3))
      SYNC_ATTEMPT=$((attempt + 1)) exec /bin/bash "$0"
    fi
    changed=updated
  fi
elif kv_sync acl "$W/acl.json"; then changed=updated; else changed=unchanged; fi
rm -rf "$W/acl.json" "$W"/*.acl "$W"/*.conf "$W/infra" "$W"/*.body "$W/kv.json" "$W/headers"

log "Vault ${KV_BASE}/acl ${changed}: $(grep -c . "$W/catalog.tsv") catalog lines, ${napps} app users, revision redis=${rev_r:0:12} sentinel=${rev_s:0:12}"

# acl-sync: apply the new revision (render + wait + ACL LOAD) in a Job from the acl-apply
# CronJob and wait for it, so a completed acl-sync Job means "loaded on every node".
if [ -n "${APPLY_CRONJOB:-}" ] && [ "$changed" = updated ]; then
  for try in 1 2; do
    job="${APPLY_CRONJOB:0:44}-$(date +%s)-${RANDOM}"
    kubectl create job -n "$NAMESPACE" --from="cronjob/${APPLY_CRONJOB}" "$job" >/dev/null \
      || die "could not start the apply Job from cronjob/${APPLY_CRONJOB}"
    log "started Job ${job} (render the new revision, ACL LOAD on every node)"
    if wait_job "$job"; then log "Job ${job} completed: revision redis=${rev_r:0:12} loaded"; exit 0; fi
    log "Job ${job} failed (try ${try})"
  done
  die "the new ACL revision could not be applied (see the acl-apply Jobs)"
elif [ -n "${APPLY_CRONJOB:-}" ]; then
  # Unchanged here, but a concurrent acl-sync may have just written it: wait for its apply.
  wait_applies || die "an acl-apply Job is still running after ${APPLY_WAIT_SECONDS:-900}s"
fi
