{{/* vim: set filetype=mustache: */}}

{{/* Same algorithm as the subchart's "redis-ha.name" / "redis-ha.fullname". */}}
{{- define "redis-ha-secure.redisName" -}}
{{- $sub := index .Values "redis-ha" -}}
{{- default "redis-ha" $sub.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "redis-ha-secure.redisFullname" -}}
{{- $sub := index .Values "redis-ha" -}}
{{- if $sub.fullnameOverride -}}
{{- $sub.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default "redis-ha" $sub.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* Prefix for resources owned by this wrapper. */}}
{{- define "redis-ha-secure.fullname" -}}
{{- include "redis-ha-secure.redisFullname" . | trunc 52 | trimSuffix "-" -}}
{{- end -}}

{{- define "redis-ha-secure.masterGroupName" -}}
{{- $sub := index .Values "redis-ha" -}}
{{- tpl ($sub.redis.masterGroupName | default "mymaster") . -}}
{{- end -}}

{{/* ServiceAccount used by the redis StatefulSet (mirrors subchart logic). */}}
{{- define "redis-ha-secure.redisServiceAccount" -}}
{{- $sub := index .Values "redis-ha" -}}
{{- if $sub.serviceAccount.create -}}
{{- default (include "redis-ha-secure.redisFullname" .) $sub.serviceAccount.name -}}
{{- else -}}
{{- default "default" $sub.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{- define "redis-ha-secure.haproxyServiceAccount" -}}
{{- $sub := index .Values "redis-ha" -}}
{{- if $sub.haproxy.serviceAccount.create -}}
{{- printf "%s-haproxy" (include "redis-ha-secure.redisServiceAccount" .) -}}
{{- else -}}
{{- $sub.haproxy.serviceAccountName -}}
{{- end -}}
{{- end -}}

{{- define "redis-ha-secure.opsServiceAccount" -}}
{{- printf "%s-acl-ops" (include "redis-ha-secure.fullname" .) -}}
{{- end -}}

{{- define "redis-ha-secure.buildServiceAccount" -}}
{{- printf "%s-acl-build" (include "redis-ha-secure.fullname" .) -}}
{{- end -}}

{{- define "redis-ha-secure.drBackupServiceAccount" -}}
{{- printf "%s-dr-backup" (include "redis-ha-secure.fullname" .) -}}
{{- end -}}

{{- define "redis-ha-secure.labels" -}}
app.kubernetes.io/name: redis-ha-secure
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- end -}}

{{/* Selector labels of the redis-ha server pods (set by the subchart). */}}
{{- define "redis-ha-secure.redisSelector" -}}
app: {{ include "redis-ha-secure.redisName" . }}
release: {{ .Release.Name }}
{{- end -}}

{{- define "redis-ha-secure.haproxySelector" -}}
app: {{ include "redis-ha-secure.redisName" . }}-haproxy
release: {{ .Release.Name }}
component: haproxy
{{- end -}}

{{/* Label that marks this release's own Job pods as Redis clients (NetworkPolicy). */}}
{{- define "redis-ha-secure.jobClientLabels" -}}
app.kubernetes.io/instance: {{ .Release.Name }}
redis-ha-secure/redis-client: "true"
{{- end -}}

{{- define "redis-ha-secure.username" -}}
{{- printf "%s.%s.%s" .prefix .namespace .serviceAccount -}}
{{- end -}}

{{- define "redis-ha-secure.credentialsSecret" -}}
{{- default (printf "redis-acl-%s" .serviceAccount) .credentialsSecret -}}
{{- end -}}

{{/*
Render the Redis ACL rules (without "user <name> reset on #<hash>") of one catalog entry.
Rules:
  keys:     read+write -> ~p   read -> %R~p   write -> %W~p     (p = keyPrefix + "*")
  channels: resetchannels &pattern ...
  commands: +@connection [+@read] [+@write] [+publish] [+subscribe +psubscribe +unsubscribe +punsubscribe]
            [+@scripting -script|flush -function|load|delete|flush|restore]
            -@dangerous -@admin -flushall -flushdb -swapdb -keys [-@scripting] <extra>
*/}}
{{- define "redis-ha-secure.appRedisRules" -}}
{{- $u := .user -}}
{{- $keys := list -}}
{{- $channels := list -}}
{{- $read := false -}}{{- $write := false -}}{{- $pub := false -}}{{- $sub := false -}}
{{- range $u.redis -}}
  {{- if .keyPrefix -}}
    {{- $r := has "read" .access -}}{{- $w := has "write" .access -}}
    {{- if and $r $w -}}{{- $keys = append $keys (printf "~%s*" .keyPrefix) -}}
    {{- else if $r -}}{{- $keys = append $keys (printf "%%R~%s*" .keyPrefix) -}}
    {{- else if $w -}}{{- $keys = append $keys (printf "%%W~%s*" .keyPrefix) -}}
    {{- end -}}
    {{- if $r -}}{{- $read = true -}}{{- end -}}
    {{- if $w -}}{{- $write = true -}}{{- end -}}
  {{- else if .channel -}}
    {{- $channels = append $channels (printf "&%s" .channel) -}}
    {{- if has "publish" .access -}}{{- $pub = true -}}{{- end -}}
    {{- if has "subscribe" .access -}}{{- $sub = true -}}{{- end -}}
  {{- end -}}
{{- end -}}
{{- $out := list "resetkeys" -}}
{{- $out = concat $out $keys (list "resetchannels") $channels (list "-@all" "+@connection") -}}
{{- if $read -}}{{- $out = append $out "+@read" -}}{{- end -}}
{{- if $write -}}{{- $out = append $out "+@write" -}}{{- end -}}
{{- if $pub -}}{{- $out = append $out "+publish" -}}{{- end -}}
{{- if $sub -}}{{- $out = concat $out (list "+subscribe" "+psubscribe" "+unsubscribe" "+punsubscribe") -}}{{- end -}}
{{- /* scripting: true grants Lua/functions *execution* (still key-restricted) but never the
       cross-tenant management commands. The base is -@all, so it must be granted explicitly. */ -}}
{{- if $u.scripting -}}{{- $out = concat $out (list "+@scripting" "-script|flush" "-function|load" "-function|delete" "-function|flush" "-function|restore") -}}{{- end -}}
{{- $out = concat $out (list "-@dangerous" "-@admin" "-flushall" "-flushdb" "-swapdb" "-keys") -}}
{{- if not $u.scripting -}}{{- $out = append $out "-@scripting" -}}{{- end -}}
{{- $out = concat $out (.extra | default list) ($u.extraRules | default list) -}}
{{- join " " $out -}}
{{- end -}}

{{/* Collapse YAML folded strings into single-spaced rule strings. */}}
{{- define "redis-ha-secure.oneLine" -}}
{{- regexReplaceAll "\\s+" (. | trim) " " -}}
{{- end -}}

