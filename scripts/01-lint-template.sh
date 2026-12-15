#!/usr/bin/env bash
# 1. helm lint + helm template, plus negative tests proving the guard rails (wildcard
#    namespaces, subPath, rename-command, memory requests != limits, opaque ports, any
#    Kubernetes Secret reference, Vault wiring, ...). Needs no cluster.
source "$(dirname "$0")/lib.sh"
OUT=$(mktmpd)
trap 'rm -rf "$OUT"' EXIT
CAT="$ROOT/scripts/ci/catalog-example.yaml"
PY=""
for c in python3 python; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY=$c; break; fi
done
[ -n "$PY" ] || info "python+PyYAML not found: skipping the resources.limits check"

info "helm dependency build"
helm dependency build "$CHART" >/dev/null && ok "dependency redis-ha pinned ($(grep -A4 'name: redis-ha$' "$CHART/Chart.yaml" | grep -m1 'version:' | awk '{print $2}'))"

info "base install (direct mode)"
args=(-f "$CHART/values.yaml" -f "$CAT")
check "helm lint --strict" helm lint --strict "$CHART" "${args[@]}"
y="$OUT/base.yaml"
if helm template "$RELEASE" "$CHART" -n "$NS" "${args[@]}" >"$y" 2>"$OUT/err"; then
  ok "helm template"
else
  bad "helm template: $(cat "$OUT/err")"; summary; exit 1
fi
# no_secrets <file>: the rendered release creates / references no Kubernetes Secret
no_secrets() { ! grep -qE '^kind: Secret$|^\s*(- )?(secretKeyRef|secretRef|secretName):' "$1"; }
export -f no_secrets
check "NO Kubernetes Secret created or referenced anywhere (Vault only)" no_secrets "$y"
check "redis.conf: aclfile set" grep -q 'aclfile /vault/secrets/users.acl' "$y"
check "redis.conf + sentinel.conf: protected-mode no (password-less default)" bash -c "[ \$(grep -c 'protected-mode no' '$y') -ge 2 ] && ! grep -qE '^\s+protected-mode yes\s*$' '$y'"
check "redis.conf: maxmemory 2800mb for a 4Gi limit (70%)" grep -q 'maxmemory 2800mb' "$y"
check "redis.conf: maxmemory-policy noeviction + samples 10" bash -c "grep -q 'maxmemory-policy noeviction' '$y' && grep -q 'maxmemory-samples 10' '$y'"
check "redis.conf: AOF + RDB configured" bash -c "grep -q 'appendonly yes' '$y' && grep -q 'save 3600 1 300 100 60 10000' '$y'"
check "redis.conf: no rename-command" bash -c "! grep -q 'rename-command' '$y'"
check "redis.conf / sentinel.conf: no requirepass (aclfile owns users)" bash -c "! grep -qE '^\s+requirepass' '$y'"
check "sentinel.conf: aclfile + include" bash -c "grep -q 'aclfile /vault/secrets/sentinel-users.acl' '$y' && grep -q 'include /vault/secrets/sentinel-infra.conf' '$y'"
check "ACL files never mounted with subPath" bash -c "! grep -q 'subPath' '$y'"
sts() { awk '/^kind: StatefulSet/,/^---/' "$1"; }
export -f sts
check "Vault Agent Injector annotations on the Redis pods (inject, configmap, init-first, token volume)" bash -c "sts '$y' | grep -q 'vault.hashicorp.com/agent-inject: \"true\"' && sts '$y' | grep -q 'vault.hashicorp.com/agent-configmap: redis-ha-vault-agent' && sts '$y' | grep -q 'vault.hashicorp.com/agent-init-first: \"true\"' && sts '$y' | grep -q 'vault.hashicorp.com/agent-service-account-token-volume-name: vault-token'"
check "no chart-owned Vault Agent containers (the injector adds them)" bash -c "! grep -qE 'name: vault-agent(-init)?\$|vault agent -config' '$y'"
check "Linkerd: outbound 8200 skipped (init agent runs before the proxy) on Redis pods and Jobs" bash -c "[ \$(grep -c 'config.linkerd.io/skip-outbound-ports: \"8200\"' '$y') -ge 4 ]"
check "agent ConfigMap: config-init.hcl + config.hcl, no vault{} block (injector sets VAULT_ADDR)" bash -c "awk '/name: redis-ha-vault-agent\$/,/^---/' '$y' | grep -q 'config-init.hcl:' && awk '/name: redis-ha-vault-agent\$/,/^---/' '$y' | grep -q 'config.hcl:' && ! grep -qE '^\s+vault \{' '$y'"
check "Jobs: injector pre-populate-only (no sidecar keeps Jobs alive)" grep -q 'vault.hashicorp.com/agent-pre-populate-only: "true"' "$y"
check "Vault Agent: projected SA token with audience vault" bash -c "grep -A3 'serviceAccountToken' '$y' | grep -q 'audience: vault'"
check "Vault Agent config: Kubernetes auth, role <prefix>-redis, ACL + exporter templates" bash -c "grep -q 'role = \"redis-ha-secure-$NS-$RELEASE-redis\"' '$y' && grep -q 'secret/data/${NS}_${RELEASE}/acl' '$y' && grep -q 'exporter-password.json' '$y'"
check "exporter reads its password from the Vault-rendered file" grep -q 'REDIS_PASSWORD_FILE' "$y"
check "subchart auth off (no AUTH env from a Secret)" bash -c "! grep -qE 'name: (AUTH|SENTINELAUTH)\$' '$y'"
check "linkerd opaque-ports lists 6379 and 26379" grep -q 'config.linkerd.io/opaque-ports: 6379,26379' "$y"
check "no LoadBalancer/NodePort/Ingress" bash -c "! grep -qE 'type: (LoadBalancer|NodePort)|kind: Ingress' '$y'"
check "StatefulSet: hard anti-affinity on hostname" grep -q 'requiredDuringSchedulingIgnoredDuringExecution' "$y"
check "PDB maxUnavailable 1" grep -q 'maxUnavailable: 1' "$y"
check "redis image is patched 8.8.4" grep -q 'redis:8.8.4-alpine' "$y"
check "pod SA token not automounted" grep -q 'automountServiceAccountToken: false' "$y"
check "readOnlyRootFilesystem everywhere" bash -c "[ \$(grep -c 'readOnlyRootFilesystem: true' '$y') -ge 6 ]"
if [ -n "$PY" ]; then
  check "every container (incl. init/Jobs/exporter/sidecars) has resources.limits" "$PY" "$ROOT/scripts/ci/check-limits.py" "$y"
