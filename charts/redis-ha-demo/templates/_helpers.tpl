{{- define "demo.redisFullname" -}}
{{- printf "%s-redis-ha" .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "demo.labels" -}}
app.kubernetes.io/part-of: redis-ha-demo
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{- define "demo.podSecurityContext" -}}
runAsNonRoot: true
runAsUser: 65532
runAsGroup: 65532
fsGroup: 65532
# the injected Vault Agent writes the credentials as 100:1000, mode 0440
supplementalGroups: [1000]
seccompProfile: { type: RuntimeDefault }
{{- end -}}

{{- define "demo.containerSecurityContext" -}}
runAsNonRoot: true
readOnlyRootFilesystem: true
allowPrivilegeEscalation: false
capabilities: { drop: [ALL] }
seccompProfile: { type: RuntimeDefault }
{{- end -}}

{{- define "demo.validate" -}}
{{- if ne .Release.Namespace .Values.demo.namespace -}}
{{- fail (printf "install the demo into namespace %q (demo.namespace): the catalog users are bound to it" .Values.demo.namespace) -}}
{{- end -}}
{{- $sec := dict "Values" (include "demo.projectValues" . | fromJson) -}}
{{- $users := include "redis-ha-secure.appUsers" $sec | fromJsonArray -}}
{{- range $users -}}
{{- if ne .namespace $.Values.demo.namespace -}}{{- fail (printf "every static demo identity must use demo.namespace (%s), got %s/%s" $.Values.demo.namespace .namespace .serviceAccount) -}}{{- end -}}
{{- end -}}
{{- $have := list -}}{{- range $users }}{{ $have = append $have .serviceAccount }}{{ end -}}
{{- range list "orders-api" "report-reader" -}}
{{- if not (has . $have) -}}{{- fail (printf "no Redis identity for %s/%s: pass the GitOps project file (identity-manager gitops/redis-demo.yaml) under redis-ha-secure.projects, e.g. with demo/run-demo.sh up" $.Values.demo.namespace .) -}}{{- end -}}
{{- end -}}
{{- if ne (printf "%s-redis-ha" .Release.Name) (include "demo.redisFullname" .) -}}{{- fail "release name too long" -}}{{- end -}}
{{- end -}}

{{/* The redis-ha-secure values as the demo sees them: the GitOps projects are read even with
     externalCatalog (Redis then takes the users from Vault, the dashboard still needs the list). */}}
{{- define "demo.projectValues" -}}
{{- omit (index .Values "redis-ha-secure") "externalCatalog" | toJson -}}
{{- end -}}

{{/* Dynamic templates of the GitOps projects: JSON [{prefix, service, project}] */}}
{{- define "demo.dynamic" -}}
{{- $out := list -}}
{{- range (include "redis-ha-secure.projectUsers" (dict "Values" (include "demo.projectValues" . | fromJson)) | fromJson).dynamic -}}
{{- $out = append $out (dict "prefix" .prefix "service" .service "project" .project) -}}
{{- end -}}
{{- $out | toJson -}}
{{- end -}}

{{/* ---------------- Vault (credentials of the demo workloads) ---------------- */}}
{{- define "demo.vaultData" -}}
{{- printf "%s/data/%s/%s" (index .root.Values "redis-ha-secure").vault.kv.mount (default (printf "%s_%s" .root.Release.Namespace .root.Release.Name) (index .root.Values "redis-ha-secure").vault.kv.path | trimSuffix "/") .rel -}}
{{- end -}}

{{- define "demo.rolePrefix" -}}
{{- printf "redis-ha-secure-%s-%s" .Release.Namespace .Release.Name -}}
{{- end -}}

{{/* Vault Agent config for the Vault Agent Injector (agent-configmap, key config-init.hcl;
pre-populate-only: render once, exit). The injector sets VAULT_ADDR itself.
(dict "root" $ "role" "<full role name>" "templates" (list (dict "dest" .. "rel" .. "key" ..))) */}}
{{- define "demo.vaultAgentConfig" -}}
{{- $v := (index .root.Values "redis-ha-secure").vault -}}
auto_auth {
  method "kubernetes" {
    mount_path = {{ printf "auth/%s" $v.auth.mount | quote }}
    config = {
      role = {{ .role | quote }}
      token_path = "/var/run/secrets/vault.hashicorp.com/serviceaccount/token"
    }
  }
}
exit_after_auth = true
{{- range .templates }}
template {
  destination = {{ .dest | quote }}
  perms = "0440"
  error_on_missing_key = true
  contents = {{ .contents | default (printf `{{ with secret %q }}{{ index .Data.data %q }}{{ end }}` (include "demo.vaultData" (dict "root" $.root "rel" .rel)) .key) | quote }}
}
{{- end }}
{{- end -}}

{{/* Injector annotations. The agent renders into /creds (memory volume, every container).
(dict "root" $ "name" "<workload>") */}}
{{- define "demo.vaultAnnotations" -}}
{{- $r := .root.Values.demo.vaultAgent.resources -}}
vault.hashicorp.com/agent-inject: "true"
vault.hashicorp.com/agent-pre-populate-only: "true"
vault.hashicorp.com/agent-configmap: {{ printf "redis-demo-vault-%s" .name | quote }}
vault.hashicorp.com/secret-volume-path: /creds
vault.hashicorp.com/agent-service-account-token-volume-name: vault-token
vault.hashicorp.com/agent-requests-cpu: {{ $r.requests.cpu | quote }}
vault.hashicorp.com/agent-requests-mem: {{ $r.requests.memory | quote }}
vault.hashicorp.com/agent-limits-cpu: {{ $r.limits.cpu | quote }}
vault.hashicorp.com/agent-limits-mem: {{ $r.limits.memory | quote }}
{{- end -}}

{{/* Projected token for the injected agent (Vault kubernetes auth). */}}
{{- define "demo.vaultVolumes" -}}
- name: vault-token
  projected:
    sources:
      - serviceAccountToken: { path: token, expirationSeconds: 3600 }
{{- end -}}