{{/*
catalog.tsv consumed by files/acl-build.sh. TAB separated, one line per ACL user.
  infra <TAB> target(redis|sentinel) <TAB> username <TAB> vault identity ("-" = nopass) <TAB> rules
  fixed <TAB> target(redis) <TAB> username <TAB> #<sha256 of the password> <TAB> rules   (acl.devUser, DEV ONLY)
  app   <TAB> username <TAB> namespace <TAB> serviceAccount <TAB> legacyCredentialsSecret <TAB> legacyPwSecret <TAB> legacyPwKey <TAB> redisRules <TAB> sentinelRules
*/}}
{{- define "redis-ha-secure.catalog" -}}
{{- $r := .Values.acl.infraRules -}}
{{- $sentinelClients := eq (include "redis-ha-secure.sentinelClientAccess" .) "true" -}}
{{- $tab := "\t" -}}
{{- /* ---- Redis ---- */ -}}
{{ printf "infra%sredis%sdefault%s-%s%s" $tab $tab $tab $tab (include "redis-ha-secure.oneLine" $r.redisDefault) }}
{{ printf "infra%sredis%sacl-admin%sacl-admin%s%s" $tab $tab $tab $tab (include "redis-ha-secure.oneLine" $r.aclAdmin) }}
{{ printf "infra%sredis%sexporter-user%sexporter-user%s%s" $tab $tab $tab $tab (include "redis-ha-secure.oneLine" $r.exporterUser) }}
{{ printf "infra%sredis%sreplica-user%sreplica-user%s%s" $tab $tab $tab $tab (include "redis-ha-secure.oneLine" $r.replicaUser) }}
{{ printf "infra%sredis%ssentinel-user%ssentinel-user%s%s" $tab $tab $tab $tab (include "redis-ha-secure.oneLine" $r.sentinelUser) }}
{{- if .Values.dr.backup.enabled }}
{{ printf "infra%sredis%sbackup-user%sbackup-user%s%s" $tab $tab $tab $tab (include "redis-ha-secure.oneLine" $r.backupUser) }}
{{- end }}
{{- /* ---- Sentinel ---- */}}
{{ printf "infra%ssentinel%sdefault%s-%s%s" $tab $tab $tab $tab (include "redis-ha-secure.oneLine" $r.sentinelDefault) }}
{{ printf "infra%ssentinel%sacl-admin%sacl-admin%s%s" $tab $tab $tab $tab (include "redis-ha-secure.oneLine" $r.sentinelAclAdmin) }}
{{ printf "infra%ssentinel%ssentinel-peer%ssentinel-peer%s%s" $tab $tab $tab $tab (include "redis-ha-secure.oneLine" $r.sentinelPeer) }}
{{- /* ---- DEV ONLY: fixed-password human login (acl.devUser), Redis nodes only ---- */ -}}
{{- with .Values.acl.devUser }}{{- if .enabled }}
{{ printf "fixed%sredis%s%s%s#%s%s%s" $tab $tab (toString .username) $tab (sha256sum (toString .password)) $tab (include "redis-ha-secure.oneLine" .rules) }}
{{- end }}{{- end }}
{{- /* ---- Apps ---- */ -}}
{{- $root := . -}}
{{- range (include "redis-ha-secure.appUsers" . | fromJsonArray) }}
{{- $name := include "redis-ha-secure.username" (dict "prefix" $root.Values.acl.usernamePrefix "namespace" .namespace "serviceAccount" .serviceAccount) }}
{{- $cred := include "redis-ha-secure.credentialsSecret" . }}
{{- $pwName := "" }}{{- $pwKey := "password" }}
{{- if .passwordSecret }}{{- $pwName = .passwordSecret.name }}{{- $pwKey = .passwordSecret.key | default "password" }}{{- end }}
{{- $rules := include "redis-ha-secure.appRedisRules" (dict "user" . "extra" $root.Values.acl.appUserExtraRules) }}
{{- $srules := "-" }}
{{- if $sentinelClients }}{{- $srules = include "redis-ha-secure.oneLine" $root.Values.acl.sentinelClientRules }}{{- end }}
{{ printf "app%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s" $tab $name $tab .namespace $tab .serviceAccount $tab $cred $tab (default "-" $pwName) $tab $pwKey $tab $rules $tab $srules }}
{{- end }}
{{- /* ---- Dynamic instances: expanded by acl-build.sh for every live <prefix>-<ID> namespace ---- */ -}}
{{- range (include "redis-ha-secure.projectUsers" . | fromJson).dynamic }}
{{- $rules := include "redis-ha-secure.appRedisRules" (dict "user" . "extra" $root.Values.acl.appUserExtraRules) }}
{{- $srules := "-" }}
{{- if $sentinelClients }}{{- $srules = include "redis-ha-secure.oneLine" $root.Values.acl.sentinelClientRules }}{{- end }}
{{ printf "dyn%s%s%s%s%s%s%s%s%s%s" $tab .prefix $tab .service $tab $root.Values.acl.usernamePrefix $tab $rules $tab $srules }}
{{- end }}
{{- end -}}

{{/*
GitOps project files (the identity-manager gitops format), so one file per team drives both
Keycloak and Redis. Only roles.redis is read here; every other role belongs to Keycloak.
  projects.<p>.namespaces         plain names -> one ACL user per service (like aclUsers);
                                  "*" patterns are Keycloak-only and ignored here
  projects.<p>.dynamicNamespaces  [<prefix>] -> namespace <prefix>-<ID> with ServiceAccount
                                  <service>-<ID> (the SAME <ID>). acl-build expands them at
                                  runtime from the namespaces that exist.
  roles.redis                     [{keyPrefix|channel, access}, {scripting: true}]
Returns JSON {"static": [<aclUsers entries>], "dynamic": [{prefix, service, project, redis, scripting}]}
*/}}
{{- define "redis-ha-secure.projectUsers" -}}
{{- $static := list -}}{{- $dynamic := list -}}
{{- /* externalCatalog replaces projects as the source of app users (read at runtime) */ -}}
{{- $projects := .Values.projects | default dict -}}
{{- if (.Values.externalCatalog).enabled }}{{ $projects = dict }}{{ end -}}
{{- range $pn, $p := $projects -}}
  {{- if not (kindIs "map" $p) -}}{{- fail (printf "projects.%s: expected a map with namespaces / dynamicNamespaces / services" $pn) -}}{{- end -}}
  {{- range $k, $_ := $p -}}
    {{- if not (has $k (list "namespaces" "dynamicNamespaces" "services")) -}}{{- fail (printf "projects.%s: unknown key %q (allowed: namespaces, dynamicNamespaces, services)" $pn $k) -}}{{- end -}}
  {{- end -}}
  {{- range $svc := ($p.services | default list) -}}
    {{- if not (and (kindIs "map" $svc) $svc.name) -}}{{- fail (printf "projects.%s: services entries must be {name, roles}" $pn) -}}{{- end -}}
    {{- if and (kindIs "map" $svc.roles) (hasKey $svc.roles "redis") -}}
      {{- if not (kindIs "slice" $svc.roles.redis) -}}{{- fail (printf "projects.%s service %s: roles.redis must be a list" $pn $svc.name) -}}{{- end -}}
      {{- $rules := list -}}{{- $scripting := false -}}
      {{- range $g := $svc.roles.redis -}}
        {{- if and (kindIs "map" $g) (hasKey $g "scripting") -}}
          {{- if gt (len (omit $g "scripting")) 0 -}}{{- fail (printf "projects.%s service %s: a scripting entry takes no other keys" $pn $svc.name) -}}{{- end -}}
          {{- if eq (toString $g.scripting) "true" -}}{{- $scripting = true -}}{{- end -}}
        {{- else -}}
          {{- $rules = append $rules $g -}}
        {{- end -}}
      {{- end -}}
      {{- range $ns := ($p.namespaces | default list) -}}
        {{- if not (contains "*" (toString $ns)) -}}
          {{- $static = append $static (dict "namespace" $ns "serviceAccount" $svc.name "redis" $rules "scripting" $scripting "project" $pn) -}}
        {{- end -}}
      {{- end -}}
      {{- range $pre := ($p.dynamicNamespaces | default list) -}}
        {{- $dynamic = append $dynamic (dict "prefix" (toString $pre) "service" $svc.name "redis" $rules "scripting" $scripting "project" $pn) -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- dict "static" $static "dynamic" $dynamic | toJson -}}
{{- end -}}

{{/* Every static ACL user: aclUsers + the plain namespaces of projects. JSON array. */}}
{{- define "redis-ha-secure.appUsers" -}}
{{- concat (.Values.aclUsers | default list) (include "redis-ha-secure.projectUsers" . | fromJson).static | toJson -}}
{{- end -}}