fi
check "catalog: default is password-less and probe-only (Redis)" grep -qP 'infra\tredis\tdefault\t-\tresetkeys resetchannels -@all \+ping \+role \+info \+shutdown' "$y"
check "catalog: default is password-less and probe-only (Sentinel)" grep -qP 'infra\tsentinel\tdefault\t-\tresetkeys resetchannels -@all \+ping \+sentinel\|get-master-addr-by-name' "$y"
check "catalog: replica-user / sentinel-user / sentinel-peer with Vault identities" bash -c "grep -qP 'infra\tredis\treplica-user\treplica-user' '$y' && grep -qP 'infra\tredis\tsentinel-user\tsentinel-user' '$y' && grep -qP 'infra\tsentinel\tsentinel-peer\tsentinel-peer' '$y'"
check "catalog: app user rule rendering (orders-api)" grep -qP 'app\tsystem\.serviceaccount\.orders\.orders-api\torders\torders-api\tredis-acl-orders-api\t-\tpassword\tresetkeys ~orders:\* resetchannels &orders\.events\.\* -@all \+@connection \+@read \+@write \+publish \+subscribe \+psubscribe \+unsubscribe \+punsubscribe -@dangerous -@admin -flushall -flushdb -swapdb -keys -@scripting\t' "$y"
check "catalog: read-only/write-only prefixes (%R~ / %W~), scripting granted without script/function management" grep -qP 'resetkeys %R~orders:\* %W~reports:\* resetchannels &orders\.events\.\* -@all \+@connection \+@read \+@write \+subscribe \+psubscribe \+unsubscribe \+punsubscribe \+@scripting -script\|flush -function\|load -function\|delete -function\|flush -function\|restore -@dangerous -@admin -flushall -flushdb -swapdb -keys\t' "$y"
check "build hook: Vault role <prefix>-build, read-only legacy RBAC (no create/patch of Secrets)" bash -c "grep -q 'value: \"redis-ha-secure-$NS-$RELEASE-build\"' '$y' && ! grep -A2 'resources: \[\"secrets\"\]' '$y' | grep 'verbs:' | grep -qE 'create|patch|update'"
check "acl-sync CronJob renders (Vault changes applied without a deploy)" grep -q "name: ${FULL}-acl-sync\$" "$y"
check "legacy cleanup Job renders (no-op on fresh installs)" grep -q "name: ${FULL}-legacy-cleanup\$" "$y"
check "Linkerd clients derived from aclUsers" bash -c "grep -A20 'kind: MeshTLSAuthentication' '$y' | grep -q 'namespace: reporting'"
check "NetworkPolicy allows the catalog namespaces + Vault egress" bash -c "grep -q 'kubernetes.io/metadata.name: orders' '$y' && grep -q 'kubernetes.io/metadata.name: reporting' '$y' && grep -q 'port: 8200' '$y'"
check "no secret material rendered (no plaintext password keys)" bash -c "! grep -qiE '^\s+(password|default-password|masterauth)\s*:\s*\S' '$y'"
check "acl.devUser off by default (no fixed user rendered)" bash -c "! grep -qP '^\s*fixed\t' '$y'"
d="$OUT/devuser.yaml"
if helm template "$RELEASE" "$CHART" -n "$NS" "${args[@]}" --set acl.devUser.enabled=true --set acl.devUser.password=devSaaS >"$d" 2>"$OUT/err"; then
  check "acl.devUser: fixed user 'developer' with the SHA-256 of the password, Redis only, no plaintext" bash -c "grep -qP 'fixed\tredis\tdeveloper\t#$(printf devSaaS | sha256sum | cut -d' ' -f1)\tresetkeys ~\* resetchannels -@all ' '$d' && ! grep -q 'devSaaS' '$d' && ! grep -qP 'fixed\tsentinel' '$d'"
  check "acl.devUser: still no Kubernetes Secret" no_secrets "$d"
else
  bad "helm template with acl.devUser: $(cat "$OUT/err")"
fi
check "no dynamic-namespace ClusterRole without projects.*.dynamicNamespaces" bash -c "! grep -q '^kind: ClusterRole\$' '$y'"

