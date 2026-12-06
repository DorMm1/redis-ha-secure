{{/*
Pod spec shared by the reload Job, the drift CronJob and the acl-apply CronJob.
  init  vault-agent-init (added by the Vault Agent Injector, first): renders the ACL + include
        files and the acl-admin / runtime-auth passwords into /vault/secrets (memory)
  init  wait-for-mount (kubectl): waits for / reports the ACL revision Vault Agent rendered
        in every Redis pod (acl-watch)
  main  acl-reload.sh / acl-drift.sh (redis-cli)
Call with (dict "root" $ "mode" "wait|report" "script" "acl-reload.sh|acl-drift.sh" "scripts" "<configmap>")
The injector annotations come from redis-ha-secure.opsPodMeta (dict ... "agentConfig" "<configmap>").
*/}}
{{- define "redis-ha-secure.opsPodSpec" -}}
{{- $root := .root -}}
{{- $sub := index $root.Values "redis-ha" -}}
{{- $full := include "redis-ha-secure.fullname" $root -}}
serviceAccountName: {{ .serviceAccount | default (include "redis-ha-secure.opsServiceAccount" $root) }}
automountServiceAccountToken: false
restartPolicy: Never
securityContext: {{- toYaml $root.Values.jobs.podSecurityContext | nindent 2 }}
{{- with $root.Values.jobs.nodeSelector }}
nodeSelector: {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $root.Values.jobs.tolerations }}
tolerations: {{- toYaml . | nindent 2 }}
{{- end }}
initContainers:
  - name: wait-for-mount
    image: {{ include "redis-ha-secure.image" (dict "root" $root "image" $root.Values.jobs.kubectlImage) | quote }}
    imagePullPolicy: {{ $root.Values.jobs.kubectlImage.pullPolicy }}
    command: ["/bin/bash", "/scripts/wait-for-mount.sh"]
    env:
      - { name: NAMESPACE, value: {{ $root.Release.Namespace | quote }} }
      - { name: FULLNAME, value: {{ include "redis-ha-secure.redisFullname" $root | quote }} }
      - { name: REPLICAS, value: {{ $sub.replicas | toString | quote }} }
      - { name: MODE, value: {{ .mode | quote }} }
      - { name: TIMEOUT_SECONDS, value: {{ $root.Values.acl.reload.timeoutSeconds | toString | quote }} }
      - { name: ACL_DIR, value: /vault/secrets }
    resources: {{- toYaml $root.Values.jobs.resources | nindent 6 }}
    securityContext: {{- toYaml $root.Values.jobs.containerSecurityContext | nindent 6 }}
    volumeMounts:
      - { name: scripts, mountPath: /scripts, readOnly: true }
      - { name: shared, mountPath: /shared }
      - { name: tmp, mountPath: /tmp }
      - { name: token, mountPath: /var/run/secrets/kubernetes.io/serviceaccount, readOnly: true }
containers:
  - name: {{ trimSuffix ".sh" .script }}
    image: "{{ $sub.image.repository }}:{{ $sub.image.tag }}"
    imagePullPolicy: {{ $sub.image.pullPolicy }}
    command: ["/bin/sh", "/scripts/{{ .script }}"]
    env:
      - { name: NAMESPACE, value: {{ $root.Release.Namespace | quote }} }
      - { name: FULLNAME, value: {{ include "redis-ha-secure.redisFullname" $root | quote }} }
      - { name: REPLICAS, value: {{ $sub.replicas | toString | quote }} }
      - { name: MASTER_GROUP, value: {{ include "redis-ha-secure.masterGroupName" $root | quote }} }
      - { name: REDIS_PORT, value: {{ $sub.redis.port | toString | quote }} }
      - { name: SENTINEL_PORT, value: {{ $sub.sentinel.port | toString | quote }} }
      - { name: TIMEOUT_SECONDS, value: {{ $root.Values.acl.reload.timeoutSeconds | toString | quote }} }
      - { name: USERNAME_PREFIX, value: {{ $root.Values.acl.usernamePrefix | quote }} }
      # Step 1 of the upgrade from 1.x: `default` still has its 1.x password.
      - { name: DEFAULT_NOPASS, value: {{ (not $sub.auth) | toString | quote }} }
      # Rendered by the injected vault-agent-init (memory).
      - { name: ACL_DIR, value: /vault/secrets }
      - { name: INFRA_DIR, value: /vault/secrets }
    resources: {{- toYaml $root.Values.jobs.resources | nindent 6 }}
    securityContext: {{- toYaml $root.Values.jobs.containerSecurityContext | nindent 6 }}
    volumeMounts:
      - { name: scripts, mountPath: /scripts, readOnly: true }
      - { name: shared, mountPath: /shared }
      - { name: tmp, mountPath: /tmp }