{{/*
Templates of the network objects the ACL build step keeps in sync with the LIVE dynamic
instances (Helm cannot know them). NetworkPolicies and Linkerd policies are additive, so
these only ever ADD the dynamic clients next to the Helm-managed static ones.
  networkPolicy          spec.ingress[0].from    <- one namespaceSelector per instance namespace
  meshTLSAuthentication  spec.identityRefs       <- one ServiceAccount per instance
  authorizationPolicies  static (client-facing Servers -> the MeshTLSAuthentication)
JSON; null members when the feature is disabled.
*/}}
{{- define "redis-ha-secure.dynamicAccess" -}}
{{- $full := include "redis-ha-secure.fullname" . -}}
{{- $sub := index .Values "redis-ha" -}}
{{- $name := printf "%s-dynamic-clients" $full -}}
{{- $labels := dict "app.kubernetes.io/instance" .Release.Name "app.kubernetes.io/part-of" "redis-ha-secure" "app.kubernetes.io/managed-by" "redis-ha-secure-acl-build" -}}
{{- $meta := dict "name" $name "namespace" .Release.Namespace "labels" $labels -}}
{{- $out := dict "owner" (printf "%s-acl-scripts" $full) "networkPolicy" nil "meshTLSAuthentication" nil "authorizationPolicies" list -}}
{{- if .Values.networkPolicy.enabled -}}
  {{- $ports := list -}}
  {{- $selector := dict -}}
  {{- if $sub.haproxy.enabled -}}
    {{- $selector = include "redis-ha-secure.haproxySelector" . | fromYaml -}}
    {{- $ports = append $ports (int $sub.haproxy.containerPort) -}}
    {{- if $sub.haproxy.readOnly.enabled }}{{ $ports = append $ports (int $sub.haproxy.readOnly.port) }}{{ end -}}
  {{- else -}}
    {{- $selector = include "redis-ha-secure.redisSelector" . | fromYaml -}}
    {{- $ports = list (int $sub.redis.port) (int $sub.sentinel.port) -}}
  {{- end -}}
  {{- if .Values.linkerd.enabled }}{{ $ports = append $ports 4143 }}{{ end -}}
  {{- $portList := list -}}
  {{- range $ports }}{{ $portList = append $portList (dict "port" . "protocol" "TCP") }}{{ end -}}
  {{- $_ := set $out "networkPolicy" (dict "apiVersion" "networking.k8s.io/v1" "kind" "NetworkPolicy" "metadata" $meta
        "spec" (dict "podSelector" (dict "matchLabels" $selector) "policyTypes" (list "Ingress")
                     "ingress" (list (dict "from" list "ports" $portList)))) -}}
{{- end -}}
{{- if .Values.linkerd.enabled -}}
  {{- $pv := .Values.linkerd.policyApiVersion -}}
  {{- $_ := set $out "meshTLSAuthentication" (dict "apiVersion" $pv "kind" "MeshTLSAuthentication" "metadata" $meta "spec" (dict "identityRefs" list)) -}}
  {{- $servers := list -}}
  {{- if $sub.haproxy.enabled -}}
    {{- $servers = list (printf "%s-haproxy" $full) -}}
    {{- if $sub.haproxy.readOnly.enabled }}{{ $servers = append $servers (printf "%s-haproxy-ro" $full) }}{{ end -}}
  {{- else -}}
    {{- $servers = list (printf "%s-redis" $full) (printf "%s-sentinel" $full) -}}
  {{- end -}}
  {{- $aps := list -}}
  {{- range $servers -}}
    {{- $aps = append $aps (dict "apiVersion" $pv "kind" "AuthorizationPolicy"
          "metadata" (dict "name" (printf "%s-dynamic-clients" .) "namespace" $.Release.Namespace "labels" $labels)
          "spec" (dict "targetRef" (dict "group" "policy.linkerd.io" "kind" "Server" "name" .)
                       "requiredAuthenticationRefs" (list (dict "group" "policy.linkerd.io" "kind" "MeshTLSAuthentication" "name" $name)))) -}}
  {{- end -}}
  {{- $_ := set $out "authorizationPolicies" $aps -}}
{{- end -}}
{{- $out | toJson -}}
{{- end -}}

{{/* Legacy (chart 1.x) compatibility users, appended by the build Job only while the old
     infra Secret still exists. Same format as catalog.tsv. */}}
{{- define "redis-ha-secure.legacyCatalog" -}}
{{- $r := .Values.acl.infraRules -}}
{{- $tab := "\t" -}}
{{- if (index .Values "redis-ha").haproxy.enabled -}}
{{ printf "infra%sredis%shaproxy-user%s-%s%s" $tab $tab $tab $tab (include "redis-ha-secure.oneLine" $r.haproxyUser) }}
{{ printf "infra%ssentinel%shaproxy-user%s-%s%s" $tab $tab $tab $tab (include "redis-ha-secure.oneLine" $r.sentinelHaproxy) }}
{{- end }}
{{- end -}}

{{/* "true" when catalog users are created on the Sentinels (acl.sentinelClientAccess). */}}
{{- define "redis-ha-secure.sentinelClientAccess" -}}
{{- $v := toString .Values.acl.sentinelClientAccess -}}
{{- if eq $v "auto" -}}
{{- (not (index .Values "redis-ha").haproxy.enabled) | toString -}}
{{- else -}}
{{- (eq $v "true") | toString -}}
{{- end -}}
{{- end -}}

{{/* Infrastructure identities whose password lives in Vault (<kv.path>/infra/<identity>). */}}
{{- define "redis-ha-secure.infraIdentities" -}}
{{- $ids := list "acl-admin" "exporter-user" "replica-user" "sentinel-user" "sentinel-peer" -}}
{{- if .Values.dr.backup.enabled -}}{{- $ids = append $ids "backup-user" -}}{{- end -}}
{{- join "\n" $ids -}}
{{- end -}}

{{/* ============================ Vault ============================ */}}
{{/* Base path inside the KV v2 mount. */}}
{{- define "redis-ha-secure.vaultBase" -}}
{{- default (printf "%s_%s" .Release.Namespace .Release.Name) .Values.vault.kv.path | trimSuffix "/" -}}
{{- end -}}

{{- define "redis-ha-secure.vaultRolePrefix" -}}
{{- default (printf "redis-ha-secure-%s-%s" .Release.Namespace .Release.Name) .Values.vault.auth.rolePrefix -}}
{{- end -}}

{{/* KV v2 data path for a path relative to the base: (dict "root" $ "rel" "acl") */}}
{{- define "redis-ha-secure.vaultData" -}}
{{- printf "%s/data/%s/%s" .root.Values.vault.kv.mount (include "redis-ha-secure.vaultBase" .root) .rel -}}
{{- end -}}

{{/* consul-template snippet: one KV field, verbatim. (dict "root" $ "rel" "acl" "key" "users.acl") */}}
{{- define "redis-ha-secure.ctField" -}}
{{- printf `{{ with secret %q }}{{ index .Data.data %q }}{{ end }}` (include "redis-ha-secure.vaultData" .) .key -}}
{{- end -}}

{{/* consul-template snippet: optional field (empty file when absent). */}}
{{- define "redis-ha-secure.ctOptField" -}}
{{- printf `{{ with secret %q }}{{ with index .Data.data %q }}{{ . }}{{ end }}{{ end }}` (include "redis-ha-secure.vaultData" .) .key -}}
{{- end -}}

{{/* consul-template snippet: every RCLONE_* key of dr-storage as shell-quoted exports. */}}
{{- define "redis-ha-secure.ctRcloneEnv" -}}
{{- printf `{{ with secret %q }}{{ range $k, $v := .Data.data }}{{ if regexMatch "^RCLONE_[A-Z0-9_]+$" $k }}export {{ $k }}='{{ $v | replaceAll "'" "'\\''" }}'
{{ end }}{{ end }}{{ end }}` (include "redis-ha-secure.vaultData" (dict "root" .root "rel" "dr-storage")) -}}
{{- end -}}

{{/* consul-template snippet: redis_exporter password file. */}}
{{- define "redis-ha-secure.ctExporter" -}}
{{- $sub := index .root.Values "redis-ha" -}}
{{- printf `{{ with secret %q }}{"redis://localhost:%v": {{ .Data.data.password | toJSON }}}{{ end }}` (include "redis-ha-secure.vaultData" (dict "root" .root "rel" "infra/exporter-user")) $sub.redis.port -}}
{{- end -}}