info "GitOps project files (projects: static + dynamicNamespaces)"
PROJ="$ROOT/scripts/ci/projects-example.yaml"
p="$OUT/projects.yaml"
if helm template "$RELEASE" "$CHART" -n "$NS" "${args[@]}" -f "$PROJ" >"$p" 2>"$OUT/err"; then
  ok "helm template with a project file"
  check "static project service -> app user (scripting from {scripting: true}); Keycloak-only roles and \"*\" patterns ignored" bash -c "grep -qP 'app\tsystem\.serviceaccount\.billing\.invoice-api\tbilling\tinvoice-api\t.*resetkeys ~invoices:\* .*\+@scripting' '$p' && ! grep -q 'keycloak-only' '$p' && ! grep -q 'billing-\*' '$p'"
  check "dynamic project -> dyn template with a wildcard key grant" grep -qP 'dyn\tcart\tcart-api\tsystem\.serviceaccount\tresetkeys ~cart:\*:items:\* resetchannels &cart\.events\.\* ' "$p"
  check "project users join the Linkerd clients + NetworkPolicy namespaces" bash -c "grep -A30 'name: ${FULL}-clients\$' '$p' | grep -q 'namespace: billing' && grep -q 'kubernetes.io/metadata.name: billing' '$p'"
  check "build + acl-sync may list namespaces (ClusterRole) and manage only the dynamic access objects" bash -c "[ \$(grep -c '^kind: ClusterRole\$' '$p') -eq 2 ] && grep -q 'resourceNames: \[\"${FULL}-dynamic-clients\"\]' '$p'"
  check "dynamic-access.json template (NetworkPolicy + MeshTLSAuthentication) in the build inputs" bash -c "grep -q 'dynamic-access.json' '$p' && grep -q '\"kind\":\"MeshTLSAuthentication\"' '$p' && grep -q '\"kind\":\"NetworkPolicy\"' '$p'"
else
  bad "helm template with a project file: $(cat "$OUT/err")"
fi
e="$OUT/external.yaml"
if helm template "$RELEASE" "$CHART" -n "$NS" "${args[@]}" -f "$PROJ" --set externalCatalog.enabled=true >"$e" 2>"$OUT/err"; then
  check "externalCatalog: build step reads identity-manager's catalog from Vault (path + cluster rules in env)" bash -c "grep -q 'name: EXTERNAL_CATALOG_PATH, value: \"identity-manager/redis/catalog\"' '$e' && grep -q 'name: SENTINEL_CLIENT_RULES' '$e' && grep -q 'name: USERNAME_PREFIX' '$e'"
  check "externalCatalog: projects values are ignored (the catalog replaces them), aclUsers kept" bash -c "! grep -qP '\t(billing|cart)\t' '$e' && grep -qP 'app\tsystem\.serviceaccount\.orders\.orders-api' '$e'"
  check "externalCatalog: build + acl-sync may list namespaces" bash -c "[ \$(grep -c '^kind: ClusterRole\$' '$e') -eq 2 ]"
else
  bad "helm template with externalCatalog: $(cat "$OUT/err")"
fi

