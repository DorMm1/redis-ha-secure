#!/usr/bin/env bash
# Throw-away Vault for tests/demo: Vault in dev mode (in-memory, TLS off) in namespace
# `vault`, Kubernetes auth configured with Vault's own pod token as token reviewer, the
# Vault Agent Injector (hashicorp/vault chart, injector only), then vault/bootstrap.sh for
# the given release(s). The dev root token never leaves the pod (`vault server -dev` writes
# it to the pod's ~/.vault-token; every command runs via `kubectl exec`). NOT for production.
# Docker Desktop's container runtime cannot run images without platform metadata (Vault
# 2.x, vault-k8s 1.8.x), hence the pinned versions.
#   scripts/ci/vault-dev.sh <namespace>/<release> [<namespace>/<release> ...]
source "$(dirname "$0")/../lib.sh"
VAULT_NS=${VAULT_NS:-vault}
VAULT_IMAGE=${VAULT_IMAGE:-docker.io/hashicorp/vault:1.21.4}
VAULT_CHART_VERSION=${VAULT_CHART_VERSION:-0.35.0}
INJECTOR_TAG=${INJECTOR_TAG:-1.7.2}

# A persistent Vault (identity-manager demo/platform/vault, StatefulSet vault) owns this
# namespace and Service: a dev server next to it would serve half of the requests.
if kubectl -n "$VAULT_NS" get statefulset vault >/dev/null 2>&1; then
  bad "a persistent Vault (statefulset ${VAULT_NS}/vault) is installed: not starting a dev server. Bootstrap with identity-manager demo/platform/vault/vault-exec.sh sh -s -- ... < vault/bootstrap.sh"
  summary; exit 1
fi

kubectl apply -f - <<EOF >/dev/null
apiVersion: v1
kind: Namespace
metadata:
  name: ${VAULT_NS}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: vault
  namespace: ${VAULT_NS}
---
# Vault validates the pods' ServiceAccount tokens with the TokenReview API.
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: vault-dev-token-reviewer
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: system:auth-delegator
subjects:
  - kind: ServiceAccount
    name: vault
    namespace: ${VAULT_NS}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: vault
  namespace: ${VAULT_NS}
spec:
  replicas: 1
  strategy: { type: Recreate }
  selector: { matchLabels: { app: vault } }
  template:
    metadata:
      labels: { app: vault }
    spec:
      serviceAccountName: vault
      securityContext: { runAsNonRoot: true, runAsUser: 100, runAsGroup: 1000, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: vault
          image: ${VAULT_IMAGE}
          command: ["vault", "server", "-dev", "-dev-listen-address=0.0.0.0:8200"]
          env:
            - { name: HOME, value: /home/vault }
            - { name: SKIP_SETCAP, value: "true" }
            - { name: VAULT_ADDR, value: "http://127.0.0.1:8200" }
            - { name: VAULT_DISABLE_MLOCK, value: "true" }
          ports: [{ containerPort: 8200, name: http }]
          readinessProbe:
            httpGet: { path: /v1/sys/health, port: 8200 }
            periodSeconds: 3
          resources:
            requests: { cpu: 50m, memory: 64Mi }
            limits: { cpu: "1", memory: 256Mi }
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: [ALL] }
          volumeMounts:
            - { name: home, mountPath: /home/vault }
            - { name: tmp, mountPath: /tmp }
      volumes:
        - { name: home, emptyDir: { medium: Memory } }
        - { name: tmp, emptyDir: {} }
---
apiVersion: v1
kind: Service
metadata:
  name: vault
  namespace: ${VAULT_NS}
spec:
  selector: { app: vault }
  ports: [{ name: http, port: 8200, targetPort: 8200 }]
EOF
kubectl -n "$VAULT_NS" rollout status deploy/vault --timeout=180s >/dev/null && ok "Vault dev server ready (${VAULT_NS}/vault, http://vault.${VAULT_NS}.svc:8200)"

helm repo add hashicorp https://helm.releases.hashicorp.com >/dev/null 2>&1 || true
if helm upgrade --install vault-injector hashicorp/vault --version "$VAULT_CHART_VERSION" -n "$VAULT_NS" \
  --set server.enabled=false --set csi.enabled=false --set injector.enabled=true \
  --set global.externalVaultAddr="http://vault.${VAULT_NS}.svc:8200" \
  --set injector.image.tag="$INJECTOR_TAG" --set injector.agentImage.tag="${VAULT_IMAGE##*:}" \
  --wait --timeout 5m >/dev/null; then
  ok "Vault Agent Injector ready (vault-k8s ${INJECTOR_TAG}, agent ${VAULT_IMAGE##*:})"
else
  bad "Vault Agent Injector install failed"
fi

vexec() { kubectl -n "$VAULT_NS" exec -i deploy/vault -- "$@"; }
for i in $(seq 1 20); do vexec vault token lookup >/dev/null 2>&1 && break; sleep 2; done
for target in "$@"; do
  ns=${target%%/*} rel=${target#*/}
  if vexec sh -s -- --namespace "$ns" --release "$rel" --enable-kv --configure-auth <"$ROOT/vault/bootstrap.sh" >/dev/null; then
    ok "vault/bootstrap.sh for ${ns}/${rel}"
  else
    bad "vault/bootstrap.sh for ${ns}/${rel}"
  fi
done
summary