{{/*
Vault Agent configuration (HCL) for the Vault Agent INJECTOR (vault.hashicorp.com/agent-configmap):
the injector mounts the ConfigMap at /vault/configs and runs config-init.hcl (init container,
exit_after_auth) and config.hcl (sidecar). It sets VAULT_ADDR / VAULT_CACERT itself, so there is
no `vault {}` block. The projected token volume (agent-service-account-token-volume-name) is
mounted at the injector's default path.
  (dict "root" $ "role" "<suffix>" "init" bool "templates" (list (dict "dest" .. "contents" .. ["exec" (list ..)])))
*/}}
{{- define "redis-ha-secure.vaultAgentConfig" -}}
{{- $v := .root.Values.vault -}}
auto_auth {
  method "kubernetes" {
    mount_path = {{ printf "auth/%s" $v.auth.mount | quote }}
{{- if $v.namespace }}
    namespace = {{ $v.namespace | quote }}
{{- end }}
    config = {
      role = {{ printf "%s-%s" (include "redis-ha-secure.vaultRolePrefix" .root) .role | quote }}
      token_path = "/var/run/secrets/vault.hashicorp.com/serviceaccount/token"
    }
  }
}
template_config {
  exit_on_retry_failure = true
  static_secret_render_interval = {{ $v.agent.renderInterval | quote }}
}
exit_after_auth = {{ .init | toString }}
{{- range .templates }}
template {
  destination = {{ .dest | quote }}
  perms = "0440"
  error_on_missing_key = true
  contents = {{ .contents | quote }}
{{- if and .exec (not $.init) }}
  exec {
    command = {{ toJson .exec }}
    timeout = "10s"
  }
{{- end }}
}
{{- end }}
{{- end -}}

{{/* data: of an injector ConfigMap: config.hcl (sidecar) + config-init.hcl (init).
     (dict "root" $ "role" "<suffix>" "templates" $list) */}}
{{- define "redis-ha-secure.vaultAgentConfigData" -}}
config-init.hcl: |
  {{- include "redis-ha-secure.vaultAgentConfig" (dict "root" .root "role" .role "init" true "templates" .templates) | nindent 2 }}
config.hcl: |
  {{- include "redis-ha-secure.vaultAgentConfig" (dict "root" .root "role" .role "init" false "templates" .templates) | nindent 2 }}
{{- end -}}

{{/* Files rendered into every Redis pod (/vault/secrets = acl.mountPath). */}}
{{- define "redis-ha-secure.redisPodTemplates" -}}
{{- $root := . -}}
{{- $dir := .Values.acl.mountPath -}}
{{- $t := list -}}
{{- range (list "users.acl" "sentinel-users.acl" "redis-infra.conf" "sentinel-infra.conf") -}}
{{- $t = append $t (dict "dest" (printf "%s/%s" $dir .) "contents" (include "redis-ha-secure.ctField" (dict "root" $root "rel" "acl" "key" .))) -}}
{{- end -}}
{{- $t = append $t (dict "dest" (printf "%s/exporter-password.json" $dir) "contents" (include "redis-ha-secure.ctExporter" (dict "root" $root)) "exec" (list "wget" "-q" "-O" "/dev/null" "http://127.0.0.1:9121/-/reload")) -}}
{{- if .Values.dr.restore.enabled -}}
{{- $t = append $t (dict "dest" (printf "%s/rclone.env" $dir) "contents" (include "redis-ha-secure.ctRcloneEnv" (dict "root" $root))) -}}
{{- end -}}
{{- toJson $t -}}
{{- end -}}

{{/* Files of the reload Job / drift CronJob / acl-apply (all in /vault/secrets). */}}
{{- define "redis-ha-secure.opsTemplates" -}}
{{- $root := . -}}
{{- $t := list -}}
{{- range (list "users.acl" "sentinel-users.acl" "redis-infra.conf" "sentinel-infra.conf") -}}
{{- $t = append $t (dict "dest" (printf "/vault/secrets/%s" .) "contents" (include "redis-ha-secure.ctField" (dict "root" $root "rel" "acl" "key" .))) -}}
{{- end -}}
{{- range $id, $file := dict "acl-admin" "acl-admin-password" "replica-user" "replica-password" "sentinel-user" "sentinel-user-password" "sentinel-peer" "sentinel-peer-password" -}}
{{- $t = append $t (dict "dest" (printf "/vault/secrets/%s" $file) "contents" (include "redis-ha-secure.ctField" (dict "root" $root "rel" (printf "infra/%s" $id) "key" "password"))) -}}
{{- end -}}
{{- $t = append $t (dict "dest" "/vault/secrets/acl-admin-password-previous" "contents" (include "redis-ha-secure.ctOptField" (dict "root" $root "rel" "infra/acl-admin" "key" "password-previous"))) -}}
{{- toJson $t -}}
{{- end -}}

{{/* Files of the DR backup Job. */}}
{{- define "redis-ha-secure.backupTemplates" -}}
{{- $t := list (dict "dest" "/vault/secrets/backup-password" "contents" (include "redis-ha-secure.ctField" (dict "root" . "rel" "infra/backup-user" "key" "password"))) -}}
{{- $t = append $t (dict "dest" "/vault/secrets/rclone.env" "contents" (include "redis-ha-secure.ctRcloneEnv" (dict "root" .))) -}}
{{- toJson $t -}}
{{- end -}}

{{/* Vault Agent Injector annotations for this chart's Jobs (init only).
     (dict "root" $ "configMap" "<name>") */}}
{{- define "redis-ha-secure.vaultJobAnnotations" -}}
{{- $a := .root.Values.vault.agent -}}
vault.hashicorp.com/agent-inject: "true"
vault.hashicorp.com/agent-pre-populate-only: "true"
vault.hashicorp.com/agent-init-first: "true"
vault.hashicorp.com/agent-configmap: {{ .configMap | quote }}
vault.hashicorp.com/agent-service-account-token-volume-name: vault-token
vault.hashicorp.com/agent-requests-cpu: {{ $a.resources.requests.cpu | quote }}
vault.hashicorp.com/agent-requests-mem: {{ $a.resources.requests.memory | quote }}
vault.hashicorp.com/agent-limits-cpu: {{ $a.resources.limits.cpu | quote }}
vault.hashicorp.com/agent-limits-mem: {{ $a.resources.limits.memory | quote }}
{{- end -}}

{{/* Projected ServiceAccount token with the Vault audience (Vault Kubernetes auth). */}}
{{- define "redis-ha-secure.vaultTokenVolume" -}}
- name: vault-token
  projected:
    sources:
      - serviceAccountToken:
          audience: {{ .Values.vault.auth.audience | quote }}
          path: token
          expirationSeconds: 3600
{{- end -}}

{{/* Image reference for images THIS chart renders: (dict "root" $ "image" .Values.jobs.kubectlImage)
     Registry: global.imageRegistry if set, else image.registry. */}}
{{- define "redis-ha-secure.image" -}}
{{- $reg := default .image.registry ((.root.Values.global).imageRegistry) | trimSuffix "/" -}}
{{- if $reg -}}{{ printf "%s/%s:%s" $reg .image.repository (toString .image.tag) }}{{- else -}}{{ printf "%s:%s" .image.repository (toString .image.tag) }}{{- end -}}
{{- end -}}

{{/* Unique sorted client namespaces derived from the catalog (+ extra). */}}
{{- define "redis-ha-secure.clientNamespaces" -}}
{{- $ns := list -}}
{{- range (include "redis-ha-secure.appUsers" . | fromJsonArray) }}{{- $ns = append $ns .namespace -}}{{- end -}}
{{- range .Values.networkPolicy.extraClientNamespaces }}{{- $ns = append $ns . -}}{{- end -}}
{{- $ns | uniq | sortAlpha | toJson -}}
{{- end -}}