info "negative tests (rendering must FAIL)"
neg() { # <description> <helm --set args...>
  local d=$1; shift
  if helm template "$RELEASE" "$CHART" -n "$NS" -f "$CHART/values.yaml" -f "$CAT" "$@" >/dev/null 2>"$OUT/neg"; then
    bad "$d (rendered but should fail)"
  elif grep -q 'execution error' "$OUT/neg"; then
    ok "$d -> $(grep -o 'execution error.*' "$OUT/neg" | sed 's/^[^)]*): //' | cut -c1-90)"
  else
    bad "$d (failed for an unexpected reason: $(head -c 200 "$OUT/neg"))"
  fi
}
neg "wildcard namespace rejected" --set 'aclUsers[0].namespace=project-*'
neg "rename-command of CONFIG rejected" --set 'redis-ha.redis.disableCommands[0]=CONFIG'
neg "memory requests != limits rejected" --set 'redis-ha.redis.resources.requests.memory=1Gi'
neg "opaque-ports without 26379 rejected" --set 'redis-ha.redis.podAnnotations.config\.linkerd\.io/opaque-ports=6379'
neg "channel pattern that could match __sentinel__:hello rejected" --set 'aclUsers[0].redis[1].channel=*'
neg "invalid access verb rejected" --set 'aclUsers[0].redis[0].access[0]=admin'
neg "keyPrefix starting with a wildcard (all keys) rejected" --set 'aclUsers[0].redis[0].keyPrefix=*'
neg "unknown key in a project rejected" -f "$ROOT/scripts/ci/projects-example.yaml" --set 'projects.cart.namespace=cart'
neg "overlapping dynamic prefixes rejected" -f "$ROOT/scripts/ci/projects-example.yaml" --set 'projects.cart.dynamicNamespaces[1]=cart-api'
neg "same user in aclUsers and a project rejected" -f "$ROOT/scripts/ci/projects-example.yaml" --set 'projects.billing.namespaces[0]=orders' --set 'projects.billing.services[0].name=orders-api'
neg "HAProxy with built-in (default user) config rejected" --set 'redis-ha.haproxy.enabled=true' --set 'redis-ha.haproxy.customConfig='
neg "subchart auth from a Kubernetes Secret rejected" --set redis-ha.auth=true --set redis-ha.existingSecret=some-secret
neg "subchart auth on a non-1.x Secret rejected even with the migration overlay" -f "$CHART/values-vault-migration.yaml" --set redis-ha.existingSecret=other
neg "protected-mode yes rejected (password-less default)" --set-string 'redis-ha.redis.customConfig=aclfile /etc/redis-secure/acl/users.acl
include /etc/redis-secure/acl/redis-infra.conf
protected-mode yes'
neg "old 1.x values (acl.phase) rejected with a migration hint" --set acl.phase=2
neg "Redis pods without vault.hashicorp.com/agent-inject rejected" --set-string 'redis-ha.redis.podAnnotations.vault\.hashicorp\.com/agent-inject=false'
neg "Redis pods without agent-init-first rejected" --set-string 'redis-ha.redis.podAnnotations.vault\.hashicorp\.com/agent-init-first=false'
neg "secret-volume-path != acl.mountPath rejected" --set 'redis-ha.redis.podAnnotations.vault\.hashicorp\.com/secret-volume-path=/creds'
neg "Linkerd skip-outbound-ports without the Vault port rejected" --set-string 'redis-ha.redis.podAnnotations.config\.linkerd\.io/skip-outbound-ports=443'
neg "Jobs: Linkerd skip-outbound-ports without the Vault port rejected" --set-string 'jobs.podAnnotations.config\.linkerd\.io/skip-outbound-ports=443'
neg "removed key migration rejected (fresh installs only)" --set migration.enabled=true
neg "removed key monitoring rejected (Prometheus Operator dropped)" --set monitoring.podMonitor.enabled=true
neg "top-level openshift rejected (moved to global.openshift)" --set openshift.enabled=true
neg "missing vault.address rejected" --set vault.address=
neg "air gap: global.imageRegistry with public subchart images rejected" --set global.imageRegistry=registry.example.internal
neg "Vault token audience mismatch rejected" --set vault.auth.audience=other
neg "Vault Agent ConfigMap name mismatch rejected" --set vault.agent.configMapName=other
neg "extra container referencing a Kubernetes Secret rejected" --set 'redis-ha.extraContainers[0].name=x' --set 'redis-ha.extraContainers[0].env[0].name=P' --set 'redis-ha.extraContainers[0].env[0].valueFrom.secretKeyRef.name=s' --set 'redis-ha.extraContainers[0].env[0].valueFrom.secretKeyRef.key=k'
neg "non-URL vault.address rejected" --set vault.address=vault:8200
neg "acl.devUser without a password rejected" --set acl.devUser.enabled=true
neg "acl.devUser with an infrastructure username rejected" --set acl.devUser.enabled=true --set acl.devUser.password=x --set acl.devUser.username=acl-admin
neg "acl.devUser with a catalog-style username rejected" --set acl.devUser.enabled=true --set acl.devUser.password=x --set acl.devUser.username=system.serviceaccount.a.b
neg "acl.devUser rules with allchannels rejected" --set acl.devUser.enabled=true --set acl.devUser.password=x --set 'acl.devUser.rules=~* allchannels +@all'
neg "acl.devUser rules that add a password rejected" --set acl.devUser.enabled=true --set acl.devUser.password=x --set 'acl.devUser.rules=~* >other +@read'
neg "NetworkPolicy egress that does not reach the Vault namespace of vault.address rejected" --set vault.address=http://vault.infra-vault.svc:8200
neg "quorum below majority rejected" --set 'redis-ha.sentinel.quorum=1'
HAPF=(-f "$CHART/values-haproxy.yaml")
neg "HAProxy checkFall 1 rejected (shutdown-sessions would drop clients on one slow check)" "${HAPF[@]}" --set redis-ha.haproxy.checkFall=1
neg "HAProxy maxconn beyond Redis maxclients rejected" "${HAPF[@]}" --set global.redisSecure.haproxy.maxconn=5000
neg "HAProxy exposed as LoadBalancer rejected" "${HAPF[@]}" --set redis-ha.haproxy.service.type=LoadBalancer
neg "HAProxy TLS termination rejected (Linkerd provides mTLS)" "${HAPF[@]}" --set redis-ha.haproxy.tls.enabled=true
neg "HAProxy opaque-ports without 6379 rejected" "${HAPF[@]}" --set 'redis-ha.haproxy.podAnnotations.config\.linkerd\.io/opaque-ports=6380'

info "air gap (global.imageRegistry + the literal subchart images rewritten, see images.txt)"
REG=registry.example.internal/mirror
sed -E "s#(image|repository): (public\.ecr\.aws|quay\.io|docker\.io)/#\1: $REG/#" "$CHART/values.yaml" >"$OUT/values-airgap.yaml"
sed -E "s#image: (public\.ecr\.aws|quay\.io|docker\.io)/#image: $REG/#" "$CHART/values-dr-restore.yaml" >"$OUT/values-dr-restore-airgap.yaml"
AG=(-f "$OUT/values-airgap.yaml" -f "$CAT" -f "$CHART/values-haproxy.yaml" --set global.imageRegistry=$REG --set dr.storage.remote=s3:b/p --set dr.backup.enabled=true)
if helm template "$RELEASE" "$CHART" -n "$NS" "${AG[@]}" -f "$OUT/values-dr-restore-airgap.yaml" --set dr.restore.backupId=20261111T101500Z >"$OUT/ag.yaml" 2>"$OUT/err" \
  && helm template "$RELEASE" "$CHART" -n "$NS" "${AG[@]}" >>"$OUT/ag.yaml" 2>"$OUT/err"; then
  ok "air-gapped render (HAProxy + DR backup + DR restore)"
  check "air gap: every rendered image comes from global.imageRegistry" bash -c "! grep -E '^\s*(- )?image: ' '$OUT/ag.yaml' | grep -v '$REG/' | grep -q ."
  check "air gap: chart-templated images keep their repository path under the registry" bash -c "grep -q 'image: \"$REG/alpine/k8s:1.35.10\"' '$OUT/ag.yaml' && grep -q 'image: \"$REG/rclone/rclone:1.76.0\"' '$OUT/ag.yaml'"
  check "images.txt lists every rendered image" bash -c "for i in \$(grep -hE '^\s*(- )?image: ' '$OUT/ag.yaml' '$y' | sed -E 's#^\s*(- )?image: \"?##; s#\"\s*$##; s#^$REG/##; s#^(public\.ecr\.aws|quay\.io|docker\.io)/##' | sort -u); do grep -qF \"\$i\" '$ROOT/images.txt' || { echo \"missing: \$i\"; exit 1; }; done"