volumes:
  - name: scripts
    configMap:
      name: {{ .scripts | default (printf "%s-acl-scripts" $full) }}
  # Vault Kubernetes auth of the injected agent (vault.hashicorp.com/agent-service-account-token-volume-name).
  {{- include "redis-ha-secure.vaultTokenVolume" $root | nindent 2 }}
  - name: shared
    emptyDir: { medium: Memory, sizeLimit: 1Mi }
  - name: tmp
    emptyDir: { sizeLimit: 64Mi }
  - name: token
    projected:
      sources:
        - serviceAccountToken: { path: token, expirationSeconds: 3600 }
        - configMap:
            name: kube-root-ca.crt
            items: [{ key: ca.crt, path: ca.crt }]
        - downwardAPI:
            items:
              - path: namespace
                fieldRef: { fieldPath: metadata.namespace }
{{- end -}}

{{/* (dict "root" $ "component" "<name>" ["agentConfig" "<injector configmap>"]) */}}
{{- define "redis-ha-secure.opsPodMeta" -}}
labels:
  {{- include "redis-ha-secure.labels" .root | nindent 2 }}
  {{- include "redis-ha-secure.jobClientLabels" .root | nindent 2 }}
  app.kubernetes.io/component: {{ .component }}
annotations:
  {{- with .root.Values.jobs.podAnnotations }}
  {{- toYaml . | nindent 2 }}
  {{- end }}
  {{- if .agentConfig }}
  {{- include "redis-ha-secure.vaultJobAnnotations" (dict "root" .root "configMap" .agentConfig) | nindent 2 }}
  {{- end }}
{{- end -}}