{{/*
maxmemory for redis.conf. Called from the subchart's tpl'd customConfig, so "." is the
SUBCHART context (.Values = redis-ha values, .Values.global shared).
*/}}
{{- define "redis-ha-secure.maxmemory" -}}
{{- $v := toString (index .Values.redis.config "maxmemory") -}}
{{- if ne $v "auto" -}}
{{- $v -}}
{{- else -}}
{{- $limit := required "redis-ha.redis.resources.limits.memory is required when redis.config.maxmemory is auto" ((.Values.redis.resources).limits).memory -}}
{{- $mib := include "redis-ha-secure.toMiB" $limit | float64 -}}
{{- $pct := float64 (((.Values.global).redisSecure).maxmemoryPercent | default 70) -}}
{{- $mb := floor (divf (mulf $mib $pct) 100.0) -}}
{{- if ge $mb 1000.0 -}}{{- $mb = mulf (floor (divf $mb 100.0)) 100.0 -}}{{- end -}}
{{- printf "%dmb" (int64 $mb) -}}
{{- end -}}
{{- end -}}

{{/* Kubernetes quantity -> MiB (float, as string). */}}
{{- define "redis-ha-secure.toMiB" -}}
{{- $q := toString . -}}
{{- $m := regexFind "^[0-9.]+" $q -}}
{{- $unit := trimPrefix $m $q -}}
{{- $n := float64 $m -}}
{{- $f := dict "Ki" (divf 1.0 1024.0) "Mi" 1.0 "Gi" 1024.0 "Ti" 1048576.0 "k" (divf 1000.0 1048576.0) "M" (divf 1000000.0 1048576.0) "G" (divf 1000000000.0 1048576.0) "T" (divf 1000000000000.0 1048576.0) "" (divf 1.0 1048576.0) -}}
{{- if not (hasKey $f $unit) -}}{{- fail (printf "unsupported memory quantity %q" $q) -}}{{- end -}}
{{- mulf $n (get $f $unit) -}}
{{- end -}}

{{/* =========================== Validation =========================== */}}
{{- define "redis-ha-secure.validate" -}}
{{- $sub := index .Values "redis-ha" -}}
{{- if hasKey .Values.acl "phase" -}}{{- fail "acl.phase was removed in chart 2.x: credentials live in Vault and the dedicated infra users (former phase 2) are always used. Drop values-phase1/2.yaml (README 'Upgrading from 1.x')" -}}{{- end -}}
{{- if hasKey .Values "infraCredentials" -}}{{- fail "infraCredentials was removed in chart 2.x: passwords live in Vault (<vault.kv.path>/infra/<identity>). Old Secrets are imported automatically (vault.legacy)" -}}{{- end -}}
{{- if hasKey .Values "migration" -}}{{- fail "migration.* (RedisShake live migration) was removed: this chart is installed fresh" -}}{{- end -}}
{{- if hasKey .Values "monitoring" -}}{{- fail "monitoring.* (Prometheus Operator PodMonitor/PrometheusRule) was removed. Scrape the exporter with annotations (values-edot.yaml) or your own monitors" -}}{{- end -}}
{{- if hasKey .Values "openshift" -}}{{- fail "openshift.* moved to global.openshift.*" -}}{{- end -}}

{{- /* Vault */ -}}
{{- $v := .Values.vault -}}
{{- if not (regexMatch "^https?://" (toString $v.address)) -}}{{- fail "vault.address is required (http(s) URL): the ACL build Job writes the generated passwords and ACL files through the Vault API" -}}{{- end -}}
{{- if not (and $v.kv.mount $v.auth.mount $v.auth.audience $v.agent.configMapName) -}}{{- fail "vault.kv.mount, vault.auth.mount, vault.auth.audience and vault.agent.configMapName are required" -}}{{- end -}}
{{- if or (hasPrefix "/" (toString $v.kv.path)) (contains ".." (toString $v.kv.path)) -}}{{- fail "vault.kv.path must be relative (no leading /, no ..)" -}}{{- end -}}

{{- /* subchart auth: off. The subchart can only take its password from a Kubernetes Secret. */ -}}
{{- /* The only exception: step 1 of the upgrade from 1.x (values-vault-migration.yaml), which
       references the EXISTING 1.x infra Secret until step 2 removes the reference. */ -}}
{{- $lgs := .Values.vault.legacy.infraSecret -}}
{{- if or $sub.auth $sub.sentinel.auth -}}
{{- if not (and $sub.auth $sub.sentinel.auth (eq (tpl (toString $sub.existingSecret) .) $lgs) (eq (tpl (toString $sub.sentinel.existingSecret) .) $lgs) .Values.vault.legacy.import) -}}
{{- fail (printf "redis-ha.auth / redis-ha.sentinel.auth must be false: the subchart reads its password only from a Kubernetes Secret, which this chart never uses (its scripts run as the password-less, probe-only `default`). Only values-vault-migration.yaml (upgrade from 1.x, step 1) may set them, referencing the existing 1.x Secret %q" $lgs) -}}
{{- end -}}
{{- end -}}

{{- /* ACL / include wiring in the custom configs */ -}}
{{- $rc := toString $sub.redis.customConfig -}}
{{- $sc := toString $sub.sentinel.customConfig -}}
{{- $mp := .Values.acl.mountPath -}}
{{- if not (contains (printf "aclfile %s/users.acl" $mp) $rc) -}}{{- fail (printf "redis-ha.redis.customConfig must contain 'aclfile %s/users.acl'" $mp) -}}{{- end -}}
{{- if not (contains (printf "include %s/redis-infra.conf" $mp) $rc) -}}{{- fail (printf "redis-ha.redis.customConfig must contain 'include %s/redis-infra.conf'" $mp) -}}{{- end -}}
{{- if not (contains (printf "aclfile %s/sentinel-users.acl" $mp) $sc) -}}{{- fail (printf "redis-ha.sentinel.customConfig must contain 'aclfile %s/sentinel-users.acl'" $mp) -}}{{- end -}}
{{- if not (contains (printf "include %s/sentinel-infra.conf" $mp) $sc) -}}{{- fail (printf "redis-ha.sentinel.customConfig must contain 'include %s/sentinel-infra.conf'" $mp) -}}{{- end -}}
{{- if regexMatch "(?m)^\\s*(requirepass|masterauth|masteruser)\\s" $rc -}}{{- fail "redis-ha.redis.customConfig must not set requirepass/masterauth/masteruser (aclfile + redis-infra.conf own them)" -}}{{- end -}}
{{- if regexMatch "(?m)^\\s*requirepass\\s" $sc -}}{{- fail "redis-ha.sentinel.customConfig must not set requirepass (sentinel-users.acl owns users)" -}}{{- end -}}
{{- range (list $rc $sc) -}}
{{- if not (regexMatch "(?m)^\\s*protected-mode no\\s*$" .) -}}{{- fail "redis-ha.redis/sentinel.customConfig must set 'protected-mode no': with the password-less `default` user, protected mode refuses every non-loopback connection" -}}{{- end -}}
{{- end -}}