else
  bad "air-gapped render: $(cat "$OUT/err")"
fi

info "maxmemory computation"
mm() { helm template "$RELEASE" "$CHART" -n "$NS" -f "$CHART/values.yaml" -f "$CAT" --set "redis-ha.redis.resources.requests.memory=$1" --set "redis-ha.redis.resources.limits.memory=$1" --show-only charts/redis-ha/templates/redis-ha-configmap.yaml | grep -o 'maxmemory [0-9]*mb'; }
for pair in "4Gi:2800mb" "8Gi:5700mb" "1Gi:716mb" "512Mi:358mb" "6G:4000mb"; do
  q=${pair%%:*} want=${pair##*:}
  got=$(mm "$q" | awk '{print $2}')
  [ "$got" = "$want" ] && ok "limit $q -> maxmemory $got" || bad "limit $q -> maxmemory $got (want $want)"
done

info "HAProxy mode (values-haproxy.yaml) + upgrade-from-1.x step 1 (values-vault-migration.yaml)"
for ph in 2 1; do
  MIGF=(); [ "$ph" = 1 ] && MIGF=(-f "$CHART/values-vault-migration.yaml")
  if ! helm template "$RELEASE" "$CHART" -n "$NS" -f "$CHART/values.yaml" -f "$CHART/values-haproxy.yaml" "${MIGF[@]}" -f "$CAT" \
    --set redis-ha.haproxy.readOnly.enabled=true >"$OUT/hap$ph.yaml" 2>"$OUT/err"; then
    bad "helm template HAProxy mode variant $ph: $(cat "$OUT/err")"; continue
  fi
  ok "helm template HAProxy mode (variant $ph)"
  check "helm lint --strict HAProxy mode (variant $ph)" helm lint --strict "$CHART" -f "$CHART/values.yaml" -f "$CHART/values-haproxy.yaml" "${MIGF[@]}" -f "$CAT"
  y="$OUT/hap$ph.yaml"
  if [ "$ph" = 2 ]; then
    check "[p$ph] haproxy.cfg: health checks carry NO credential (probe-only default)" bash -c "! grep -q 'tcp-check send \"AUTH' '$y'"
    check "[p$ph] HAProxy + whole release: no Kubernetes Secret anywhere" no_secrets "$y"
  else
    check "[p$ph] upgrade step 1: HAProxy still AUTHs as haproxy-user with the 1.x Secret" grep -q 'tcp-check send "AUTH haproxy-user ${AUTH}"' "$y"
    check "[p$ph] upgrade step 1: only the existing 1.x infra Secret is referenced" bash -c "[ \"\$(grep -A1 'secretKeyRef:' '$y' | grep -o 'name: .*' | sort -u)\" = 'name: redis-ha-infra-credentials' ]"
    check "[p$ph] upgrade step 1: no legacy cleanup yet (pods still use the Secret)" bash -c "! grep -q 'name: ${FULL}-legacy-cleanup\$' '$y'"
  fi
  check "[p$ph] haproxy.cfg: init-state down + shutdown-sessions on master servers" bash -c "[ \$(grep -c 'init-state down on-marked-down shutdown-sessions' '$y') -ge 3 ]"
  check "[p$ph] haproxy.cfg: quorum routing (reject unless 2 Sentinels agree)" grep -q 'tcp-request content reject unless { srv_is_up(bk_redis_master/R0) } { nbsrv(check_if_redis_is_master_0) ge 2 } ||' "$y"
  check "[p$ph] haproxy.cfg: readiness gated on the routing condition (master + Sentinel quorum)" grep -q 'http-request set-var(proc.master_seen) bool(true) if { srv_is_up(bk_redis_master/R0) } { nbsrv(check_if_redis_is_master_0) ge 2 }' "$y"
  check "[p$ph] haproxy.cfg: Sentinel checks never send QUIT (Sentinel: unknown command)" bash -c "[ \$(awk '/backend check_if_redis_is_master_/{f=1} /frontend ft_redis_master/{f=0} f' '$y' | grep -c 'tcp-check send QUIT') -eq 0 ] && grep -q 'backend check_if_redis_is_master_0' '$y'"
  check "[p$ph] haproxy.cfg: TCP keepalive + 12h tunnel + maxconn" bash -c "grep -q 'option clitcpka' '$y' && grep -q 'timeout tunnel 12h' '$y' && grep -q 'maxconn 3000' '$y'"
  check "[p$ph] HAProxy Deployment: preStop drain + maxUnavailable 1" bash -c "grep -q 'sleep 10' '$y' && grep -A3 'rollingUpdate:' '$y' | grep -q 'maxUnavailable: 1'"
  check "[p$ph] haproxy-user only as a 1.x-upgrade compatibility user (legacy-catalog.tsv)" bash -c "! grep -qP '^    infra\tredis\thaproxy-user' <(awk '/catalog.tsv: \\|/{f=1} /legacy-catalog.tsv:/{f=0} f' '$y') && grep -qP 'infra\tredis\thaproxy-user\t-' '$y'"
  check "[p$ph] catalog: app users get NO Sentinel account in HAProxy mode" bash -c "grep -P '^\s+app\t' '$y' | awk -F'\t' '\$NF != \"-\"' | grep -q . && exit 1 || exit 0"
  check "[p$ph] Linkerd: Server for HAProxy 6379 + 6380 authorized for catalog SAs" bash -c "grep -q 'name: redis-redis-ha-haproxy-clients' '$y' && grep -q 'name: redis-redis-ha-haproxy-ro-clients' '$y'"
  check "[p$ph] Linkerd: Redis/Sentinel Servers have NO client authorization (HAProxy only)" bash -c "! grep -qE 'name: redis-redis-ha-(redis|sentinel)-clients' '$y'"
  check "[p$ph] NetworkPolicy: clients only to HAProxy; HAProxy egress to Redis" bash -c "grep -q 'name: redis-redis-ha-haproxy\$' '$y' && grep -A3 '# health checks + client traffic' '$y' | grep -q podSelector"
  check "[p$ph] HAProxy metrics enabled" grep -q 'prometheus-exporter' "$y"
  if [ -n "$PY" ] && command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    "$PY" "$ROOT/scripts/ci/extract-haproxy-cfg.py" "$y" "$OUT/haproxy$ph.cfg"
    hosts=(); for i in 0 1 2; do hosts+=("--add-host=redis-redis-ha-announce-$i:10.0.0.$((i + 1))"); done
    HAP_IMAGE=$(grep -A3 'name: haproxy$' "$y" | grep -m1 'image:' | awk '{print $2}')
    if out=$(MSYS_NO_PATHCONV=1 docker run --rm "${hosts[@]}" -e AUTH=x -v "$OUT:/cfg:ro" "$HAP_IMAGE" haproxy -c -f "/cfg/haproxy$ph.cfg" 2>&1); then
      grep -qiE 'WARNING|ALERT' <<<"$out" && bad "[p$ph] haproxy -c ($HAP_IMAGE) warnings: $out" || ok "[p$ph] haproxy -c with the real binary ($HAP_IMAGE): valid, no warnings"
    else
      bad "[p$ph] haproxy -c: $out"
    fi
  else
    info "docker not available: skipping 'haproxy -c'"
  fi
  if [ -n "$PY" ]; then
    check "[p$ph] HAProxy mode: every container has limits + hardened securityContext" "$PY" "$ROOT/scripts/ci/check-limits.py" "$y"
  fi
done
info "disaster recovery (backup CronJob + bootstrap restore overlay)"
DRF=(--set dr.storage.remote=s3:bucket/redis/prod)
neg "dr.backup without dr.storage.remote rejected" --set dr.backup.enabled=true
neg "dr.backup.source other than replica/any rejected" "${DRF[@]}" --set dr.backup.enabled=true --set dr.backup.source=master
neg "dr restore without explicit backupId rejected" "${DRF[@]}" -f "$CHART/values-dr-restore.yaml"
neg "dr restore with backupId=latest rejected" "${DRF[@]}" -f "$CHART/values-dr-restore.yaml" --set dr.restore.backupId=latest
neg "dr restore without the init containers rejected" "${DRF[@]}" --set dr.restore.enabled=true --set dr.restore.backupId=20261111T101500Z
neg "dr-restore init containers left behind with restore disabled rejected" "${DRF[@]}" -f "$CHART/values-dr-restore.yaml" --set dr.restore.enabled=false
neg "dr-restore-install image != redis-ha.image rejected" "${DRF[@]}" -f "$CHART/values-dr-restore.yaml" --set dr.restore.backupId=20261111T101500Z --set redis-ha.image.tag=8.8.3-alpine
neg "dr-restore ConfigMap name mismatch rejected" "${DRF[@]}" -f "$CHART/values-dr-restore.yaml" --set dr.restore.backupId=20261111T101500Z --set dr.restore.configMapName=other
for ph in 2; do
  if helm template "$RELEASE" "$CHART" -n "$NS" -f "$CHART/values.yaml" "${HAPF[@]}" -f "$CAT" "${DRF[@]}" \
    --set dr.backup.enabled=true >"$OUT/dr$ph.yaml" 2>"$OUT/err"; then
    ok "[p$ph] helm template with dr.backup.enabled"
    check "[p$ph] backup-user in the catalog with SYNC-only rules" bash -c "grep -P 'infra\tredis\tbackup-user\tbackup-user\t' '$OUT/dr$ph.yaml' | grep -q -- '-@all +ping +role +info +sync +replconf\$'"
    check "[p$ph] backup-user is a Vault infra identity" bash -c "grep -A12 'identities.txt' '$OUT/dr$ph.yaml' | grep -q backup-user"
    check "[p$ph] backup CronJob: Forbid concurrency, storage + backup creds from Vault (injector, -vault-agent-backup), no Secret" bash -c "grep -q 'name: redis-redis-ha-dr-backup\$' '$OUT/dr$ph.yaml' && grep -q 'concurrencyPolicy: Forbid' '$OUT/dr$ph.yaml' && grep -q 'vault.hashicorp.com/agent-configmap: \"redis-redis-ha-vault-agent-backup\"' '$OUT/dr$ph.yaml' && grep -q 'RCLONE_ENV_FILE' '$OUT/dr$ph.yaml' && no_secrets '$OUT/dr$ph.yaml'"
    check "[p$ph] backup SA authorized on the Redis port only (Linkerd)" bash -c "grep -A12 'name: redis-redis-ha-redis-dr-backup' '$OUT/dr$ph.yaml' | grep -q 'name: redis-redis-ha-redis\$' && ! grep -A12 'name: redis-redis-ha-sentinel-dr-backup' '$OUT/dr$ph.yaml' | grep -q ."
    [ -n "$PY" ] && check "[p$ph] backup Job hardened + limits" "$PY" "$ROOT/scripts/ci/check-limits.py" "$OUT/dr$ph.yaml"
  else
    bad "[p$ph] helm template with dr.backup: $(cat "$OUT/err")"
  fi
done
if helm template "$RELEASE" "$CHART" -n "$NS" -f "$CHART/values.yaml" -f "$CAT" "${DRF[@]}" \
  -f "$CHART/values-dr-restore.yaml" --set dr.restore.backupId=20261111T101500Z >"$OUT/drr.yaml" 2>"$OUT/err"; then
  ok "helm template with values-dr-restore.yaml"
  check "restore ConfigMap pins the backup id, holds no secret" bash -c "grep -q 'DR_BACKUP_ID: \"20261111T101500Z\"' '$OUT/drr.yaml' && ! grep -A40 'name: redis-ha-dr-restore\$' '$OUT/drr.yaml' | grep -qiE 'SECRET_ACCESS_KEY|PASSWORD:'"
  check "restore init containers run after config-init; the injected vault-agent-init goes first (agent-init-first)" bash -c "sts '$OUT/drr.yaml' | grep -oE 'name: (config-init|dr-restore-fetch|dr-restore-install)\$' | tr '\n' ' ' | grep -q 'config-init name: dr-restore-fetch name: dr-restore-install' && sts '$OUT/drr.yaml' | grep -q 'vault.hashicorp.com/agent-init-first: \"true\"'"
  check "restore: storage credentials rendered from Vault (/vault/secrets/rclone.env), no Secret" bash -c "grep -q '/vault/secrets/rclone.env' '$OUT/drr.yaml' && grep -q 'rclone.env' <(awk '/name: redis-ha-vault-agent\$/,/^---/' '$OUT/drr.yaml') && no_secrets '$OUT/drr.yaml'"
  check "Redis pods may egress to the object store only while restoring" bash -c "grep -q 'DR bootstrap restore' '$OUT/drr.yaml' && ! grep -q 'DR bootstrap restore' '$OUT/dr2.yaml'"
  [ -n "$PY" ] && check "restore init containers hardened + limits" "$PY" "$ROOT/scripts/ci/check-limits.py" "$OUT/drr.yaml"
else
  bad "helm template with values-dr-restore.yaml: $(cat "$OUT/err")"
fi

info "template layout (network/, openshift/ subfolders)"
for t in network/networkpolicy.yaml network/linkerd-policy.yaml; do
  check "templates/$t renders" helm template "$RELEASE" "$CHART" -n "$NS" -f "$CHART/values.yaml" -f "$CAT" --show-only "templates/$t"
done

info "OpenShift (values-openshift.yaml, simulated with --api-versions security.openshift.io/v1)"
OCP=(-f "$CHART/values-openshift.yaml" --api-versions security.openshift.io/v1)
neg "OpenShift + Linkerd with the subchart's UID stripping (adaptSecurityContext auto) rejected" "${OCP[@]}" --set global.compatibility.openshift.adaptSecurityContext=auto
neg "OpenShift without DNS port 5353 rejected" "${OCP[@]}" --set 'networkPolicy.egress.dnsPorts={53}'
neg "OpenShift + Linkerd without a fixed Job UID rejected" "${OCP[@]}" --set jobs.podSecurityContext.runAsUser=null
for ph in 2; do
  if helm template "$RELEASE" "$CHART" -n "$NS" -f "$CHART/values.yaml" "${HAPF[@]}" -f "$CAT" "${DRF[@]}" \
    --set dr.backup.enabled=true "${OCP[@]}" >"$OUT/ocp$ph.yaml" 2>"$OUT/err"; then
    ok "[p$ph] helm template with values-openshift.yaml (HAProxy + DR backup)"
    if [ -n "$PY" ]; then
      check "[p$ph] OpenShift: fixed UIDs kept, sidecars inherit the pod UID, SCC bound for every SA (incl. build hook), DNS to openshift-dns:5353" "$PY" "$ROOT/scripts/ci/check-openshift.py" "$OUT/ocp$ph.yaml" "$FULL"
      check "[p$ph] OpenShift: every container has limits + hardened securityContext" "$PY" "$ROOT/scripts/ci/check-limits.py" "$OUT/ocp$ph.yaml"
    fi
  else
    bad "[p$ph] helm template with values-openshift.yaml: $(cat "$OUT/err")"
  fi
done
if helm template "$RELEASE" "$CHART" -n "$NS" -f "$CHART/values.yaml" -f "$CAT" "${DRF[@]}" \
  -f "$CHART/values-dr-restore.yaml" --set dr.restore.backupId=20261111T101500Z "${OCP[@]}" >"$OUT/ocpr.yaml" 2>"$OUT/err"; then
  check "OpenShift + DR restore: restore init containers carry no fixed UID (inherit the pod's)" bash -c "! awk '/name: dr-restore-(fetch|install)\$/,/volumeMounts/' <(awk '/kind: StatefulSet/,0' '$OUT/ocpr.yaml') | grep -q runAsUser"
else
  bad "helm template OpenShift + restore: $(cat "$OUT/err")"
fi

info "Elastic EDOT monitoring (values-edot.yaml)"
if helm template "$RELEASE" "$CHART" -n "$NS" -f "$CHART/values.yaml" "${HAPF[@]}" -f "$CAT" \
  -f "$CHART/values-edot.yaml" >"$OUT/edot.yaml" 2>"$OUT/err"; then
  ok "helm template with values-edot.yaml"
  check "no Prometheus Operator objects (PodMonitor / PrometheusRule)" bash -c "! grep -qE '^kind: (PodMonitor|PrometheusRule)\$' '$OUT/edot.yaml'"
  check "Redis pods annotated for scraping redis_exporter (:9121)" bash -c "awk '/kind: StatefulSet/,/containers:/' '$OUT/edot.yaml' | grep -q 'prometheus.io/port: \"9121\"'"
  check "HAProxy pods annotated for scraping (:9101) and the metrics endpoint is on" bash -c "awk '/kind: Deployment/,/containers:/' '$OUT/edot.yaml' | grep -q 'prometheus.io/port: \"9101\"' && grep -q 'use-service prometheus-exporter' '$OUT/edot.yaml'"
  check "NetworkPolicy admits the EDOT collector namespace on the metrics ports" bash -c "grep -B2 -A12 'opentelemetry-operator-system' '$OUT/edot.yaml' | grep -q 'port: 9121'"
  [ -n "$PY" ] && check "collector.yaml is valid YAML with the prometheus receiver" "$PY" -c "import yaml,sys; c=yaml.safe_load(open(sys.argv[1])); assert 'prometheus/redis-ha' in c['receivers'] and c['service']['pipelines']['metrics/redis-ha']['receivers']==['prometheus/redis-ha']" "$ROOT/docs/monitoring/edot/collector.yaml"
else
  bad "helm template with values-edot.yaml: $(cat "$OUT/err")"
fi

info "demo chart (charts/redis-ha-demo, umbrella over redis-ha-secure)"
DEMO=$ROOT/charts/redis-ha-demo
if helm dependency build "$DEMO" >/dev/null 2>"$OUT/err"; then
  # The demo identities live in the GitOps project file shared with Keycloak (other repo).
  DEMO_PROJ_SRC="${GITOPS_DIR:-$ROOT/../identity-manager/gitops}/redis-demo.yaml"
  if [ -f "$DEMO_PROJ_SRC" ]; then
    { echo "redis-ha-secure:"; sed -e 's/\r$//' -e 's/^/  /' "$DEMO_PROJ_SRC"; } >"$OUT/demo-projects.yaml"
  else
    info "GitOps file $DEMO_PROJ_SRC not found (set GITOPS_DIR): using a minimal demo identity set"
    printf 'redis-ha-secure:\n  projects:\n    redis-demo:\n      namespaces: [redis-demo]\n      services:\n        - {name: orders-api, roles: {redis: [{keyPrefix: "orders:", access: [read, write]}]}}\n        - {name: report-reader, roles: {redis: [{keyPrefix: "orders:", access: [read]}]}}\n    cart:\n      dynamicNamespaces: [cart]\n      services:\n        - {name: cart-api, roles: {redis: [{keyPrefix: "cart:*:items:", access: [read, write]}]}}\n' >"$OUT/demo-projects.yaml"
  fi
  DP=(-f "$OUT/demo-projects.yaml")
  check "helm lint demo chart" helm lint "$DEMO" -n redis-demo "${DP[@]}"
  check "demo: rendering without the GitOps project file fails with a hint" bash -c "helm template demo '$DEMO' -n redis-demo 2>&1 | grep -q 'pass the GitOps project file'"
  if helm template demo "$DEMO" -n redis-demo "${DP[@]}" >"$OUT/demo.yaml" 2>"$OUT/err"; then
    ok "helm template demo chart"
    [ -n "$PY" ] && check "demo: every container has limits + hardened securityContext" "$PY" "$ROOT/scripts/ci/check-limits.py" "$OUT/demo.yaml"
    check "demo: no Kubernetes Secret anywhere (apps, dashboard and store read Vault)" no_secrets "$OUT/demo.yaml"
    check "demo: apps, dashboard and store get their credentials from the Vault Agent Injector" bash -c "[ \$(grep -c 'vault.hashicorp.com/agent-configmap: \"redis-demo-vault-' '$OUT/demo.yaml') -eq 4 ] && ! grep -qE 'name: vault-agent(-init)?\$' '$OUT/demo.yaml'"
    check "demo: Vault Agent configs stay small and point at the apps' own paths" bash -c "[ \$(wc -c <'$OUT/demo.yaml') -lt 900000 ] && grep -q 'clients/redis-demo/orders-api' '$OUT/demo.yaml'"
    check "demo: dashboard is an intra identity (direct Redis/Sentinel) and a HAProxy client; the intruder is neither" bash -c "awk '/name: demo-redis-ha-intra\$/,/^---/' '$OUT/demo.yaml' | grep -q 'name: redis-demo-dashboard' && awk '/name: demo-redis-ha-clients\$/,/^---/' '$OUT/demo.yaml' | grep -q 'name: redis-demo-dashboard' && ! grep -A40 'kind: MeshTLSAuthentication' '$OUT/demo.yaml' | grep -q 'name: intruder'"
    check "demo: dynamic namespaces from the project file reach the dashboard (deployer role + DYNAMIC)" bash -c "grep -q 'redis-demo-deployer' '$OUT/demo.yaml' && grep -q 'name: DYNAMIC, value: .*cart-api' '$OUT/demo.yaml'"
    check "demo: restore overlay renders" helm template demo "$DEMO" -n redis-demo "${DP[@]}" -f "$DEMO/values-restore.yaml" --set redis-ha-secure.dr.restore.backupId=20261111T101500Z
    check "demo: wrong namespace rejected" bash -c "! helm template demo '$DEMO' -n default -f '$OUT/demo-projects.yaml' >/dev/null 2>&1"
  else
    bad "helm template demo chart: $(cat "$OUT/err")"
  fi
else
  bad "helm dependency build demo chart: $(cat "$OUT/err")"
fi
summary
