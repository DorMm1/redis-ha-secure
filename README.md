# redis-ha-secure

A production-grade, GitOps-friendly wrapper chart around
[DandyDeveloper `redis-ha`](https://github.com/DandyDeveloper/charts/tree/master/charts/redis-ha)
**4.39.0** (pinned) for Redis **8.8.4**. It runs 3 Redis nodes (1 master + 2 replicas)
and 3 Sentinels (quorum 2) on Kubernetes with Linkerd.

What this chart adds on top of the upstream chart:

- **Credentials in HashiCorp Vault only.** The chart never creates or references a Kubernetes
  Secret. Every password is generated **in Vault** (KV v2) by the build Job, and every pod reads
  its own credentials through Vault Agent (Kubernetes auth, projected ServiceAccount token, files in
  memory). Delivery is the standard **Vault Agent Injector** (annotations), so the chart ships no agent
  container of its own. Workloads read their credentials from Vault with their own
  ServiceAccount. A templated policy limits each one to its own path. See
  [Credentials in Vault](#credentials-in-vault).
- **Declarative ACL catalog.** One Redis ACL user per Kubernetes ServiceAccount
  (`system.serviceaccount.<ns>.<sa>`). The same user also exists on the Sentinels for discovery.
- **Hot ACL reload without pod restarts.** Vault Agent re-renders the ACL files in every pod, and a
  hook Job runs `ACL LOAD` on every node and verifies the result. Vault-side changes (password
  rotation) are applied by the `acl-sync` CronJob **without a deploy**.
- **Least-privilege infrastructure users.** Dedicated users for replication, Sentinel, Sentinel
  peers, the exporter, the ops Jobs and backups. `default` is a password-less,
  probe-only identity (see [why](#the-default-user)).
- **Network and mesh policy.** NetworkPolicy, plus Linkerd `Server` / `MeshTLSAuthentication` /
  `AuthorizationPolicy` resources derived from the catalog.
- **Hardening and observability.** Pod hardening, an exporter that logs in as a least-privilege
  user (scraped through annotations, e.g. Elastic EDOT), and an ACL drift-check CronJob.
- **Disaster recovery.** Hourly, verified, off-cluster RDB backups taken from a replica, and a
  GitOps bootstrap restore that rebuilds an empty cluster from a pinned backup id.
- **Air-gap ready.** `global.imageRegistry` + [images.txt](images.txt) (every image, and how to mirror it).
  With a registry set, the chart refuses to render while any image still points elsewhere.

**Try it:** [demo/README.md](demo/README.md) deploys a live showcase (writer, least-privilege reader, intruder,
dashboard) and walks through ACLs, failover under load, backup, a logical disaster, and restore: `demo/run-demo.sh up`, then `demo/run-demo.sh tour`.

The chart does not fork upstream. Everything goes through upstream's own values and extension points:
`redis.customConfig`, `sentinel.customConfig`, `extraVolumes`, `redis.extraVolumeMounts`,
`sentinel.extraVolumeMounts`, `extraInitContainers`, `extraContainers`, and `haproxy.customConfig`.

```
charts/redis-ha-secure/
  Chart.yaml               dependency redis-ha 4.39.0 (vendored in charts/)
  values.yaml              production defaults: global (registry, OpenShift) -> redis-ha -> acl -> aclUsers -> vault -> jobs -> network -> linkerd -> dr
  values-demo.yaml         demo/test overlay (Docker Desktop sizing, dev Vault address, example catalog). Not for production
  values-haproxy.yaml      HAProxy mode (clients connect through HAProxy only)
  values-vault-migration.yaml  upgrade from chart 1.x, step 1 of 2 (README "Upgrading from 1.x")
  values-dr-restore.yaml   DR bootstrap restore overlay (init containers on every Redis pod)
  values-openshift.yaml    OpenShift overlay (nonroot-v2 SCC binding, fixed UIDs kept, OpenShift DNS)
  values-edot.yaml         Elastic EDOT monitoring overlay (scrape annotations, collector access)
  files/                   job scripts (build, reload, drift, lib, wait-for-mount, legacy-cleanup, dr-*)
  templates/
    acl-build-hook.yaml    pre-install/pre-upgrade: catalog + ACL build Job (Vault role <prefix>-build)
    vault-agent.yaml       Vault Agent configs for the injector (agent-configmap: Redis pods, ops Jobs, hooks, backup)
    acl-ops.yaml           SA/Role for the reload + drift jobs, scripts ConfigMap
    acl-reload-job.yaml    post-install + pre-upgrade/pre-rollback: ACL LOAD on every node
    acl-sync-cronjob.yaml  acl-sync (build) + suspended acl-apply (reload): Vault-side changes without a deploy
    acl-drift-cronjob.yaml ACL drift check
    legacy-cleanup.yaml    upgrade from 1.x: deletes the old Secrets once nothing uses them
    dr.yaml                DR backup CronJob (dr.backup) + restore ConfigMap (dr.restore)
    network/
      networkpolicy.yaml   NetworkPolicy
      linkerd-policy.yaml  Server / MeshTLSAuthentication / AuthorizationPolicy
    openshift/
      scc-rolebinding.yaml SCC "use" binding for the release's ServiceAccounts (global.openshift.enabled)
images.txt                 every container image (air-gapped mirroring)
vault/bootstrap.sh         one-time Vault setup per release (policies + Kubernetes auth roles)
docs/monitoring/edot/      EDOT Collector receiver config + Kibana alerting rules
charts/redis-ha-demo/      interactive demo (umbrella chart: redis-ha-secure + demo apps + S3 store + dashboard)
demo/                      run-demo.sh (up / tour / restore / down) and the demo guide
scripts/                   test scripts 01-07 + 09, rotate-password.sh, ci/ (kind, dev Vault + injector)
```

---

## 1. Architecture

```
                 workload namespaces (catalog)                    HashiCorp Vault (KV v2)
   orders/orders-api ─┐   reporting/report-reader ─┐     <mount>/<ns>_<release>/
     injected agent: clients/orders/orders-api     │       infra/<identity>   acl   clients/<ns>/<sa>
                      │ mTLS (Linkerd, SA identity)│       dr-storage                  
                      ▼                            ▼                 ▲  Kubernetes auth (SA tokens)
 ┌──────────────────────── namespace redis ──────────────────────────┼───────────────────┐
 │  NetworkPolicy: 6379/26379 only from {redis pods, ops jobs, catalog ns, monitoring}   │
 │  Linkerd Server(opaque) + AuthorizationPolicy: intra SAs + catalog SAs only           │
 │                                                                                      │
 │  pod server-0 (master)     pod server-1 (replica)      pod server-2 (replica)        │
 │  ┌─ redis  6379 ──────┐    ┌─ redis ────────────┐      ┌─ redis ────────────┐        │
 │  │ aclfile users.acl  │◄───┤ masteruser/auth    │      │ ...                │        │
 │  ├─ sentinel 26379 ───┤    ├─ sentinel ─────────┤      ├─ sentinel ─────────┤        │
 │  │ aclfile sentinel-  │◄──►│ auth-user/pass     │◄────►│ sentinel-user/pass │        │
 │  │   users.acl        │    ├─ split-brain-fix   │      ├─ ...               │        │
 │  ├─ redis_exporter (exporter-user, password file)│     │                    │        │
 │  ├─ vault-agent (+init, INJECTED): renders below │     │                    │        │
 │  ├─ acl-watch (reports the rendered revision)    │     │                    │        │
 │  └─ linkerd-proxy ────┘    └────────────────────┘      └────────────────────┘        │
 │         ▲ injector memory volume /vault/secrets (no subPath), from Vault <base>/acl:  │
 │         │ users.acl, sentinel-users.acl, redis-infra.conf, sentinel-infra.conf       │
 │  ┌──────┴───────────┐  pre-install/upgrade        ┌───────────────────────────┐      │
 │  │ acl-build Job    │ ──────────────────────────► │ acl-reload Job (hook)     │      │
 │  │ Vault: generate  │  writes Vault <base>/acl    │ wait render → stage →     │      │
 │  │ passwords, hash, │                             │ switch auth → ACL LOAD →  │      │
 │  │ render ACL files │                             │ verify ACL LIST           │      │
 │  └──────────────────┘                             └───────────────────────────┘      │
 │  acl-sync CronJob: build; starts acl-apply (reload) when Vault changed, no deploy    │
 │  acl-drift CronJob: ACL LIST of every node == each other == expected file            │
 └──────────────────────────────────────────────────────────────────────────────────────┘
```

### Topology and availability
- `replicas: 3`, `sentinel.quorum: 2` (validated: must be a majority).
- `hardAntiAffinity: true`: Redis/Sentinel pods are spread over distinct nodes
  (`requiredDuringScheduling…`, topologyKey hostname). In addition,
  `topologySpreadConstraints` spreads them over zones as a soft constraint.
- `podDisruptionBudget.maxUnavailable: 1` uses the chart's native PDB, so no duplicate wrapper template is needed.
- Image `redis:8.8.4-alpine`. This is the latest patch of the chart's 8.8 line. It fixes the Lua
  CVEs (CVE-2025-49844 "RediShell" and CVE-2025-46817/46818/46819, all fixed in ≥ 8.2.2) and
  includes 8.8.1–8.8.4 security fixes. Two of those matter directly here: the ACL key-permission
  bypass in SORT/GEORADIUS/XREAD, and MULTI/EXEC still running after ACL revocation. Redis 8.10.3
  is the newest minor, but the chart is tested against 8.8. Pin by digest in production.

### Client access modes: direct (Sentinel-aware) or HAProxy
Both modes are supported. **HAProxy mode** (`-f values-haproxy.yaml`) matches the current production setup and is fully tested.

| | Direct (default) | HAProxy mode |
|---|---|---|
| Client requirement | Sentinel-aware client | any Redis client: one address (`redis-address` in the client's Vault path) |
| Who can reach Redis/Sentinel | catalog SAs (Linkerd + NetworkPolicy) | **only HAProxy, Redis pods and ops Jobs**. Clients reach HAProxy only and have no Sentinel account. |
| Per-service authorization | Linkerd: "is a catalog SA"; Redis ACL: per user | the same. Linkerd checks catalog SAs at HAProxy, and Redis ACLs apply per user through the TCP proxy. |
| Extra cost | none | +1 hop, +1 Deployment, HAProxy sees client traffic in plaintext (Linkerd mTLS ends at its sidecar) |

**Not possible: binding a ServiceAccount to its ACL user through HAProxy.** In TCP mode HAProxy can only
inspect the first command. Redis exempts `AUTH`/`HELLO` from ACL checks (they are `no-auth` commands), so a
client could re-`AUTH` as another user later on the same connection. With a stolen password, a catalog SA
could therefore act as another catalog user. This is equally true in direct mode, where Linkerd's policy is
also the union of catalog SAs. Real binding needs Redis to know the client's certificate identity
(Redis-native TLS + per-SA client certs), which is out of scope here.

**Hardened HAProxy config** (`redis-ha.haproxy.customConfig`, knobs in `global.redisSecure.haproxy`,
syntax-checked with `haproxy -c` against the real 3.3.17 binary in test 01):
- Health checks carry **no credential**: they run unauthenticated as the password-less, probe-only
  `default` user (Redis: `PING`, `INFO replication`; Sentinel: `SENTINEL get-master-addr-by-name`), so
  HAProxy holds no secret at all. Sentinel checks never send `QUIT` (Redis 8 Sentinel: unknown command,
  so the check never passes).
- `init-state down`: no traffic to a server before its first successful check. The built-in config
  briefly routes to replicas when HAProxy starts.
- `on-marked-down shutdown-sessions`: when the old master is demoted, HAProxy closes its client sessions
  so clients reconnect to the new master instead of getting `READONLY` until they reconnect.
- **Quorum routing**: new connections are refused unless a node is role:master **and** ≥ 2 Sentinels agree.
  Existing connections are not touched.
- **Readiness gate**: `/healthz` returns 503 until HAProxy could route once (the exact routing condition),
  then always 200 (failovers never fail liveness). A broken config (e.g. a wrong health check) never becomes
  Ready, and the rollout (`maxSurge 1, maxUnavailable 1`) stalls while the other pods keep serving.
  Trade-off: upstream uses the same `/healthz` for liveness, so on a **cold start** (no Redis master yet)
  HAProxy restarts a few times (about 5 on docker-desktop) until Redis is up. That is harmless, but
  `global.redisSecure.haproxy.readinessRequiresMaster: false` turns the gate off if it bothers you.
- `checkFall: 2` (validated ≥ 2: with shutdown-sessions a single slow check must not drop all clients),
  TCP keepalive both sides, `timeout tunnel 12h` (idle pub/sub), `maxconn` validated against Redis
  `maxclients`, a 10 s preStop drain, built-in Prometheus exporter (scrape annotations + alerts).

**Failover through HAProxy, measured** (test 07, single persistent connection writing every 100 ms):
the old session was closed by HAProxy ~12 s after `SENTINEL FAILOVER` with **0 `READONLY` errors**.
In that window the old master answered `NOREPLICAS` (`min-replicas-to-write 1`: refused, not lost). About
**1 s of acknowledged writes was lost**: Redis's asynchronous-replication window during any Sentinel
failover, independent of HAProxy. Use `WAIT 1 <ms>` after critical writes if that is unacceptable.

### Memory
- `redis.resources.requests.memory == limits.memory` (validated, Guaranteed QoS).
- `redis.config.maxmemory: auto` computes 70 % of the limit (`global.redisSecure.maxmemoryPercent`).
  Results ≥ 1000mb are rounded down to 100mb. Examples: 4Gi → **2800mb**, 8Gi → 5700mb, 1Gi → 716mb, 512Mi → 358mb.
  The remaining 30 % covers fork copy-on-write (BGSAVE, AOF rewrite, full sync), replica and
  client output buffers (`client-output-buffer-limit replica 256mb 64mb 60` is part of it),
  and allocator fragmentation.
- `maxmemory-policy` defaults to `noeviction`, which is safe for persistent data: writes fail with OOM and
  alert `RedisOutOfMemoryErrors` fires. Other choices:
  - `allkeys-lru` / `allkeys-lfu` for a pure cache (enables `RedisEvictingKeys`).
  - `volatile-lru` for mixed use: only keys with a TTL are evicted.
  
  `maxmemory-samples 10`.
- Every node renders the same `redis.conf`, so all memory settings are identical. Test 02 asserts this on the live cluster.
  A replica therefore cannot hit OOM before its master.

### Persistence
AOF (`appendonly yes`, `appendfsync everysec`, RDB preamble) loses at most about 1 s of writes.
Periodic RDB snapshots (`save 3600 1 300 100 60 10000`) give fast restarts and backups.
`repl-diskless-sync yes` avoids an extra disk write on full syncs. `min-replicas-to-write 1`
plus `min-replicas-max-lag 10` limits write loss when the master is partitioned.
Local persistence is **not** a backup: it lives on the same PVCs, and a `FLUSHALL` or bad
deploy replicates to every node. See [Disaster recovery](#disaster-recovery).

### Pod hardening
`runAsNonRoot`, uid/gid 1000, `readOnlyRootFilesystem` (only `/data` on the PVC is written),
`allowPrivilegeEscalation: false`, `drop: [ALL]`, seccomp `RuntimeDefault` on every container
(chart containers, exporter, acl-watch, jobs; the injected Vault Agent runs non-root with the injector's
hardened defaults and the resources set by the `vault.hashicorp.com/agent-*` annotations). Each pod has a dedicated ServiceAccount with
`automountServiceAccountToken: false`. The only token in a Redis pod is a projected, short-lived token with
the Vault audience (`vault.auth.audience`), used by Vault Agent. The chart Role is disabled (`rbac.create: false`)
because nothing in the pod uses the Kubernetes API.
Every container has resource limits, including Sentinel, split-brain-fix, init, exporter,
acl-watch, HAProxy and the Linkerd proxy (via annotations). `scripts/ci/check-limits.py` enforces this in test 01.

### Network and mesh
- **NetworkPolicy** (`templates/network/networkpolicy.yaml`; the chart's own is disabled). Ingress to
  6379/26379 is allowed only from the Redis pods themselves, the release's ops Jobs, the
  namespaces derived from `aclUsers` / `projects` (plus `networkPolicy.extraClientNamespaces`; dynamic
  namespaces get their own `-dynamic-clients` policy, see "Dynamic namespaces"), and
  monitoring (9121, Linkerd 4191). Port 4143 is also allowed because Linkerd's *opaque transport* sends meshed
  opaque-port traffic to the proxy's inbound port. Egress allows DNS, Redis peers, the Linkerd control plane
  and Vault (`networkPolicy.egress.vault` / `vaultPorts`, default: namespace `vault`, 8200).
- **Linkerd.**
  - Pods are injected with `config.linkerd.io/opaque-ports: "6379,26379"`. The annotation *replaces*
    the default list, so the chart refuses to render if either port is missing.
  - `Server` resources (opaque) for 6379/26379, plus HTTP for the exporter.
  - `MeshTLSAuthentication` `-intra` (Redis SA, ops-Job SA, HAProxy SA) and `-clients` (one identity per catalog entry).
  - An `AuthorizationPolicy` per Server.
  - Jobs and the Redis pods use native sidecars (`config.linkerd.io/proxy-enable-native-sidecar`) so Jobs can complete.
  - `config.linkerd.io/skip-outbound-ports: "8200"` (validated on the Redis pods and Jobs): the injected
    `vault-agent-init` runs before the Linkerd proxy is up (also with Linkerd CNI), so Vault traffic bypasses
    the proxy. Use TLS on Vault (`https`, the injector's `VAULT_CACERT`).
- **Sentinel addresses and the mesh.** The chart announces the per-pod **ClusterIP services**
  (`<release>-redis-ha-announce-N`), not pod IPs (`slave-announce-ip` / `sentinel announce-ip`).
  Replication, Sentinel gossip and client connections therefore go to Service IPs that Linkerd
  resolves to the right pod with full mTLS identity. Because the inbound proxy makes connections
  appear to come from localhost, nothing in Redis/Sentinel relies on source addresses.
- No LoadBalancer, NodePort or Ingress (asserted in test 01). `protected-mode no` is **required** on Redis and
  Sentinel: with a password-less `default`, protected mode refuses every non-loopback connection
  (validated). NetworkPolicy and Linkerd identity are the network boundary.
- **Redis-native TLS is not used.** Linkerd provides mTLS with workload identity on every hop,
  including replication and Sentinel gossip, and Redis TLS would double the crypto cost. Enable
  `redis.tlsPort` only if traffic can bypass the mesh (unmeshed clients). In that case make the
  Servers `proxyProtocol: opaque` without mTLS requirements.

---

## 2. ACL design

Redis does not replicate ACLs, and Sentinel does not propagate them. One file is therefore the
single source of truth and is loaded by every node. It is rendered by the build Job and stored in
**Vault** (`<base>/acl`). Vault Agent renders it into every pod:

| Vault `<base>/acl` key | Used by | Contents |
|---|---|---|
| `users.acl` | `aclfile` of every Redis node | all users, `#<sha256>` hashes, every line starts with `reset` |
| `sentinel-users.acl` | `aclfile` of every Sentinel | Sentinel `default`, `acl-admin`, `sentinel-peer`, catalog users (discovery only) |
| `redis-infra.conf` | `include` in redis.conf | `masteruser` / `masterauth` |
| `sentinel-infra.conf` | `include` in sentinel.conf | `sentinel auth-user/auth-pass`, `sentinel sentinel-user/sentinel-pass` |

How the files are consumed:

- The injected `vault-agent-init` renders them into the injector's **memory volume** (`/vault/secrets`) before
  Redis starts. The injected `vault-agent` sidecar re-renders on change (every `vault.agent.renderInterval`, 15 s).
- Because `aclfile` is set, it is the only source of users and `requirepass` is ignored.
  The file therefore always defines `default`.
- Plaintext lives only in Vault and in memory (the injector's volume is `medium: Memory`). Hashes are computed by the
  build Job in a memory-backed `emptyDir` and are never in git.
- The first line of each file is a revision marker: `user acl-revision reset off … #<sha256(body+include)>`.
  It lets the Jobs prove which revision Vault Agent rendered (via the `acl-watch` sidecar) and which
  revision each node loaded (via `ACL LIST`).

### Catalog → rules
```yaml
aclUsers:
  - namespace: orders
    serviceAccount: orders-api
    passwordSecret: { name: redis-acl-orders-api, key: password }   # optional (ESO). Otherwise generated once
    redis:
      - keyPrefix: "orders:"
        access: [read, write]        # read -> %R~  write -> %W~  both -> ~
      - channel: "orders.events.*"
        access: [publish, subscribe]
```
renders the following line (shown by `helm template`, ConfigMap `catalog.tsv`):
```
user system.serviceaccount.orders.orders-api reset on #<sha> resetkeys ~orders:* resetchannels &orders.events.*
     -@all +@connection +@read +@write +publish +subscribe +psubscribe +unsubscribe +punsubscribe
     -@dangerous -@admin -flushall -flushdb -swapdb -keys -@scripting
```
- `scripting: true` grants `+@scripting` (EVAL/EVALSHA/FCALL, still key-restricted) but always denies
  `SCRIPT FLUSH` and `FUNCTION LOAD/DELETE/FLUSH/RESTORE` (cross-tenant). Otherwise `-@scripting` is
  added. `extraRules` / `acl.appUserExtraRules` are appended.
- Channel patterns must start with a letter or digit, so they can never match `__sentinel__:hello`
  (the Sentinel docs warn about forged hello messages).
- Wildcard namespaces (`project-*`) cannot be expressed in Redis ACLs and are **rejected** at
  render time. To serve several namespaces, list each concrete `namespace` / `serviceAccount` pair, or use
  `projects.<p>.dynamicNamespaces` (below) for namespaces created at runtime.
- `keyPrefix` may contain the Redis glob wildcards `*` and `?` after a literal first character
  (`cart:*:items:` → `~cart:*:items:*`; `*` also crosses `:`). A bare `*` is rejected. Review such grants
  in the PR like any other: they span every key that matches.

### GitOps project files (shared with Keycloak)
The same per-team files that drive the Keycloak realm (`identity-manager/gitops/project-*.yaml`)
can be passed to this chart (`helm upgrade ... -f project-a.yaml`). Only `roles.redis` is read:
```yaml
projects:
  orders:
    namespaces: [orders]           # static: one user per service, exactly like aclUsers ("*" patterns ignored)
    dynamicNamespaces: [cart]      # runtime: namespace cart-<ID> + ServiceAccount <service>-<ID>
    services:
      - name: orders-api
        roles:
          custom: [orders:write]   # Keycloak only, ignored here
          redis:
            - keyPrefix: "orders:"
              access: [read, write]
            - scripting: true
```
`aclUsers` and `projects` can be combined; the same `<ns>/<sa>` declared twice fails the render.

### External catalog (identity-manager)
With `externalCatalog.enabled`, the app users come from the catalog **identity-manager** publishes to
Vault (`<vault.kv.mount>/<externalCatalog.kvPath>`, default `identity-manager/redis/catalog`) instead of
`projects`; `aclUsers` still apply. The build step (deploy hook and acl-sync) reads it at runtime, so a
change in git reaches every cluster without a Redis deploy: identity-manager publishes, then starts each
cluster's acl-sync and waits for it.
- The catalog holds users and rule strings only. Each cluster generates its **own** passwords
  (`clients/<ns>/<sa>` under its own base), appends `acl.appUserExtraRules` and the Sentinel discovery
  rules, and expands the dynamic templates from its live namespaces.
- Defense in depth: every rule must have the `resetkeys ... -@all ...` shape and may not contain password,
  all-keys/channels or all-commands tokens; names are validated. A missing or invalid catalog stops the
  build, so nothing is ever removed because of it.
- Network access for catalog users is runtime-managed like dynamic instances (`<fullname>-dynamic-clients`
  NetworkPolicy and Linkerd objects).
- Vault: `vault/bootstrap.sh ... --catalog-path identity-manager/redis/catalog` lets the build role read it.

### Dynamic namespaces
`projects.<p>.dynamicNamespaces: [<prefix>]` serves namespaces created at runtime: namespace `<prefix>-<ID>` with
ServiceAccount `<service>-<ID>` — the **same** `<ID>` (`cart-x7k2p` / `cart-api-x7k2p` →
`system.serviceaccount.cart-x7k2p.cart-api-x7k2p`). The `<ID>` format is not validated; prefixes that overlap
(`cart` and `cart-api`) are rejected because `cart-api-x7k2p` would be ambiguous.

The build step (deploy hook and acl-sync) expands the templates from the namespaces that exist when it runs:
- one user per **Active** `<prefix>-<ID>` namespace and declared service, with the rules of its template;
  a Vault path `clients/<ns>/<sa>` with a generated password; the SA bound to the `<prefix>-clients` role.
  Vault needs no wildcards: the templated policy only lets each SA read its own path, and only matching
  `<ns>/<sa>` pairs get one. `cart-api` without the suffix, or with another `<ID>`, gets nothing.
- the network access of the live instances: NetworkPolicy and Linkerd `MeshTLSAuthentication` /
  `AuthorizationPolicy` named `<fullname>-dynamic-clients`, managed by the build step (owned by the
  `-acl-scripts` ConfigMap, so they go with the release) and deleted when no instance is live.
- credentials of vanished instances (paths under a dynamic prefix that no user owns) are deleted.

**Deployer contract** (pods must never start before their user exists):
1. create the namespace `<prefix>-<ID>`;
2. `kubectl -n <release-ns> create job --from=cronjob/<fullname>-acl-sync <name>` and wait for it to **complete**:
   acl-sync starts the acl-apply Job and waits for it, so completion means the password is in Vault and the
   user is loaded on every node (about 30–40 s, mostly Vault Agent's 15 s render interval);
3. deploy the workloads (Vault Agent reads `clients/<ns>/<sa>` like any static client);
4. after deleting the namespace, run step 2 again to revoke the user and its credentials. The acl-sync
   CronJob (every 10 min) catches up on anything a deployer missed.

The deployer needs only `get` on that CronJob and `create`/`get` on Jobs in the release namespace, no Vault or
Redis rights. Concurrent triggers are safe: revisions are written with check-and-set (a loser rebuilds on top),
never while an acl-apply Job runs, and concurrent runs coalesce into one apply. The build/acl-sync
ServiceAccounts get a ClusterRole that can only `list` namespaces. Upgrading from an earlier 2.x: re-run
`vault/bootstrap.sh` so the build role may `list`/`delete` `metadata/<base>/clients/*` (without it, stale
dynamic credentials are only reported).

### Credentials in Vault
The chart never creates, mounts or references a Kubernetes Secret (asserted by test 01 on every rendered
variant, and by test 02 on the live namespace). Vault (KV v2) is the only credential store:

| Vault path (`<mount>/<base>/…`, base = `vault.kv.path`, default `<ns>_<release>`) | Written by | Read by |
|---|---|---|
| `infra/<identity>` `{password, password-previous?}` for `acl-admin`, `exporter-user`, `replica-user`, `sentinel-user`, `sentinel-peer` (+ `backup-user`) | build Job: generated **once**, never changed | reload/drift/apply Jobs (`acl-admin`, runtime auth), Redis pods (`exporter-user`), backup Job |
| `acl` (`users.acl`, `sentinel-users.acl`, `redis-infra.conf`, `sentinel-infra.conf`, revisions) | build Job (hashes only, plus the replication/Sentinel include files) | Redis pods, reload/drift Jobs |
| `clients/<ns>/<sa>` `{username, password, password-previous?, redis-address \| sentinel-addresses, …}` | build Job: password generated **once** (or yours, if you wrote it first) | the workload itself, with its own ServiceAccount |
| `dr-storage` (`RCLONE_CONFIG_*`) | you (once) | backup Job, Redis pods while restoring |

- **Login.** Every pod logs in with the Kubernetes auth method (`vault.auth.mount`) using a projected
  ServiceAccount token with the audience `vault.auth.audience`, to a role named `<prefix>-<role>`
  (`vault.auth.rolePrefix`, default `redis-ha-secure-<ns>-<release>`): `-build`, `-redis`, `-ops`,
  `-backup`. Each role has its own least-privilege policy (only the paths in the table).
- **Delivery: Vault Agent Injector.** The pods carry `vault.hashicorp.com/*` annotations. The injector
  (installed once per cluster, see [Install](#install)) adds `vault-agent-init` and, on the Redis pods, the
  `vault-agent` sidecar that re-renders on change. The agent configuration comes from ConfigMaps this chart
  renders (`vault.hashicorp.com/agent-configmap`, keys `config-init.hcl` + `config.hcl`: `vault.agent.configMapName`
  for the Redis pods, `<full>-vault-agent-ops` / `-hook` / `-backup` for the Jobs), so roles and templates stay
  in git. The injector supplies the Vault address and CA (`VAULT_ADDR`/`VAULT_CACERT`) and the agent image.
  Files land in the injector's memory volume `/vault/secrets` (`acl.mountPath`) with mode 0440. Jobs use
  `agent-pre-populate-only` (no sidecar); the Redis pods use `agent-init-first` (the DR restore init containers
  need the files). The exporter reads `REDIS_PASSWORD_FILE` and is told to reload after a rotation. Jobs
  source shell-quoted env files (`set -a; . file`). `vault.address` is used only by the build Job, which
  talks to the Vault API directly.
- **Generation.** The build Job talks to the Vault HTTP API with `curl` (role `<prefix>-build`). A Vault
  read error aborts the Job instead of being treated as "missing", so a live password is never regenerated.
  New values are written with check-and-set `cas=0` (create only).
- **Workloads.** Each catalog workload logs in with **its own** ServiceAccount to the role
  `<prefix>-clients` and reads `clients/<its-namespace>/<its-serviceaccount>`. A **templated policy**
  (`identity.entity.aliases.<accessor>.metadata.service_account_namespace/name`) makes any other path a 403,
  even for another catalog workload (test 02 proves it). The build Job keeps the role bound to exactly the
  catalog's ServiceAccounts. Its policy only allows `token_policies = [<prefix>-clients]` on that one role,
  so it can never grant anything else. Use whatever Vault client the workload already has: Vault Agent
  Injector annotations (as the chart does), the Vault CSI provider without `secretObjects`, or a Vault SDK. Example:
  ```yaml
  vault.hashicorp.com/agent-inject: "true"
  vault.hashicorp.com/role: redis-ha-secure-redis-redis-clients
  vault.hashicorp.com/agent-inject-secret-redis: secret/data/redis_redis/clients/orders/orders-api
  vault.hashicorp.com/agent-inject-template-redis: |
    {{- with secret "secret/data/redis_redis/clients/orders/orders-api" -}}
    REDIS_USERNAME={{ .Data.data.username }}
    REDIS_PASSWORD={{ .Data.data.password }}
    REDIS_ADDRESS={{ index .Data.data "redis-address" }}
    {{- end }}
  ```
  `vault.auth.clientAudience` (default empty) lets those workloads log in with their regular token.
- **Bring your own password.** Write `password` to `clients/<ns>/<sa>` before the first deploy. The
  build Job never changes an existing value.
- **Nothing manual per user.** Adding a catalog entry creates its Vault path, binds its ServiceAccount
  to the client role and loads the ACL user: one git change.
- Credentials of users that leave the catalog stay in Vault (their ACL user is removed). Delete the path if you want.

**One-time Vault setup** (per release, by whoever administers Vault): [vault/bootstrap.sh](vault/bootstrap.sh)
creates the policies and roles. It is idempotent and POSIX `sh`. Every `vault` command runs inside the Vault
server pod through `kubectl exec` (no local vault CLI), after `vault login` with the root token:
```bash
VAULT_ROOT_TOKEN=<token> vault/bootstrap.sh --namespace redis --release redis   # no VAULT_ROOT_TOKEN: prompted
#   --vault-namespace vault / --vault-pod vault-0 / --vault-container vault: where Vault runs (these defaults);
#   the login token file in the pod is removed on exit.
#   --local: use the local vault CLI instead (VAULT_ADDR + VAULT_TOKEN); also automatic without kubectl, e.g.
#   kubectl exec -i -n vault vault-0 -- sh -s -- --namespace redis --release redis < vault/bootstrap.sh
#   --dry-run prints the policies; --kv-mount/--kv-path/--auth-mount/--audience/--role-prefix match values.yaml;
#   --enable-kv / --configure-auth only for a fresh (e.g. dev) Vault.
```
The Kubernetes auth mount itself is normally configured by your platform already (token reviewer / issuer).

### Developer login (DEV ONLY: `acl.devUser`)
For a development environment only: one human login with a fixed username and password, e.g. for RedisInsight
on a developer PC. Off by default; enable it in the dev values only, never in production.
```yaml
acl:
  devUser:
    enabled: true
    password: devSaaS          # username defaults to "developer"
```
```bash
kubectl -n <ns> port-forward svc/<fullname>-haproxy 6379:6379   # HAProxy always reaches the master
# RedisInsight: 127.0.0.1:6379, username developer, the password above, no TLS
```
- Not a catalog (ServiceAccount) user: no Vault path, no NetworkPolicy/Linkerd access (port-forward needs none),
  Redis nodes only. The cluster gets only the SHA-256 of the password (rendered into the ACL files); the plaintext
  stays in the values and Helm's release Secret. Changing it = new value + deploy (no restarts).
- Default `acl.devUser.rules`: every key, read/write, INFO, CONFIG GET, CLIENT LIST, SLOWLOG GET. No pub/sub
  channels (Sentinel's `__sentinel__:hello`), no FLUSHALL/FLUSHDB, no admin commands. Rendering fails for an infra
  or catalog-style username, a missing password, or rules with `allchannels`, `&*`, `>pass`, `nopass`, `on/off`.
- Port-forward to a Redis **pod** instead of the HAProxy service and you may land on a replica (`READONLY` on writes).

### The `default` user
**Why `default` is password-less and probe-only (accepted design decision).** In redis-ha 4.39.0 every built-in
script (liveness/readiness/startup probes, the init container's master PING, the preStop failover hook,
split-brain-fix, HAProxy's built-in checks) takes its password from `$AUTH`/`$SENTINELAUTH`, which the
subchart can only fill from a **Kubernetes Secret** (`secretKeyRef`). There is no file- or Vault-based
alternative, and overriding the scripts would be a fork. So the subchart's auth is off (`redis-ha.auth: false`,
validated), its scripts connect unauthenticated, and `default` is `nopass` with **only** what they need:

| | Rules | Used by |
|---|---|---|
| Redis `default` | `resetkeys resetchannels -@all +ping +role +info +shutdown` | probes (PING/ROLE), preStop + split-brain-fix (INFO), split-brain reinit (SHUTDOWN), HAProxy checks (PING, INFO replication) |
| Sentinel `default` | `resetkeys resetchannels -@all +ping +sentinel\|get-master-addr-by-name +sentinel\|failover +sentinel\|reset` | liveness, init/preStop (get-master-addr, FAILOVER), split-brain-fix (RESET), HAProxy checks |

No keys, no channels, no CONFIG/ACL/SLAVEOF/PSYNC/SYNC/PUBLISH/SUBSCRIBE/CLIENT/EVAL/MONITOR/DEBUG (test 04,
and the reload preflight DRYRUNs it on every apply). Consequences:
- **Residual risk:** any identity that already passes Linkerd + NetworkPolicy (intra pods, ops Jobs, catalog
  workloads; in HAProxy mode catalog workloads through HAProxy to the master) can run `SHUTDOWN` on a Redis node
  or `SENTINEL FAILOVER`/`RESET`, and read `INFO`/`ROLE`, **without a password**. That is an availability risk
  (a node restart / failover), not data access. `AUTH default <anything>` grants nothing more.
- `protected-mode no` is required (validated): protected mode refuses every remote connection while `default` is `nopass`.
- Every other identity (replication, Sentinel, Sentinel peers, exporter, ops, backup, apps)
  authenticates with a Vault-held password.

### Infrastructure users

| User | Rules | Password |
|---|---|---|
| `replica-user` | `+psync +replconf +ping`. `masteruser`/`masterauth` on **every** node (any node can become a replica) | `infra/replica-user` |
| `sentinel-user` | `&__sentinel__:hello +multi +slaveof +ping +exec +subscribe +config\|rewrite +role +publish +info +client\|setname +client\|kill +script\|kill`. `sentinel auth-user/auth-pass` on **every** Sentinel | `infra/sentinel-user` |
| `sentinel-peer` (on Sentinels) | `&__sentinel__:hello +ping +publish +client\|setname +sentinel\|is-master-down-by-addr` via `sentinel sentinel-user/sentinel-pass` | `infra/sentinel-peer` |
| `exporter-user` | redis_exporter 8.8+ rule set, minus `+eval` and wildcard `+client` | `infra/exporter-user` |
| `acl-admin` | `ACL LOAD/LIST/SETUSER/DRYRUN/LOG`, `CONFIG GET/SET/REWRITE`, `CLIENT LIST/KILL`, Sentinel admin subset | `infra/acl-admin` |
| `backup-user` | see [Disaster recovery](#disaster-recovery) | `infra/backup-user` |
| catalog users on Sentinels | discovery only: `+sentinel\|get-master-addr-by-name +sentinel\|master(s) +sentinel\|replicas +sentinel\|sentinels`, `SUBSCRIBE +switch-master` | `clients/<ns>/<sa>` |
| `haproxy-user` | only while upgrading from 1.x (`nopass`, probe-only); removed automatically | none |

**Guard rails against known failure modes:**

| Failure mode | Guard |
|---|---|
| redis/redis#11063: `default` without rights breaks failover unless Sentinel uses `auth-user/auth-pass` | The build Job refuses to render a file unless `sentinel-infra.conf` has `auth-user` and `auth-pass` and `masteruser` is set, and unless `default` is `nopass` without keys/channels/`+@all`. The reload Job switches Sentinel/replication to the dedicated users, then **proves via `CLIENT LIST`** that every Sentinel link authenticates as `sentinel-user`/`sentinel-peer` and every replica as `replica-user`. Only after that does it run `ACL LOAD`. |
| redis/redis#9772: a Sentinel user missing a command silently breaks failover | Before touching the cluster, the reload Job loads the new files into a **throw-away local redis-server and redis-sentinel**. It aborts on syntax errors (which would otherwise crash-loop pods on their next restart) and runs `ACL DRYRUN` for every command Sentinel, replicas, probes, the exporter and the Jobs need (`SLAVEOF`, `CONFIG REWRITE`, `CLIENT KILL`, `SCRIPT KILL`, `PUBLISH/SUBSCRIBE __sentinel__:hello`, `PSYNC`, `REPLCONF`, `SENTINEL IS-MASTER-DOWN-BY-ADDR`, …). |
| `rename-command` breaking Sentinel | `disableCommands: []` (ACL denial instead). The chart refuses to rename CONFIG, SLAVEOF/REPLICAOF, CLIENT, INFO, PING, ROLE, PUBLISH, SUBSCRIBE, MULTI/EXEC, SCRIPT, ACL, SHUTDOWN, PSYNC, REPLCONF and AUTH. |

### Reload mechanism (no restarts, no failover)
`acl-reload` Job runs as **post-install** and **pre-upgrade / pre-rollback** (Argo CD: PostSync / PreSync). On upgrades it runs *before* workloads change, so new identities (e.g. `backup-user`) are live before `helm --wait` waits for the pods that use them. Running it post-upgrade deadlocked in testing (pods that need a new identity never became Ready). Steps:
1. The injected `vault-agent-init` renders the current revision and the passwords it needs from Vault
   into `/vault/secrets` (memory).
2. Init container `wait-for-mount` reads `kubectl logs -c acl-watch` of every Redis pod (RBAC: `get` on
   `pods`/`pods/log` for exactly those pod names). It waits until Vault Agent has rendered the same
   revision in every pod, so `ACL LOAD` can never load a stale file (typically ≤ `vault.agent.renderInterval`).
3. Preflight on throw-away local instances: parse the files, run the `ACL DRYRUN` matrix, and compute the expected normalized `ACL LIST`.
4. Stage the dedicated identities with `ACL SETUSER` on every node. Switch runtime auth with
   `CONFIG SET masteruser/masterauth`, `SENTINEL SET <m> auth-user/auth-pass` and
   `SENTINEL CONFIG SET sentinel-user/sentinel-pass`. Re-link changed replicas one at a time
   (`CLIENT KILL TYPE master` → partial resync), then verify via `CLIENT LIST`.
5. `ACL LOAD` on every Redis node and every Sentinel through the headless service
   (`<pod>.<release>-redis-ha.<ns>.svc`). Retry until the revision marker matches.
6. Verify `ACL LIST` is byte-identical on all nodes **and** equal to the expected file.
7. Check `CKQUORUM` on every Sentinel and confirm replication links are up. There is no `CONFIG REWRITE`:
   runtime auth is re-read from the Vault-rendered include files at every start, so `masterauth` is not
   written to the PVC by this chart (Sentinel itself still persists `auth-pass` in its own config file).

**acl-sync CronJob** (`acl.sync`, every 10 min): the same build + reload steps without a deploy. It applies
Vault-side changes (password rotation, a password you pre-provisioned, a deleted infra password that must be
regenerated) and exits early when nothing changed. It is two objects, because an injected init agent runs
either first or last, never between two steps: `acl-sync` (build container, role `<prefix>-build`, unmeshed)
writes the new revision to Vault and, only when it changed, creates a Job from the **suspended** CronJob
`<full>-acl-apply` (the reload pod, role `<prefix>-ops`, whose injected agent renders the new revision). It only acts when its catalog is the one the last deploy
recorded in Vault, and writes with check-and-set, so a sync running during a deploy can never undo the deploy.

**Manual ACL reload** (same checks as the Job):
```bash
kubectl -n redis delete job redis-redis-ha-acl-reload --ignore-not-found
helm template redis charts/redis-ha-secure -n redis -f <same values> --show-only templates/acl-reload-job.yaml \
  | kubectl -n redis apply -f -
kubectl -n redis logs -f job/redis-redis-ha-acl-reload -c acl-reload
```
Raw equivalent, for emergencies only. Wait until every pod's `acl-watch` log shows the new revision first.
```bash
PW=$(vault kv get -field=password secret/redis_redis/infra/acl-admin)
for i in 0 1 2; do for port in 6379 26379; do
  kubectl -n redis exec redis-redis-ha-server-$i -c redis -- sh -c \
    "REDISCLI_AUTH='$PW' redis-cli --no-auth-warning --user acl-admin -p $port ACL LOAD"
done; done
for i in 0 1 2; do kubectl -n redis exec redis-redis-ha-server-$i -c redis -- sh -c \
  "REDISCLI_AUTH='$PW' redis-cli --no-auth-warning --user acl-admin ACL LIST" | sha256sum; done   # must be identical
```

**Drift check.** The `acl-drift` CronJob (every 15 min) compares the following and fails on any
difference, which raises alert `RedisAclDriftCheckFailed`:
- `ACL LIST` of every node and Sentinel against each other and against the expected file (normalized through a local instance)
- the loaded revision against Vault's revision
- the revision Vault Agent rendered in every pod against Vault's revision
- runtime auth (`masteruser`, Sentinel connections never authenticated as `default`)

---

## 3. Operations

### Install
Prerequisites per cluster: Linkerd (with CNI on OpenShift) and the **Vault Agent Injector** pointing at your
Vault (HashiCorp's `vault` Helm chart, injector only):
```bash
helm upgrade --install vault-injector hashicorp/vault -n vault --create-namespace \
  --set server.enabled=false --set injector.enabled=true \
  --set global.externalVaultAddr=https://vault.example.internal:8200 \
  --set injector.image.repository=<registry>/hashicorp/vault-k8s \
  --set injector.agentImage.repository=<registry>/hashicorp/vault
```
```bash
# 1. Once per release, by a Vault admin (policies + Kubernetes auth roles, see "Credentials in Vault"):
vault/bootstrap.sh --namespace redis --release redis
# 2. Deploy. Namespaces listed in aclUsers must exist. Every password is generated IN Vault.
kubectl create namespace redis
helm dependency build charts/redis-ha-secure
helm upgrade --install redis charts/redis-ha-secure -n redis \
  -f charts/redis-ha-secure/values.yaml [-f charts/redis-ha-secure/values-haproxy.yaml] -f env/prod/catalog.yaml \
  --set vault.address=https://vault.example.internal:8200 --wait --timeout 20m
```
Set `vault.address` (used by the build Job; plus `vault.caCert` for a private CA and `vault.namespace` for Vault
Enterprise) and, if your Vault is not in namespace `vault`, `networkPolicy.egress.vault` (rendering fails when
`vault.address` is an in-cluster Service of another namespace: the blocked Vault Agents would log `connection
refused` on k3s, whose kube-router rejects, and time out elsewhere, with a healthy Vault). The chart targets
**fresh installs** (and in-place upgrades of its own 1.x releases); it has no data-migration tooling. **Argo CD:** point an Application at
`charts/redis-ha-secure` with these value files. Helm hooks map to PreSync (build) and PostSync (reload).
No Secret objects exist, so there is nothing for Argo to diff or prune. Helm itself stores its release
record as a Secret (`sh.helm.release.v1.*`, no credentials in it); use `HELM_DRIVER=configmap` if even that is
not allowed (Argo CD does not create it).

### Values layout
[values.yaml](charts/redis-ha-secure/values.yaml) holds production defaults only, in this order:

| Section | Contents |
|---|---|
| `global` | `imageRegistry` (air gap), `openshift` (`enabled`, `scc`), `redisSecure` (maxmemory %, HAProxy knobs, shared with the subchart) |
| `redis-ha` | the upstream subchart: Redis/Sentinel config, Linkerd + Vault injector **annotations**, exporter + acl-watch sidecars, HAProxy |
| `acl` | infra users' rules, `acl.mountPath` (`/vault/secrets`), reload / sync / drift Jobs |
| `aclUsers` | the catalog: empty here, one file per environment |
| `vault` | address (build Job), KV, auth roles, agent ConfigMap + resources, 1.x legacy import |
| `jobs` / `networkPolicy` / `linkerd` / `dr` | Job image and hardening, NetworkPolicy, Linkerd policy, backups/restore |

Environment-specific settings (sizes, catalog, Vault address) go in your own values file.
[values-demo.yaml](charts/redis-ha-secure/values-demo.yaml) is the Docker Desktop demo/test example.
Linkerd and Vault are wired **only through annotations** (`linkerd.io/inject`, `config.linkerd.io/*`,
`vault.hashicorp.com/*`); the chart validates the ones it depends on.

### Air-gapped install
1. Mirror every image in [images.txt](images.txt) into your registry (same repository path, without the source host).
2. Set `global.imageRegistry: <registry>`. The chart's own Job images (`jobs.kubectlImage`, `dr.storage.image`)
   follow it automatically.
3. The upstream subchart has no registry setting, so rewrite its literal image references once (the command is in
   images.txt). With `global.imageRegistry` set, rendering fails while any image still points elsewhere
   (test 01 renders the full HAProxy + DR variant this way).
4. Install the Vault Agent Injector and Linkerd from the same registry (their charts' image values). The
   injected agent image comes from the injector configuration, not from this chart.

### Upgrading 2.0.x → 2.1: Vault base path default
The default `vault.kv.path` changed from `redis-ha-secure/<ns>/<release>` to `<ns>_<release>`. A release
that relies on the default would move to an empty base and get **new passwords** (and its workloads a new path).
Before upgrading, pin the old base: `vault.kv.path: redis-ha-secure/<ns>/<release>` (`bootstrap.sh` re-runs then
need `--kv-path redis-ha-secure/<ns>/<release>`). New releases use the short default.

### Upgrading from 1.x (Kubernetes Secrets → Vault, in place, no password change)
Requires `vault/bootstrap.sh` for the release first. Two deploys, each one rolling restart:
1. **Step 1:** deploy 2.x **with** [values-vault-migration.yaml](charts/redis-ha-secure/values-vault-migration.yaml)
   (and without `values-phase1/2.yaml`, which no longer exist):
   - the build Job imports every password of the 1.x Secrets into Vault (only where Vault has none:
     infra Secret, `redis-acl-<sa>` / `passwordSecret`, DR storage), generates the
     dedicated users a phase-1 cluster did not have yet, and renders the ACL files;
   - the reload Job switches replication/Sentinel to the dedicated users and applies the ACLs at runtime to
     the pods still on the 1.x template (`ACL SETUSER` per line), then the pods roll onto the Vault template
     (injected Vault Agent, `protected-mode no`). Install the Vault Agent Injector first. The subchart still reads `$AUTH` from the **existing** 1.x infra Secret
     and `default` keeps its 1.x password during this step.
2. **Step 2:** deploy again **without** `values-vault-migration.yaml`: `default` becomes password-less at runtime
   (safe now, every pod has `protected-mode no`), the pods roll once more without any Secret reference, and
   the `legacy-cleanup` Job deletes the 1.x Secrets of the release namespace once every pod is on the new
   template. The 1.x `haproxy-user` compatibility user disappears with the next acl-sync.
3. Move each workload to its Vault path (`clients/<ns>/<sa>`, same password). Then set
   `vault.legacy.deleteClientSecrets: true` to delete the old `redis-acl-<sa>` / `passwordSecret` Secrets too.

Safety: a direct 1.x → 2.x deploy **without** step 1 is refused by the build Job before anything changes (the
1.x pods run Sentinel with `protected-mode yes`, which cannot be changed at runtime; switching their probes to the
password-less `default` would break the rollout). Measured on docker-desktop (HAProxy mode, phase 1, a client
writing every 200 ms through HAProxy with its 1.x credentials): step 1 240 s, step 2 242 s, write errors only during
the Sentinel failovers of the rolling restarts (about 8 s each), no password change for the client.

### Runbook: adding a user
1. Add an entry to `aclUsers`, or `roles.redis` to the team's GitOps project file (concrete namespace,
   ServiceAccount, prefixes/channels) in git.
2. Sync / `helm upgrade`. The build Job generates the password in Vault (`clients/<ns>/<sa>`, or keeps the one
   you wrote there first) and binds the ServiceAccount to the `<prefix>-clients` role. The reload Job loads the
   user on every node. NetworkPolicy and Linkerd identities update automatically.
3. The workload reads `clients/<ns>/<sa>` from Vault with its own ServiceAccount (role `<prefix>-clients`) and
   configures a Sentinel-aware client with `sentinel-addresses`, `sentinel-master-name`, `username` and
   `password` (HAProxy mode: `redis-address`). The same credentials work for the Sentinels.
4. Verify with `scripts/03-acl-dryrun.sh`.

### Runbook: password rotation (dual-password window, Vault only, no deploy)
| Step | Action | Redis-level equivalent |
|---|---|---|
| 1 | `scripts/rotate-password.sh start <mount>/<base>/clients/<ns>/<sa>` sets `password-previous` to the old value and `password` to a new one. The next acl-sync (≤ 10 min, or `kubectl create job --from=cronjob/<release>-redis-ha-acl-sync now`) applies it | `ACL SETUSER u >new` on **every** node (both hashes are in the file) |
| 2 | The workload picks up the new `password` (its Vault Agent re-renders; restart it if it reads the password only at start) | — |
| 3 | `scripts/rotate-password.sh finish <same path>` deletes `password-previous`; the next acl-sync applies it | `ACL SETUSER u <old` on **every** node |

- Infra users: the same with `<mount>/<base>/infra/<identity>`. The reload step also updates `masterauth`
  and Sentinel `auth-pass`/`sentinel-pass` at runtime, `acl-admin` falls back to `password-previous` during the
  window, and the exporter reloads its password file.
- `rotate-password.sh` needs the `vault` CLI (or `VAULT_CMD`, e.g. `kubectl exec -i … -- vault`). Values travel
  as JSON on stdin, never on a command line. Any other tool that writes the same two keys works too.
- Never run `ACL SETUSER`/`ACL SAVE` by hand. The file is read-only and the next `ACL LOAD` reverts manual changes,
  and the drift check flags them.

### Failover test procedure
`scripts/05-failover-test.sh`:
1. Record the master and the `ACL LIST` digest of every node.
2. `SENTINEL FAILOVER mymaster` (as `acl-admin` on a Sentinel).
3. Wait for a new master address. All 3 Sentinels must agree, the new master must show `connected_slaves:2`, and the old master must re-join as a replica.
4. The `ACL LIST` digest must be identical on all nodes and equal to the pre-failover digest (ACLs come from the file, not replication).
5. Replicas must be linked as `replica-user` and no Sentinel link may use `default`.
6. App users perform Sentinel discovery from their own namespaces (NetworkPolicy and the Linkerd path),
   write to the new master, and still get NOPERM where expected.

### Disaster recovery

#### What protects against what

| Failure | Protection | RPO | RTO |
|---|---|---|---|
| Redis process / pod crash | AOF `everysec` on the PVC, restart | ~1 s | seconds |
| Master pod or node lost | Sentinel failover to a replica (hard anti-affinity, PDB) | ~1 s (async replication; see the failover measurements) | ~10-15 s |
| One PVC lost or corrupt | Pod restarts empty and full-syncs from the master | 0 | minutes |
| **Logical damage** (`FLUSHALL`, bad deploy, wrong key deleted) | Replicated instantly to every node, so only a **backup** helps | backup interval | restore runbook R2 |
| **All PVCs, namespace, or cluster lost** | Off-cluster backup, then bootstrap restore (R1) | backup interval (default 1 h) | install time + download (minutes) |
| Region / object store lost | Bucket replication to a 2nd region (storage-side), optional warm standby (below) | backup interval | R1 in the other region |
| Credentials lost (ACL catalog, passwords) | Git (catalog) + Vault (its own backup/replication). Not part of the data backup | 0 | `helm install` |

Replication and Sentinel are **high availability, not disaster recovery**. Everything below
covers the bottom four rows.

#### Backups (`dr.backup.enabled`)
A CronJob (`<release>-redis-ha-dr-backup`, hourly by default) runs two containers:
1. **snapshot** (the Redis image): picks the **connected replica with the highest replication offset**
   (`ROLE`) and runs `redis-cli --rdb` as `backup-user`. That is `REPLCONF rdb-only 1` + `SYNC`, so the fork
   happens on the replica, never on the master (`dr.backup.source: any` allows a fallback to the master).
   The file is verified with `redis-check-rdb` (structure + CRC64), then `backup.meta` (source, offset,
   Redis version, keyspace) and `SHA256SUMS` are written.
2. **upload** (rclone): copies to `<dr.storage.remote>/<backup-id>/` (id = UTC `YYYYMMDDTHHMMSSZ`),
   runs `rclone check` against the local files, updates `<remote>/LATEST`, then applies retention:
   delete backups older than `retention.days` but **always keep the newest `retention.keepLast`**, so
   failing backups never prune the last good ones.

Design choices (best practices):
- **Off-cluster, other failure domain.** Any rclone backend (S3, GCS, Azure Blob, MinIO, ...),
  configured only through `RCLONE_CONFIG_<REMOTE>_*` keys in Vault (`<base>/dr-storage`), rendered by the
  injected Vault Agent as an env file into the backup Job (role `<prefix>-backup`) and, while restoring, the Redis pods. Use a
  bucket in another region/account, or enable bucket replication.
- **Immutable and encrypted.** Turn on bucket versioning + Object Lock (WORM), give the backup
  credential write-only access, and set `retention.days: 0` to let the bucket lifecycle expire objects.
  Use server-side encryption (KMS) and, optionally, an rclone `crypt` remote for client-side encryption.
  The crypt password lives in Vault with the other keys (and must survive the loss of this cluster).
- **Least privilege.** `backup-user` = `-@all +ping +role +info +sync +replconf`
  (verified with ACL LOG on Redis 8.8; the reload preflight DRYRUNs it, including the denials for
  `PSYNC`, `GET`, `CONFIG`, `FLUSHALL`). `SYNC` streams the whole dataset, so treat `infra/backup-user` like a
  read-all credential. The backup ServiceAccount is authorized by Linkerd on the Redis port **only**
  (not Sentinel, not HAProxy).
- **RDB over AOF for backups.** One compact, self-checking, point-in-time file, restorable on the same or a
  newer Redis version (RDB format 12 on 8.x cannot be read by older versions).
- **Not CSI volume snapshots.** A snapshot of a running PVC is only crash-consistent and is bound to the
  cluster/zone. Velero can still back up the Kubernetes objects, but this chart is GitOps-installed anyway.
- **Monitored.** Alert on the Job's `[dr-upload] uploaded` log line (rule `RedisBackupMissing`), plus
  `RedisRdbSaveFailed` / `RedisAofWriteFailed` for local persistence (see [Monitoring](#4-monitoring)).
- **Tested restores.** A backup that has never been restored is not a backup. Run test 09
  (or runbook R1 into a scratch namespace) regularly, for example monthly.

Storage credentials example (S3, written to Vault once, never in git or in a Kubernetes Secret):
```bash
vault kv put secret/redis_redis/dr-storage \
  RCLONE_CONFIG_S3_TYPE=s3 RCLONE_CONFIG_S3_PROVIDER=AWS RCLONE_CONFIG_S3_REGION=eu-west-1 \
  RCLONE_CONFIG_S3_ACCESS_KEY_ID=... RCLONE_CONFIG_S3_SECRET_ACCESS_KEY=... RCLONE_CONFIG_S3_SERVER_SIDE_ENCRYPTION=aws:kms
# values: dr.storage.remote: "s3:acme-redis-backups/prod/redis", dr.backup.enabled: true
```
The build Job refuses `dr.*` while that path has no `RCLONE_CONFIG_*` key. Better still: let Vault issue
short-lived storage credentials (AWS secrets engine) into that path with your own automation.
On-demand backup (for example before a risky deploy):
`kubectl -n redis create job --from=cronjob/redis-redis-ha-dr-backup dr-backup-manual-$(date +%s)`.

#### Restores: bootstrap an empty cluster (`values-dr-restore.yaml`)
Redis can only load a snapshot at startup, and **with `appendonly yes` Redis " + GE + " 7 loads only the AOF
directory**. When the directory is missing, it creates a new **empty** AOF and ignores `dump.rdb`, so a
naive "copy dump.rdb into /data" restore comes up healthy and empty. The overlay adds two init containers
to **every** Redis pod (after the chart's `config-init`):
1. `dr-restore-fetch` (rclone): **only if `/data` holds no `dump.rdb` and no `appendonlydir`**, downloads
   `<remote>/<backupId>/` and verifies `SHA256SUMS`.
2. `dr-restore-install` (the Redis image): `redis-check-rdb`, then installs the snapshot as the **base of a
   new multi-part AOF** (`appendonlydir/appendonly.aof.1.base.rdb` + a one-line manifest) and as `dump.rdb`.
   The AOF directory is moved into place first, atomically, so an interrupted install can never leave a
   state that a restart would load as empty. A marker `/data/.dr-restored-from` records the backup.

Every pod restores the same pinned backup, so whichever pod becomes master has the data, and replicas
full-sync from it anyway. Pods that already have data (normal restarts) skip both steps.
`backupId` must be explicit (`latest` is rejected): with GitOps, the restored point in time is reviewable,
and pods started at different times cannot pick different backups. ACL users are **not** in the backup.
They come from the catalog and Vault as usual, so the restored cluster enforces today's ACLs.
Rendering fails if the init containers, the ConfigMap name or the image do not match. The injected
`vault-agent-init` runs first (`agent-init-first`, validated) and renders `/vault/secrets/rclone.env` for `dr-restore-fetch`.

**R1: total loss / new cluster**
1. Recreate the prerequisites: namespace, client namespaces, Vault reachable with the release's roles
   (`vault/bootstrap.sh`) and its `<base>` data (or the passwords are regenerated and clients must re-read them).
2. Find the backup: `rclone cat s3:acme-redis-backups/prod/redis/LATEST` (or `rclone lsf` for an older one).
3. `helm install redis charts/redis-ha-secure -n redis -f values.yaml [-f values-haproxy.yaml] -f values-dr-restore.yaml --set dr.restore.backupId=<id>`
4. Verify: `kubectl logs <pod> -c dr-restore-install` on every pod, `INFO keyspace` equal on all nodes and
   matching `keyspace_at_snapshot_approx` in `backup.meta`, then application smoke tests.
5. Remove `values-dr-restore.yaml` (one rolling restart with the usual preStop failover). The
   `RedisDrRestoreStillEnabled` rule reminds you after 24 h.

**R2: logical damage on a running cluster** (`FLUSHALL`, bad deploy). Downtime: everything written
since the backup is lost, so first decide between this and an application-level fix.
1. Stop writers (scale the apps down, or remove their AuthorizationPolicy).
2. Take an on-demand backup anyway (forensics), then pick the last good `backupId` from **before** the damage.
3. `helm uninstall redis -n redis`, then `kubectl -n redis delete pvc -l app=redis-ha,release=redis`.
   Every credential lives in Vault, so nothing is lost with the namespace's objects.
4. Continue with R1 step 3. Test 09 runs exactly this path.

Selective restore (a few keys): restore into a **scratch release/namespace** with R1, then copy the keys
(`DUMP`/`RESTORE`) into production.

### OpenShift (`values-openshift.yaml`)
Prerequisites: Linkerd with the **CNI plugin** (`linkerd-init` needs NET_ADMIN/NET_RAW, which no default SCC grants),
and the client workloads' own ServiceAccounts bound to `nonroot-v2` (`oc -n <ns> adm policy add-scc-to-user nonroot-v2 -z <sa>`).

| Topic | Default OpenShift behavior | What the overlay does |
|---|---|---|
| SCC | `restricted-v2`: namespace-assigned UIDs only. The Linkerd proxy's fixed UID 2102 is rejected | Binds the release's SAs (Redis, HAProxy, ACL build hook, reload/drift/sync, DR backup) to `nonroot-v2` via its "use" ClusterRole (`global.openshift.scc.clusterRole`) |
| UIDs | The subchart strips `runAsUser`/`runAsGroup`/`fsGroup` when it detects OpenShift (`adaptSecurityContext: auto`) | Sets it to `disabled`. `nonroot-v2` assigns no UID, so stripping would make the Redis image (default user root) fail `runAsNonRoot`. The chart refuses the combination |
| Sidecars / init containers | n/a | Exporter, acl-watch and DR restore containers take the UID from the pod securityContext (one place to adapt) |
| DNS egress | DNS pods in `openshift-dns` listen on **5353** (the Service maps 53 to 5353) | `networkPolicy.egress.dns` + `dnsPorts: [53, 5353]`. The chart refuses OpenShift without 5353 |
| Hardening | `nonroot-v2` requires drop ALL, no privilege escalation, seccomp `runtime/default` | Already the chart's defaults. Nothing to relax |

Without Linkerd, pods can run under plain `restricted-v2` with namespace-assigned UIDs. The overlay
documents those overrides at the bottom (`adaptSecurityContext: force`, Job UIDs `null`); that path is untested.
Test 01 renders the overlay with `--api-versions security.openshift.io/v1` (so the subchart believes it runs
on OpenShift) and asserts the UIDs, the SCC bindings, the DNS rule and the negative cases. It has **not** run on a real OpenShift cluster.

### Pitfalls
- `subPath` mounts never see re-rendered files. The injector mounts `/vault/secrets` whole; never remount it with `subPath`.
- ACL rules are additive. Every generated line starts with `reset`, so `ACL LOAD` gives the exact state.
- `ACL LOAD` is atomic per node, but a node reloads only when told to, and it must not load a file Vault Agent has
  not re-rendered yet. That is why the Job waits for `acl-watch` before running `ACL LOAD`.
- An invalid `aclfile` makes Redis exit at startup, so a bad rule would crash-loop pods on their next restart.
  The preflight load catches this before anything is applied.
- `requirepass` is ignored when `aclfile` is set. `masterauth`/`auth-pass` come from the Vault-rendered include
  files at every start; the reload no longer runs `CONFIG REWRITE`. Sentinel still rewrites its own config file
  on `SENTINEL SET` (plaintext `auth-pass` in `/data/conf/sentinel.conf` on the PVC): encrypt the PVC storage class.
- Vault and the injector webhook must be reachable for a pod to **start** (vault-agent-init) and for deploys/syncs.
  The webhook's `failurePolicy` decides what happens while it is down: `Ignore` starts pods WITHOUT an agent
  (Redis then fails on the missing ACL file and restarts), `Fail` blocks pod creation. Running pods keep
  their rendered files and keep serving during a Vault outage; only their re-render, new pods and the Jobs wait.
- `protected-mode no` is required with the password-less `default`. Never expose 6379/26379 outside the mesh.
- Keep `vault.hashicorp.com/agent-inject-secret-*` annotations off the chart's pods: their templates come from
  the agent ConfigMap (`agent-configmap`), which takes precedence over inline templates.
- Never give any user `&*`/`allchannels` on Sentinel-monitored nodes. Forged `__sentinel__:hello` messages can redirect Sentinels.
- `+@read` includes `SCAN`/`RANDOMKEY`, which return key *names* outside the user's patterns. Add
  `acl.appUserExtraRules: ["-scan", "-randomkey"]` if tenants must not enumerate each other's key names.
- Some Sentinel-aware clients verify the master with `ROLE` or `INFO replication`. If yours does, add
  `extraRules: ["+role"]` (or `"+info"`) to that user.
- `SENTINEL SET … auth-pass` drops Sentinel's links, which reconnect within about 1 s. The reload therefore applies it on every run, which is
  harmless as long as `down-after-milliseconds` (10 s) is longer than the reconnect time.
- The redis_exporter `+arcount` grant exists only on Redis ≥ 8.8, and an unknown command makes the whole ACL file invalid.
  Re-check `acl.infraRules` when changing major/minor Redis versions (the preflight will tell you).
- The HAProxy PDB is rendered by the chart even when HAProxy is disabled. It is therefore `{}` by default.
- The Linkerd `opaque-ports` annotation replaces the default list. NetworkPolicies must also allow 4143 for meshed opaque traffic.
- `helm upgrade` of a release whose StatefulSet was scaled to 0: the pre-upgrade reload hook runs while
  no Redis pod exists. It runs the preflight and then exits (pods render the current revision when they start).
  If only **some** pods are missing, the hook still waits and fails: that cluster is degraded, so fix it first.
- Jobs in a meshed namespace need native sidecars (Kubernetes ≥ 1.29) or they never complete.
- **Stock upstream HAProxy config without `maxconn`** (likely your current prod): HAProxy sizes maxconn
  from the file-descriptor limit (about 524k) and pre-allocates memory for it. With a small memory limit
  (64Mi), it was OOMKilled in our legacy fixture. Set `haproxy.resources` generously or set a `maxconn`, as this chart does.
- Kubernetes ≥ 1.35 refuses cgroup v1 nodes. kind on Docker Desktop with an older WSL kernel needs `kindest/node:v1.34.x`.

---

## 4. Monitoring
redis_exporter runs as an extra container (`exporter-user`). The chart ships no Prometheus Operator objects;
metrics are collected through scrape annotations:

- **Elastic EDOT** (`values-edot.yaml`). The Redis pods (`:9121`) and HAProxy pods
  (`:9101`) carry standard `prometheus.io/scrape|port|path` annotations. The EDOT Collector's
  `prometheusreceiver` discovers them with
  [docs/monitoring/edot/collector.yaml](docs/monitoring/edot/collector.yaml) (validated with
  `otelcol-contrib validate`, v0.164.0). The exporter keeps the Redis credentials, so the collector
  needs none, and ACL-denial metrics stay available (the OTel `redisreceiver` has none).
  The alerts become Kibana rules: [docs/monitoring/edot/kibana-alerts.md](docs/monitoring/edot/kibana-alerts.md)
  (same thresholds; ES|QL). There is no kube-state-metrics, so the backup/drift/reload alerts use the jobs' own log
  lines (`[dr-upload] uploaded`, `[acl-drift] OK:`/`DRIFT:`, `[acl-reload] ERROR`).
  Set the collector's namespace in `networkPolicy.monitoring.from`, and authorize it in Linkerd
  (`linkerd.monitoring.serviceAccounts` if meshed, `linkerd.monitoring.networks` CIDRs if not).
  Run the scrape in one collector Deployment, not the per-node DaemonSet.

Recommended alerts (Kibana rules in [kibana-alerts.md](docs/monitoring/edot/kibana-alerts.md); the
expressions are the PromQL equivalents for any Prometheus-compatible backend):

| Alert | Expression (abridged) |
|---|---|
| RedisMemoryHigh | `redis_memory_used_bytes / redis_memory_max_bytes > 0.8` |
| RedisOutOfMemoryErrors | `increase(redis_errors_total{err="OOM"}[5m]) > 0` |
| RedisEvictingKeys | `increase(redis_evicted_keys_total[5m]) > 0`, rendered only when the policy evicts |
| RedisRejectedConnections | `increase(redis_rejected_connections_total[5m]) > 0` |
| RedisMemoryFragmentationHigh | `redis_mem_fragmentation_ratio > 1.5` (with used memory > 100MB) |
| RedisFailoverOccurred / RedisNoOrMultipleMasters | more than one pod was master within 15m / master count ≠ 1 |
| RedisReplicationBroken / RedisMissingReplicas | `redis_master_link_up == 0` / `connected_slaves < 2` |
| RedisAclAuthFailures | `increase(redis_acl_access_denied_auth_total[5m]) > 5` (then inspect `ACL LOG`) |
| RedisAclPermissionDenied | cmd/key/channel denials > 0 |
| RedisAclDriftCheckFailed | no **successful** drift run for 1 h (`kube_cronjob_status_last_successful_time`). One transient failure, for example during a node restart, does not page |
| RedisAclReloadFailed | kube-state-metrics `kube_job_status_failed` for the reload Job |
| HAProxyNoRedisMaster / HAProxyMultipleRedisMasters | `haproxy_backend_active_servers{proxy="bk_redis_master"}` == 0 for 30 s / > 1 |
| HAProxySentinelChecksDown / HAProxyPodsDisagree | < 2 Sentinels answer / pods route to different masters |
| HAProxyConnectionsNearLimit / HAProxyRejectingConnections | sessions > 80 % of maxconn / quorum-routing refusals |
| RedisDown | `redis_up == 0` |
| RedisRdbSaveFailed / RedisAofWriteFailed | `redis_rdb_last_bgsave_status == 0` / `redis_aof_last_write_status == 0 or redis_aof_last_bgrewrite_status == 0` |
| RedisBackupMissing | no **successful** `dr-backup` run for 3 h, or never. Only with `dr.backup.enabled` |
| RedisDrRestoreStillEnabled | the restore overlay has been in place for 24 h |

---

## 5. Tests
All scripts are bash. On Windows, run them from Git Bash. Secrets are never printed; passwords are piped to `redis-cli` through stdin.
The live tests need a Vault: `scripts/ci/vault-dev.sh <ns>/<release>` starts a throw-away dev-mode Vault in
namespace `vault`, installs the Vault Agent Injector and runs `vault/bootstrap.sh` (its root token never leaves
the Vault pod). The live tests deploy with `values-demo.yaml` (`EXTRA_VALUES`). The scripts read
credentials from it with `kubectl exec`.

| Script | What it proves |
|---|---|
| `scripts/01-lint-template.sh` | `helm lint --strict` and `helm template`. **No Kubernetes Secret created or referenced in any variant** (base, HAProxy, DR backup/restore). Rendered config assertions (aclfile, protected-mode, Vault Agent Injector annotations + agent ConfigMaps, no chart-owned agent containers, Linkerd skip of 8200, maxmemory, no subPath, opaque ports, limits and securityContext on every container, rule rendering, `nopass` probe-only `default`). Negative tests: wildcard namespace, subchart auth from a Secret, `protected-mode yes`, Secret refs in extra containers, missing injector annotations / init-first, wrong secret-volume-path, 8200 not skipped, Vault audience/ConfigMap mismatch, removed keys (`migration`, `monitoring`, top-level `openshift`), missing vault.address, public images with `global.imageRegistry`, 1.x values, rename CONFIG, requests≠limits, opaque ports, unsafe channel, HAProxy default config, quorum, plus the maxmemory table. Air-gapped render (every image from the registry, images.txt complete), upgrade-step-1 overlay, DR, OpenShift (simulated OpenShift API, `scripts/ci/check-openshift.py`) and EDOT overlay assertions. No cluster needed. |
| `scripts/ci/kind-up.sh` | Local cluster: kind (1 control plane + 3 workers, one per zone) with Calico so NetworkPolicy is enforced |
| `scripts/02-deploy-verify.sh` | Deploy and check: anti-affinity, PDB, `INFO replication`, `SENTINEL MASTER` / `CKQUORUM` on every Sentinel, identical memory config, identical ACLs, revision rendered == loaded, **no Kubernetes Secret in the namespace**, credentials in Vault (a pre-provisioned password is kept), client pods that read their credentials from Vault with their own ServiceAccount, a cross-tenant Vault read denied, Sentinel-aware clients from their namespaces, and that a non-catalog namespace is blocked by NetworkPolicy |
| `scripts/03-acl-dryrun.sh` | Catalog-driven `ACL DRYRUN` on every node: allowed/denied keys (`~`, `%R~`, `%W~`), channels, dangerous/admin commands, scripting, Sentinel discovery vs. admin. Real AUTH of every user on every Redis node and Sentinel |
| `scripts/04-default-user-rejected.sh` | The password-less `default` (= unauthenticated access) gets NOPERM for everything except the probe commands (Redis and Sentinel), `AUTH default <anything>` grants nothing more, `default` is `nopass`, and no infra link uses `default` |
| `scripts/05-failover-test.sh` | `SENTINEL FAILOVER`, then identical ACLs on the new master, replication users, and app users still working |
| `scripts/06-acl-reload-test.sh` | Add a user (password generated in Vault, no Secret), rotate its password **in Vault only** (dual window, applied by acl-sync -> acl-apply without a deploy), remove it. Pod UIDs, restart counts and process `run_id`s stay unchanged, with no failover |
| `scripts/07-haproxy-test.sh` | HAProxy mode (`HAPROXY=1`): one master UP and Sentinel agreement on every HAProxy pod, HAProxy holds no credential and its checks (as `default`) are never denied, persistent-connection failover (0 READONLY, lost-write count reported), quorum routing, readiness-gated broken rollout + repair, no restarts |
| `scripts/09-dr-test.sh` | Disaster recovery end to end, against a throw-away S3 endpoint (`rclone serve s3`), storage keys in Vault `dr-storage`: backup Job snapshots a **replica** as `backup-user`, uploads, checks and updates LATEST. Then `helm uninstall` + every PVC deleted, and bootstrap restore with `values-dr-restore.yaml`: every pod restores the pinned backup, keyspace identical on all nodes, string/hash/**stream**/list/zset/TTL restored, post-backup write absent, ACLs enforced, AOF based on the snapshot, replication healthy. A restarted pod skips the restore, removing the overlay keeps the data, and a new backup succeeds |

```bash
scripts/01-lint-template.sh
KIND=kind scripts/ci/kind-up.sh
scripts/ci/vault-dev.sh redis/redis
scripts/02-deploy-verify.sh && scripts/03-acl-dryrun.sh && scripts/04-default-user-rejected.sh \
  && scripts/05-failover-test.sh && scripts/06-acl-reload-test.sh
```

### Validation record

#### 2.0 (credentials in Vault)
Docker Desktop (Kubernetes 1.32.2, single node, Linkerd edge-26.9.1 enforcing `Server`/`AuthorizationPolicy`),
Vault 1.21.4 in dev mode (`scripts/ci/vault-dev.sh`), Vault Agent 1.21.4:

| Check | Result |
|---|---|
| 01 lint/template + negative tests (no cluster) | 157/157: no Secret created or referenced in any variant |
| Fresh install, direct mode: 02 / 03 / 04 / 05 / 06 | 39/39 / 245/245 / 103/103 / 19/19 / 20/20 |
| 06: rotation in Vault only | applied by the acl-sync CronJob, no deploy; old password accepted during the window, rejected on every node after `finish`; 2 upgrades + 2 syncs without a pod restart or failover |
| Templated client policy | a catalog SA reads its own `clients/<ns>/<sa>`; reading another tenant's path returns 403 |
| HAProxy mode (release upgraded from 1.x): 02 / 07 / 08 / 09 | 43/43 / 37/37 / 21/21 / 41/41 |
| 07 failover through HAProxy | old connection closed 12 s after `SENTINEL FAILOVER`, 0 READONLY, ~1 s of acknowledged writes lost (unchanged from 1.x) |
| Upgrade 1.x (phase 1, HAProxy) → 2.0 in place, client writing every 200 ms with its 1.x credentials | step 1 240 s, step 2 242 s; errors only in the Sentinel failovers of the rolling restarts (~8 s each); every password imported, none changed; 1.x Secrets deleted automatically after step 2; compatibility user removed by the next acl-sync |
| Direct 1.x → 2.0 upgrade without step 1 | refused by the build Job before any change (StatefulSet generation unchanged) |
| acl-sync with a stale catalog (sync running during a deploy) | nothing written (no ACL revision, no client role or Vault path change) |
| Demo (`run-demo.sh up` + `AUTO=1 tour`) in a scratch namespace | 26/26, apps / dashboard / S3 store read Vault, no Secret |

Found and fixed by these runs: Redis returns `-DENIED` for every remote connection while `default` is
`nopass` and `protected-mode yes` (now validated `no`; the 1.x upgrade switches it at runtime before
touching `default`), the subchart's shared probe ConfigMaps flip at the same moment as the StatefulSet (hence
the two-step upgrade and the guard), and the acl-sync/deploy race above.

#### 1.x (historical, Kubernetes-Secret design)
Validated on kind (Kubernetes 1.34.11, 1 control plane + 3 workers, Calico enforcing NetworkPolicy):

| Check | Result |
|---|---|
| 01 lint/template, both phases plus negative tests | 70/70 |
| 02 phase 1 (install) | 35/35 |
| 03 phase 1 | 245/245 |
| 05 phase 1 | 17/17 (failover 13 s) |
| 06 phase 1 | 18/18 (4 upgrades, 0 restarts, same run_ids, no failover) |
| Phase 1 → 2 in **one** upgrade | reload Job staged, switched, verified via CLIENT LIST, then demoted `default` |
| 02 phase 2 | 35/35 |
| 03 phase 2 | 245/245 |
| 04 phase 2 | 109/109 |
| 05 phase 2 | 19/19 |
| 06 phase 2 | 18/18 |
| `ACL LOG` after all phase-2 tests | no denials for replica-user / sentinel-user / sentinel-peer / exporter-user / probe commands of `default` |
| Master pod deleted in phase 2 | preStop failover in 8 s (with the demoted Sentinel `default`). The pod restarted from the include files and rejoined as replica-user. Sentinel peers authenticated as sentinel-peer |
| Rollback 2 → 1 | 02 35/35, 05 17/17 |
| Drift CronJob | OK when clean. Fails on a rogue `ACL SETUSER` on one node |
| Unplanned restart of the whole cluster (Docker Desktop) in phase 2 | All pods came back on their own, with no manual action. Phase 2 runtime auth (`masteruser`, Sentinel `auth-user`/`sentinel-user`) was restored from the include files. 02 34/34, 04 109/109, drift OK. One drift run that started while the pods were still down failed ("unreachable"). This led to the drift check's 120 s readiness grace period and the "last successful run" alert. |
| HAProxy variant (phase 2) | health checks UP as haproxy-user. Client writes through HAProxy and gets NOPERM outside its prefix. Direct 6379 blocked by NetworkPolicy |
| redis_exporter as exporter-user | `redis_up 1`, no ACL denials |

**HAProxy iteration (kind, phase 2, HAProxy mode):** 01 115/115 (incl. `haproxy -c` on the real binary),
02 39/39, 03 203/203, 04 109/109, 05 19/19, 07 36/36. Bugs found and fixed by these runs:
the reload hook was post-upgrade (deadlock with new identities), Redis 8 Sentinel rejects `QUIT`
(Sentinel checks never passed; quorum routing correctly refused clients), and readiness now gates on the
full routing condition. 06 (HAProxy mode) and 08 (migration) were written, but their final runs are not yet
recorded. 06 failed once on a test bug (it expected catalog users on Sentinels), now fixed.

**Docker Desktop (Kubernetes 1.32.2, single node, Linkerd edge-26.9.1 enforcing `Server`/`AuthorizationPolicy`,
HAProxy mode, run via `scripts/run-all.sh`):** 02 phase 1 38/38, 03 phase 1 203/203, 02 phase 2 38/38,
03 phase 2 203/203, 04 109/109, 05 19/19, 06 18/18 (hot reload, no restarts), 07 35/36, 08 19/20.
- The 07 miss was HAProxy restarts left over from the cold install (the readiness/liveness trade-off above).
  The check now only counts restarts that happen after the test starts. It was not re-run.
- The 08 miss was a test bug: `RPUSH` seeding is not idempotent across re-runs. The list was identical on the source and
  the target (`a,b,c` ×3). The check now compares against the source.
- Failover through HAProxy and the mesh: 0 READONLY, about 0.7 s of acknowledged writes lost, old sessions closed after 11 s.
- Linkerd identities were enforced live: intruder namespace denied, catalog clients allowed via HAProxy, and hook Jobs completed with native sidecars.
- Not covered: NetworkPolicy (Docker Desktop does not enforce it; it was validated on kind/Calico instead).

**Disaster recovery (docker-desktop, phase 2, HAProxy mode, Linkerd enforcing):** 09 39/39
(backup from a replica, uninstall + all PVCs deleted, bootstrap restore of 3 516 keys incl. a stream on all
3 nodes, idempotent restart, overlay removal, new backup), 01 142/142 (27 DR assertions/negative tests).
- Verified by hand on Redis 8.8.4: the `backup-user` rules (ACL LOG empty), and that an RDB installed as
  the AOF base + manifest loads with `appendonly yes` and survives a restart.
- Retention verified with a local rclone remote: old backups pruned, `keepLast` floor honored, and a tampered
  snapshot refused.
- Found and fixed by these runs: the pre-upgrade reload hook waited forever when the StatefulSet was
  scaled to 0 (now: preflight, then exit), verified live in both directions.

**Demo (docker-desktop, `AUTO=1 demo/run-demo.sh tour`):** 25/25. ACL matrix for 5 identities, intruder blocked
by Linkerd, Sentinel failover under load (~8.6 s writer outage), backup from a replica, rogue-deploy disaster
replicated to every node, in-place restore (all PVCs deleted) back to the backup's point in time, overlay removal.

**Not validated on a live cluster** (rendered and asserted only):
- Prometheus Operator: the `PodMonitor` / `PrometheusRule` objects (metric names were checked against the redis_exporter v1.97.0 source).
- External Secrets Operator: simulated with a pre-created Secret.