{{- /* Vault Agent Injector wiring of the Redis pods (subchart values are not templated) */ -}}
{{- $pa := $sub.redis.podAnnotations | default dict -}}
{{- if ne (toString (index $pa "vault.hashicorp.com/agent-inject")) "true" -}}{{- fail "redis-ha.redis.podAnnotations must set vault.hashicorp.com/agent-inject: \"true\" (the Vault Agent Injector renders the ACL files)" -}}{{- end -}}
{{- if ne (toString (index $pa "vault.hashicorp.com/agent-configmap")) (toString $v.agent.configMapName) -}}{{- fail (printf "redis-ha.redis.podAnnotations[vault.hashicorp.com/agent-configmap] must be %q (vault.agent.configMapName)" $v.agent.configMapName) -}}{{- end -}}
{{- if ne (toString (index $pa "vault.hashicorp.com/agent-init-first")) "true" -}}{{- fail "redis-ha.redis.podAnnotations must set vault.hashicorp.com/agent-init-first: \"true\" (the DR restore init containers need the rendered files)" -}}{{- end -}}
{{- with (index $pa "vault.hashicorp.com/secret-volume-path") -}}{{- if ne (toString .) (toString $.Values.acl.mountPath) -}}{{- fail "vault.hashicorp.com/secret-volume-path must equal acl.mountPath" -}}{{- end -}}{{- end -}}
{{- if and (not (index $pa "vault.hashicorp.com/secret-volume-path")) (ne (toString .Values.acl.mountPath) "/vault/secrets") -}}{{- fail "acl.mountPath must be /vault/secrets (the injector's default secret-volume-path) unless vault.hashicorp.com/secret-volume-path says otherwise" -}}{{- end -}}
{{- $tv := toString (index $pa "vault.hashicorp.com/agent-service-account-token-volume-name") -}}
{{- $aud := "" -}}
{{- range $sub.extraVolumes -}}{{- if eq (toString .name) $tv -}}{{- range ((.projected | default dict).sources | default list) -}}{{- if .serviceAccountToken -}}{{- $aud = toString .serviceAccountToken.audience -}}{{- end -}}{{- end -}}{{- end -}}{{- end -}}
{{- if or (not $tv) (ne $aud (toString $v.auth.audience)) -}}{{- fail (printf "redis-ha.redis.podAnnotations[vault.hashicorp.com/agent-service-account-token-volume-name] must name a redis-ha.extraVolumes projected serviceAccountToken with audience %q (vault.auth.audience)" $v.auth.audience) -}}{{- end -}}
{{- if .Values.linkerd.enabled -}}
{{- $vport := regexReplaceAll "^https?://[^/:]+:?([0-9]*).*$" (toString $v.address) "${1}" | default (ternary "443" "80" (hasPrefix "https" (toString $v.address))) -}}
{{- range (list (dict "where" "redis-ha.redis.podAnnotations" "a" $pa) (dict "where" "jobs.podAnnotations" "a" (.Values.jobs.podAnnotations | default dict))) -}}
{{- if not (has $vport (splitList "," (toString (index .a "config.linkerd.io/skip-outbound-ports")))) -}}{{- fail (printf "%s[config.linkerd.io/skip-outbound-ports] must list the Vault port %s: the injected vault-agent-init runs before the Linkerd proxy" .where $vport) -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- /* NetworkPolicy egress must reach the namespace vault.address points to. Otherwise the injected
     Vault Agents are blocked once the policy is programmed: k3s (kube-router) REJECTs, so they log
     "connection refused" while Vault is healthy; vault-agent-init may still pass in the start-up window. */ -}}
{{- if and .Values.networkPolicy.enabled .Values.networkPolicy.egress.enabled (regexMatch "^https?://[^./:]+\\.[^./:]+\\.svc([.:/]|$)" (toString $v.address)) -}}
{{- $vns := regexReplaceAll "^https?://[^./:]+\\.([^./:]+)\\.svc.*$" (toString $v.address) "${1}" -}}
{{- $peers := .Values.networkPolicy.egress.vault | default list -}}
{{- $pinned := list -}}{{- $open := false -}}
{{- range $peers -}}
{{- $n := "" -}}
{{- if and (kindIs "map" .) (not .ipBlock) (not .podSelector) -}}{{- $n = toString (get (((.namespaceSelector | default dict).matchLabels) | default dict) "kubernetes.io/metadata.name") -}}{{- end -}}
{{- if $n -}}{{- $pinned = append $pinned $n -}}{{- else -}}{{- $open = true -}}{{- end -}}
{{- end -}}
{{- if and $peers (not $open) (not (has $vns $pinned)) -}}{{- fail (printf "networkPolicy.egress.vault allows only namespace(s) %s, but vault.address points to namespace %q: the Redis pods' Vault Agents would be blocked (k3s: \"connection refused\", other CNIs: timeout). Set networkPolicy.egress.vault: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: %s}}}]" (join "," $pinned) $vns $vns) -}}{{- end -}}
{{- end -}}
{{- $ctrs := list -}}{{- range ($sub.extraContainers | default list) -}}{{- $ctrs = append $ctrs (toString .name) -}}{{- end -}}
{{- if not (has "acl-watch" $ctrs) -}}{{- fail "redis-ha.extraContainers must contain acl-watch (reports the rendered revision to the reload Job)" -}}{{- end -}}

{{- /* Air gap: every image must come from global.imageRegistry when it is set */ -}}
{{- with ((.Values.global).imageRegistry) -}}
{{- $reg := printf "%s/" (trimSuffix "/" .) -}}
{{- $imgs := dict "redis-ha.image.repository" $sub.image.repository "redis-ha.configmapTest.image.repository (helm test)" $sub.configmapTest.image.repository -}}
{{- if $sub.haproxy.enabled -}}{{- $_ := set $imgs "redis-ha.haproxy.image.repository" $sub.haproxy.image.repository -}}{{- end -}}
{{- if $sub.sysctlImage.enabled -}}{{- $_ := set $imgs "redis-ha.sysctlImage.registry" (printf "%s/" $sub.sysctlImage.registry) -}}{{- end -}}
{{- if $sub.exporter.enabled -}}{{- $_ := set $imgs "redis-ha.exporter.image" $sub.exporter.image -}}{{- end -}}
{{- range ($sub.extraContainers | default list) -}}{{- $_ := set $imgs (printf "redis-ha.extraContainers[%s].image" .name) .image -}}{{- end -}}
{{- range ($sub.extraInitContainers | default list) -}}{{- $_ := set $imgs (printf "redis-ha.extraInitContainers[%s].image" .name) .image -}}{{- end -}}
{{- range $key, $img := $imgs -}}
{{- if not (hasPrefix $reg (toString $img)) -}}{{- fail (printf "global.imageRegistry is %q but %s is %q. The subchart does not template images: set it to %s... (see images.txt)" (trimSuffix "/" $reg) $key $img $reg) -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- range concat ($sub.extraInitContainers | default list) ($sub.extraContainers | default list) -}}
{{- range (.env | default list) -}}{{- if and .valueFrom .valueFrom.secretKeyRef -}}{{- fail "redis-ha extra containers must not reference Kubernetes Secrets (secretKeyRef): credentials come from Vault" -}}{{- end -}}{{- end -}}
{{- range (.envFrom | default list) -}}{{- if .secretRef -}}{{- fail "redis-ha extra containers must not reference Kubernetes Secrets (envFrom secretRef): credentials come from Vault" -}}{{- end -}}{{- end -}}
{{- end -}}

{{- /* rename-command must never hit what Sentinel / probes / reload need */ -}}
{{- $protected := list "CONFIG" "SLAVEOF" "REPLICAOF" "CLIENT" "INFO" "PING" "ROLE" "PUBLISH" "SUBSCRIBE" "MULTI" "EXEC" "SCRIPT" "ACL" "SHUTDOWN" "PSYNC" "REPLCONF" "AUTH" -}}
{{- range $sub.redis.disableCommands -}}
{{- if has (upper .) $protected -}}{{- fail (printf "redis-ha.redis.disableCommands must not rename %s (needed by Sentinel/replication/probes/ACL reload). Use ACLs instead." .) -}}{{- end -}}
{{- end -}}

{{- /* memory: requests == limits */ -}}
{{- $res := $sub.redis.resources | default dict -}}
{{- $req := (($res.requests).memory) -}}{{- $lim := (($res.limits).memory) -}}
{{- if or (not $req) (not $lim) -}}{{- fail "redis-ha.redis.resources.requests.memory and limits.memory are required" -}}{{- end -}}
{{- if ne (include "redis-ha-secure.toMiB" $req) (include "redis-ha-secure.toMiB" $lim) -}}{{- fail "redis-ha.redis.resources: memory requests must equal limits" -}}{{- end -}}

{{- /* Sentinel quorum must be a majority */ -}}
{{- $replicas := int $sub.replicas -}}
{{- if or (lt (int $sub.sentinel.quorum) (add1 (div $replicas 2))) (gt (int $sub.sentinel.quorum) $replicas) -}}{{- fail "redis-ha.sentinel.quorum must be a majority of redis-ha.replicas" -}}{{- end -}}

{{- /* Linkerd injection must match the policy resources */ -}}
{{- if .Values.linkerd.enabled -}}
{{- $pa := $sub.redis.podAnnotations | default dict -}}
{{- if ne (toString (index $pa "linkerd.io/inject")) "enabled" -}}{{- fail "linkerd.enabled requires redis-ha.redis.podAnnotations[linkerd.io/inject]=enabled" -}}{{- end -}}
{{- $op := splitList "," (toString (index $pa "config.linkerd.io/opaque-ports")) -}}
{{- if not (and (has (toString $sub.redis.port) $op) (has (toString $sub.sentinel.port) $op)) -}}{{- fail "config.linkerd.io/opaque-ports must list BOTH the redis and sentinel ports (the annotation replaces the default list)" -}}{{- end -}}
{{- end -}}