{{/*
ACL build container (hook Job and acl-sync CronJob). It talks to the Vault HTTP API itself
(it WRITES passwords and the ACL files), logging in with the vault-token volume.
  (dict "root" $ "legacyImport" bool "catalogMount" "<volume>" ["applyCronJob" "<name>"])
applyCronJob (acl-sync): when the rendered revision changed, start a Job from that CronJob.
The catalog volume must hold catalog.tsv, legacy-catalog.tsv, identities.txt, legacy-keys.tsv,
acl-build.sh (+ vault-ca.crt); "token" (Kubernetes API) is only needed for the legacy import.
*/}}
{{- define "redis-ha-secure.buildContainer" -}}
{{- $root := .root -}}
{{- $sub := index $root.Values "redis-ha" -}}
{{- $v := $root.Values.vault -}}
{{- $lg := $root.Values.vault.legacy -}}
{{- $prefix := include "redis-ha-secure.vaultRolePrefix" $root -}}
- name: acl-build
  image: {{ include "redis-ha-secure.image" (dict "root" $root "image" $root.Values.jobs.kubectlImage) | quote }}
  imagePullPolicy: {{ $root.Values.jobs.kubectlImage.pullPolicy }}
  command: ["/bin/bash", "/catalog/acl-build.sh"]
  env:
    - { name: NAMESPACE, value: {{ $root.Release.Namespace | quote }} }
    - { name: RELEASE, value: {{ $root.Release.Name | quote }} }
    - { name: MASTER_GROUP, value: {{ include "redis-ha-secure.masterGroupName" $root | quote }} }
    - { name: FULLNAME, value: {{ include "redis-ha-secure.redisFullname" $root | quote }} }
    - { name: REPLICAS, value: {{ $sub.replicas | toString | quote }} }
    - { name: SENTINEL_PORT, value: {{ $sub.sentinel.port | toString | quote }} }
    - { name: HAPROXY_ENABLED, value: {{ $sub.haproxy.enabled | toString | quote }} }
    - { name: HAPROXY_PORT, value: {{ $sub.haproxy.servicePort | toString | quote }} }
    - { name: VAULT_ADDR, value: {{ $v.address | quote }} }
    - { name: VAULT_NAMESPACE, value: {{ $v.namespace | quote }} }
    {{- if $v.caCert }}
    - { name: VAULT_CACERT, value: /catalog/vault-ca.crt }
    {{- end }}
    - { name: VAULT_AUTH_MOUNT, value: {{ $v.auth.mount | quote }} }
    - { name: VAULT_ROLE, value: {{ printf "%s-build" $prefix | quote }} }
    - { name: KV_MOUNT, value: {{ $v.kv.mount | quote }} }
    - { name: KV_BASE, value: {{ include "redis-ha-secure.vaultBase" $root | quote }} }
    - { name: CLIENT_ROLE, value: {{ printf "%s-clients" $prefix | quote }} }
    - { name: CLIENT_POLICY, value: {{ printf "%s-clients" $prefix | quote }} }
    - { name: CLIENT_AUDIENCE, value: {{ $v.auth.clientAudience | quote }} }
    - { name: NEED_DR, value: {{ or $root.Values.dr.backup.enabled $root.Values.dr.restore.enabled | toString | quote }} }
    - { name: LEGACY_IMPORT, value: {{ .legacyImport | toString | quote }} }
    - { name: LEGACY_INFRA_SECRET, value: {{ $lg.infraSecret | quote }} }
    - { name: TRANSITION, value: {{ $sub.auth | toString | quote }} }
    - { name: LEGACY_KEY_DEFAULT, value: {{ $sub.authKey | default "default-password" | quote }} }
    - { name: LEGACY_KEY_SENTINEL_DEFAULT, value: {{ $sub.sentinel.authKey | default "sentinel-default-password" | quote }} }
    - { name: LEGACY_DR_SECRET, value: {{ $lg.drStorageSecret | quote }} }
    {{- with .applyCronJob }}
    - { name: APPLY_CRONJOB, value: {{ . | quote }} }
    # acl-sync completes only when the new revision is loaded on every node, so a deployer
    # that created a dynamic namespace can start its workloads right after this Job.
    - { name: APPLY_WAIT_SECONDS, value: {{ $root.Values.jobs.activeDeadlineSeconds | toString | quote }} }
    {{- end }}
    {{- if $root.Values.externalCatalog.enabled }}
    # identity-manager's catalog (KV path under KV_MOUNT) + this cluster's own additions
    - { name: EXTERNAL_CATALOG_PATH, value: {{ $root.Values.externalCatalog.kvPath | quote }} }
    - { name: USERNAME_PREFIX, value: {{ $root.Values.acl.usernamePrefix | quote }} }
    - { name: APP_EXTRA_RULES, value: {{ join " " ($root.Values.acl.appUserExtraRules | default list) | quote }} }
    - name: SENTINEL_CLIENT_RULES
      value: {{ ternary (include "redis-ha-secure.oneLine" $root.Values.acl.sentinelClientRules) "-" (eq (include "redis-ha-secure.sentinelClientAccess" $root) "true") | quote }}
    {{- end }}
  resources: {{- toYaml $root.Values.jobs.resources | nindent 4 }}
  securityContext: {{- toYaml $root.Values.jobs.containerSecurityContext | nindent 4 }}
  volumeMounts:
    - { name: {{ .catalogMount }}, mountPath: /catalog, readOnly: true }
    - { name: work, mountPath: /work }
    - { name: tmp, mountPath: /tmp }
    # Kubernetes API: dynamic namespaces + their network objects, legacy import, acl-apply Jobs.
    - { name: token, mountPath: /var/run/secrets/kubernetes.io/serviceaccount, readOnly: true }
    - { name: vault-token, mountPath: /var/run/secrets/vault.hashicorp.com/serviceaccount, readOnly: true }
{{- end -}}

{{/* data: of the ConfigMaps the ACL build step reads (hook copy + acl-sync copy). */}}
{{- define "redis-ha-secure.buildCatalogData" -}}
# Rendered ACL rules. No secrets, so this is reviewable in git and in `helm template`.
catalog.tsv: |
  {{- include "redis-ha-secure.catalog" . | nindent 4 }}
# Appended only while the chart 1.x infra Secret still exists (upgrade window).
legacy-catalog.tsv: |
  {{- include "redis-ha-secure.legacyCatalog" . | nindent 4 }}
identities.txt: |
  {{- include "redis-ha-secure.infraIdentities" . | nindent 4 }}