{{- /* HAProxy: require the hardened custom config (the built-in one needs $AUTH from a Secret) */ -}}
{{- if $sub.haproxy.enabled -}}
{{- $hc := toString $sub.haproxy.customConfig -}}
{{- range (list "on-marked-down shutdown-sessions" "init-state down" "tcp-request content reject") -}}
{{- if not (contains . $hc) -}}{{- fail (printf "redis-ha.haproxy.enabled requires the hardened haproxy.customConfig from values.yaml (missing %q)" .) -}}{{- end -}}
{{- end -}}
{{- if and (contains "${AUTH}" $hc) (not (contains "if .Values.auth" $hc)) -}}{{- fail "redis-ha.haproxy.customConfig must not use ${AUTH} (outside the 1.x upgrade step): HAProxy holds no credential, health checks run as the probe-only `default`" -}}{{- end -}}
{{- if ne (toString $sub.haproxy.service.type) "ClusterIP" -}}{{- fail "HAProxy must not be exposed outside the cluster (service.type ClusterIP)" -}}{{- end -}}
{{- if $sub.haproxy.tls.enabled -}}{{- fail "redis-ha.haproxy.tls is not supported by this wrapper (Linkerd provides mTLS)" -}}{{- end -}}
{{- $hs := ((.Values.global).redisSecure).haproxy | default dict -}}
{{- $maxclients := int (index $sub.redis.config "maxclients" | default 10000) -}}
{{- $need := add (mul (int $sub.haproxy.replicas) (int ($hs.maxconn | default 3000))) 500 -}}
{{- if gt $need $maxclients -}}{{- fail (printf "redis maxclients (%d) must be >= haproxy.replicas * global.redisSecure.haproxy.maxconn + 500 (= %d): every HAProxy may open maxconn connections to the master" $maxclients $need) -}}{{- end -}}
{{- if lt (int $sub.haproxy.checkFall) 2 -}}{{- fail "redis-ha.haproxy.checkFall must be >= 2 (with on-marked-down shutdown-sessions a single slow check would drop every client connection)" -}}{{- end -}}
{{- if .Values.linkerd.enabled -}}
{{- $hpa := $sub.haproxy.podAnnotations | default dict -}}
{{- if ne (toString (index $hpa "linkerd.io/inject")) "enabled" -}}{{- fail "linkerd.enabled requires redis-ha.haproxy.podAnnotations[linkerd.io/inject]=enabled" -}}{{- end -}}
{{- if not (has (toString $sub.haproxy.containerPort) (splitList "," (toString (index $hpa "config.linkerd.io/opaque-ports")))) -}}{{- fail "redis-ha.haproxy.podAnnotations[config.linkerd.io/opaque-ports] must list haproxy.containerPort" -}}{{- end -}}
{{- end -}}
{{- end -}}

{{- if not (has (toString .Values.acl.sentinelClientAccess) (list "auto" "true" "false")) -}}{{- fail "acl.sentinelClientAccess must be auto, true or false" -}}{{- end -}}

{{- /* OpenShift */ -}}
{{- if .Values.global.openshift.enabled -}}
{{- $adapt := toString ((((.Values.global).compatibility).openshift).adaptSecurityContext | default "auto") -}}
{{- if and .Values.linkerd.enabled (ne $adapt "disabled") -}}{{- fail "openshift + Linkerd: set global.compatibility.openshift.adaptSecurityContext=disabled. Meshed pods run under nonroot-v2 (proxy UID 2102), which assigns no UID: the chart's fixed non-root UIDs must be kept, or images that default to root fail runAsNonRoot" -}}{{- end -}}
{{- if .Values.linkerd.enabled -}}
{{- if not $sub.securityContext.runAsUser -}}{{- fail "openshift + Linkerd (nonroot-v2): redis-ha.securityContext.runAsUser must be a fixed non-root UID" -}}{{- end -}}
{{- if not .Values.jobs.podSecurityContext.runAsUser -}}{{- fail "openshift + Linkerd (nonroot-v2): jobs.podSecurityContext.runAsUser must be a fixed non-root UID" -}}{{- end -}}
{{- end -}}
{{- if and .Values.networkPolicy.enabled .Values.networkPolicy.egress.enabled (not (has "5353" (toStrings (.Values.networkPolicy.egress.dnsPorts | default list)))) -}}{{- fail "openshift: OpenShift DNS pods listen on 5353. Add it to networkPolicy.egress.dnsPorts (values-openshift.yaml) or every pod loses DNS" -}}{{- end -}}
{{- end -}}
{{- /* Disaster recovery */ -}}
{{- $dr := .Values.dr -}}
{{- if or $dr.backup.enabled $dr.restore.enabled -}}
{{- if not $dr.storage.remote -}}{{- fail "dr.storage.remote is required (rclone remote:path, e.g. s3:bucket/redis/prod)" -}}{{- end -}}
{{- end -}}
{{- if $dr.backup.enabled -}}
{{- if not (has (toString $dr.backup.source) (list "replica" "any")) -}}{{- fail "dr.backup.source must be replica or any" -}}{{- end -}}
{{- if lt (int $dr.backup.retention.keepLast) 1 -}}{{- fail "dr.backup.retention.keepLast must be >= 1" -}}{{- end -}}
{{- end -}}
{{- $drInit := list -}}
{{- range ($sub.extraInitContainers | default list) -}}
{{- if hasPrefix "dr-restore-" (toString .name) -}}
{{- $drInit = append $drInit .name -}}
{{- $cmRef := false -}}
{{- range (.envFrom | default list) -}}{{- if and .configMapRef (eq (toString .configMapRef.name) $dr.restore.configMapName) -}}{{- $cmRef = true -}}{{- end -}}{{- end -}}
{{- if not $cmRef -}}{{- fail (printf "redis-ha.extraInitContainers[%s] must use envFrom configMapRef %q (dr.restore.configMapName)" .name $dr.restore.configMapName) -}}{{- end -}}
{{- if and (eq (toString .name) "dr-restore-install") (ne (toString .image) (printf "%s:%s" $sub.image.repository $sub.image.tag)) -}}{{- fail (printf "dr-restore-install image must equal redis-ha.image (%s:%s)" $sub.image.repository $sub.image.tag) -}}{{- end -}}

{{- end -}}
{{- end -}}
{{- if $dr.restore.enabled -}}
{{- if not (regexMatch "^[0-9]{8}T[0-9]{6}Z$" (toString $dr.restore.backupId)) -}}{{- fail "dr.restore.backupId must be an explicit backup id like 20261111T101500Z (see <remote>/LATEST). 'latest' is not allowed: every pod must restore the same backup" -}}{{- end -}}
{{- if not (and (has "dr-restore-fetch" $drInit) (has "dr-restore-install" $drInit)) -}}{{- fail "dr.restore.enabled requires the dr-restore-fetch and dr-restore-install init containers (use values-dr-restore.yaml)" -}}{{- end -}}
{{- else if $drInit -}}
{{- fail "redis-ha.extraInitContainers contains dr-restore-* init containers but dr.restore.enabled is false (their ConfigMap would not exist)" -}}
{{- end -}}

{{- /* acl.devUser (DEV ONLY): one word, not an infra or catalog username, a password,
     and rules that can neither change the login nor reach Sentinel's hello channel */ -}}
{{- with .Values.acl.devUser -}}{{- if .enabled -}}
{{- $du := toString .username -}}
{{- if not (regexMatch "^[A-Za-z][A-Za-z0-9._-]{0,63}$" $du) -}}{{- fail (printf "acl.devUser.username %q: one word (letters, digits, . _ -), starting with a letter" $du) -}}{{- end -}}
{{- if has $du (list "default" "acl-admin" "acl-revision" "exporter-user" "replica-user" "sentinel-user" "sentinel-peer" "backup-user" "haproxy-user") -}}{{- fail (printf "acl.devUser.username %q is reserved for an infrastructure user" $du) -}}{{- end -}}
{{- if hasPrefix (printf "%s." $.Values.acl.usernamePrefix) $du -}}{{- fail (printf "acl.devUser.username %q: the prefix %s. is reserved for catalog (ServiceAccount) users" $du $.Values.acl.usernamePrefix) -}}{{- end -}}
{{- if not (toString .password) -}}{{- fail "acl.devUser.enabled requires acl.devUser.password (DEV ONLY: it is stored in the values)" -}}{{- end -}}
{{- range (splitList " " (include "redis-ha-secure.oneLine" .rules)) -}}
{{- if or (has . (list "on" "off" "nopass" "resetpass" "reset" "allchannels")) (regexMatch "^[><#!]" .) -}}{{- fail (printf "acl.devUser.rules: token %q is not allowed (the chart sets the password and on/off; no allchannels)" .) -}}{{- end -}}
{{- if and (hasPrefix "&" .) (not (regexMatch "^&[A-Za-z0-9]" .)) -}}{{- fail (printf "acl.devUser.rules: channel %q must start with a letter/digit (it could match __sentinel__:hello)" .) -}}{{- end -}}
{{- end -}}
{{- end -}}{{- end -}}
{{- /* Catalog */ -}}
{{- $seen := dict -}}
{{- range $i, $u := (include "redis-ha-secure.appUsers" . | fromJsonArray) -}}
{{- $where := printf "aclUsers[%d]" $i -}}
{{- if $u.project -}}{{- $where = printf "projects.%s service %s" $u.project $u.serviceAccount -}}{{- end -}}
{{- if not (and $u.namespace $u.serviceAccount) -}}{{- fail (printf "%s: namespace and serviceAccount are required" $where) -}}{{- end -}}
{{- if contains "*" $u.namespace -}}{{- fail (printf "%s: wildcard namespace %q cannot be expressed in Redis ACLs. List every concrete namespace, or use projects.<p>.dynamicNamespaces (see README 'Dynamic namespaces')" $where $u.namespace) -}}{{- end -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$" $u.namespace) -}}{{- fail (printf "%s: invalid namespace %q" $where $u.namespace) -}}{{- end -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$" $u.serviceAccount) -}}{{- fail (printf "%s: invalid serviceAccount %q" $where $u.serviceAccount) -}}{{- end -}}
{{- $key := printf "%s/%s" $u.namespace $u.serviceAccount -}}
{{- if hasKey $seen $key -}}{{- fail (printf "%s: duplicate Redis user %s (declared twice in aclUsers / projects)" $where $key) -}}{{- end -}}
{{- $_ := set $seen $key true -}}
{{- if not $u.redis -}}{{- fail (printf "%s (%s): at least one redis rule is required" $where $key) -}}{{- end -}}
{{- if $u.passwordSecret -}}{{- if not $u.passwordSecret.name -}}{{- fail (printf "%s: passwordSecret.name is required" $where) -}}{{- end -}}{{- end -}}
{{- include "redis-ha-secure.validateRedisRules" (dict "key" $key "rules" $u.redis) -}}
{{- range $u.extraRules -}}{{- if regexMatch "\\s|\\t" . -}}{{- fail (printf "%s: extraRules entries must be single ACL tokens" $key) -}}{{- end -}}{{- end -}}
{{- end -}}
{{- /* Dynamic namespaces: <prefix>-<ID> / <service>-<ID> */ -}}
{{- if .Values.externalCatalog.enabled -}}
{{- if not (regexMatch "^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$" (toString .Values.externalCatalog.kvPath)) -}}{{- fail "externalCatalog.kvPath must be a KV path like identity-manager/redis/catalog (relative to vault.kv.mount)" -}}{{- end -}}
{{- end -}}
{{- $prefixes := list -}}{{- $dynSeen := dict -}}
{{- range $d := (include "redis-ha-secure.projectUsers" . | fromJson).dynamic -}}
{{- $where := printf "projects.%s dynamicNamespaces %q service %s" $d.project $d.prefix $d.service -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]{0,59}[a-z0-9])?$" $d.prefix) -}}{{- fail (printf "%s: the prefix must be a DNS label without the trailing -<ID> (e.g. \"orders\" for orders-<ID>)" $where) -}}{{- end -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$" $d.service) -}}{{- fail (printf "%s: invalid service name" $where) -}}{{- end -}}
{{- $k := printf "%s/%s" $d.prefix $d.service -}}
{{- if hasKey $dynSeen $k -}}{{- fail (printf "%s: declared twice (also in projects.%s)" $where (get $dynSeen $k)) -}}{{- end -}}
{{- $_ := set $dynSeen $k $d.project -}}
{{- if not $d.redis -}}{{- fail (printf "%s: at least one redis rule is required" $where) -}}{{- end -}}
{{- include "redis-ha-secure.validateRedisRules" (dict "key" $where "rules" $d.redis) -}}
{{- if not (has $d.prefix $prefixes) -}}{{- $prefixes = append $prefixes $d.prefix -}}{{- end -}}
{{- end -}}
{{- /* orders and orders-api would both claim namespace orders-api-x7k2p */ -}}
{{- range $a := $prefixes -}}{{- range $b := $prefixes -}}
{{- if and (ne $a $b) (hasPrefix (printf "%s-" $a) (printf "%s-" $b)) -}}
{{- fail (printf "projects dynamicNamespaces: prefixes %q and %q overlap (namespace %s-<ID> could belong to either)" $a $b $b) -}}
{{- end -}}
{{- end -}}{{- end -}}
{{- end -}}

{{/* (dict "key" <context> "rules" <redis rules>) */}}
{{- define "redis-ha-secure.validateRedisRules" -}}
{{- $key := .key -}}
{{- range .rules -}}
  {{- if not (kindIs "map" .) -}}{{- fail (printf "%s: every redis rule must be a map {keyPrefix|channel, access}" $key) -}}{{- end -}}
  {{- range $k, $_ := . -}}{{- if not (has $k (list "keyPrefix" "channel" "access")) -}}{{- fail (printf "%s: unknown redis rule key %q (allowed: keyPrefix, channel, access, or a separate {scripting: true})" $key $k) -}}{{- end -}}{{- end -}}
  {{- if and .keyPrefix .channel -}}{{- fail (printf "%s: a rule has either keyPrefix or channel, not both" $key) -}}{{- end -}}
  {{- if not .access -}}{{- fail (printf "%s: access is required on every rule" $key) -}}{{- end -}}
  {{- if .keyPrefix -}}
    {{- /* Redis glob: * and ? are allowed after a literal first character (never a bare "*"); the chart appends "*" */ -}}
    {{- if not (regexMatch "^[A-Za-z0-9][A-Za-z0-9:._{}/@*?-]*$" (toString .keyPrefix)) -}}{{- fail (printf "%s: invalid keyPrefix %q (start with a letter/digit; then letters, digits, :._{}/@- and the wildcards * ?)" $key .keyPrefix) -}}{{- end -}}
    {{- range .access -}}{{- if not (has . (list "read" "write")) -}}{{- fail (printf "%s: keyPrefix access must be read/write, got %q" $key .) -}}{{- end -}}{{- end -}}
  {{- else if .channel -}}
    {{- if not (regexMatch "^[A-Za-z0-9][A-Za-z0-9:._{}/@*?-]*$" (toString .channel)) -}}{{- fail (printf "%s: invalid channel %q (must start with a letter/digit, so it can never match __sentinel__:hello)" $key .channel) -}}{{- end -}}
    {{- range .access -}}{{- if not (has . (list "publish" "subscribe")) -}}{{- fail (printf "%s: channel access must be publish/subscribe, got %q" $key .) -}}{{- end -}}{{- end -}}
  {{- else -}}
    {{- fail (printf "%s: every redis rule needs keyPrefix or channel" $key) -}}
  {{- end -}}
{{- end -}}
{{- end -}}