# Network objects for the live dynamic instances (filled in by acl-build.sh).
dynamic-access.json: |
  {{- include "redis-ha-secure.dynamicAccess" . | nindent 4 }}
legacy-keys.tsv: |
  {{- range $id, $key := .Values.vault.legacy.keys }}
  {{ printf "%s\t%s" $id $key }}
  {{- end }}
{{- with .Values.vault.caCert }}
vault-ca.crt: |
  {{- . | nindent 4 }}
{{- end }}
acl-build.sh: |
  {{- .Files.Get "files/acl-build.sh" | nindent 4 }}
{{- end -}}

{{/*
RBAC of the ACL build step (hook Job and acl-sync) for dynamic namespaces:
  - list namespaces (cluster-wide, read-only): the live <prefix>-<ID> instances
  - the dynamic network objects (dynamic-access.json) in the release namespace
  - get the acl-scripts ConfigMap (owner of those objects: removed with the release)
(dict "root" $ "sa" "<serviceaccount>" ["annotations" (dict ...)])
*/}}
{{- define "redis-ha-secure.buildDynamicRbac" -}}
{{- $root := .root -}}
{{- $access := include "redis-ha-secure.dynamicAccess" $root | fromJson -}}
{{- $dynamic := (include "redis-ha-secure.projectUsers" $root | fromJson).dynamic -}}
{{- $name := printf "%s-dynamic" .sa | trunc 63 | trimSuffix "-" -}}
{{- $apNames := list -}}
{{- range $access.authorizationPolicies }}{{ $apNames = append $apNames .metadata.name }}{{ end }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: {{ $name }}
  namespace: {{ $root.Release.Namespace }}
  labels: {{- include "redis-ha-secure.labels" $root | nindent 4 }}
  {{- with .annotations }}
  annotations: {{- toYaml . | nindent 4 }}
  {{- end }}
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    resourceNames: [{{ $access.owner | quote }}]
    verbs: ["get"]
  {{- with $access.networkPolicy }}
  - apiGroups: ["networking.k8s.io"]
    resources: ["networkpolicies"]
    verbs: ["create"]
  - apiGroups: ["networking.k8s.io"]
    resources: ["networkpolicies"]
    resourceNames: [{{ .metadata.name | quote }}]
    verbs: ["get", "patch", "delete"]
  {{- end }}
  {{- with $access.meshTLSAuthentication }}
  - apiGroups: ["policy.linkerd.io"]
    resources: ["meshtlsauthentications", "authorizationpolicies"]
    verbs: ["create"]
  - apiGroups: ["policy.linkerd.io"]
    resources: ["meshtlsauthentications"]
    resourceNames: [{{ .metadata.name | quote }}]
    verbs: ["get", "patch", "delete"]
  - apiGroups: ["policy.linkerd.io"]
    resources: ["authorizationpolicies"]
    resourceNames: {{ toJson $apNames }}
    verbs: ["get", "patch", "delete"]
  {{- end }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: {{ $name }}
  namespace: {{ $root.Release.Namespace }}
  labels: {{- include "redis-ha-secure.labels" $root | nindent 4 }}
  {{- with .annotations }}
  annotations: {{- toYaml . | nindent 4 }}
  {{- end }}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: {{ $name }}
subjects:
  - kind: ServiceAccount
    name: {{ .sa }}
    namespace: {{ $root.Release.Namespace }}
{{- if or $dynamic $root.Values.externalCatalog.enabled }}
{{- $cname := printf "%s-%s" $root.Release.Namespace $name | trunc 63 | trimSuffix "-" }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: {{ $cname }}
  labels: {{- include "redis-ha-secure.labels" $root | nindent 4 }}
  {{- with .annotations }}
  annotations: {{- toYaml . | nindent 4 }}
  {{- end }}
rules:
  - apiGroups: [""]
    resources: ["namespaces"]
    verbs: ["list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: {{ $cname }}
  labels: {{- include "redis-ha-secure.labels" $root | nindent 4 }}
  {{- with .annotations }}
  annotations: {{- toYaml . | nindent 4 }}
  {{- end }}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: {{ $cname }}
subjects:
  - kind: ServiceAccount
    name: {{ .sa }}
    namespace: {{ $root.Release.Namespace }}
{{- end }}
{{- end -}}