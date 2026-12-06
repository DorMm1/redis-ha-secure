"""Interactive dashboard for the redis-ha-secure demo (standard library only).

Reads cluster state directly from every Redis node and Sentinel (as acl-admin), the
demo apps' /stats, the DR object store and the Kubernetes API, and offers the demo
actions: ACL playground, Sentinel failover, kill the master pod, on-demand backup, and
a "rogue deploy" that deletes every order (a logical disaster that replication copies
everywhere). Demo only: it holds the acl-admin password and the apps' credentials.
"""
import hashlib
import json
import os
import random
import re
import shlex
import ssl
import string
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from resp import Redis, RedisError, info, read_secret

NS = os.environ["NAMESPACE"]
FULL = os.environ["FULLNAME"]
REPLICAS = int(os.environ.get("REPLICAS", "3"))
GROUP = os.environ.get("MASTER_GROUP", "mymaster")
HAPROXY = os.environ["HAPROXY"]
STORE_HTTP = os.environ["STORE_HTTP"].rstrip("/")
DR_PREFIX = os.environ["DR_PREFIX"].strip("/")
CRONJOB = os.environ["BACKUP_CRONJOB"]
APPS = json.loads(os.environ["APPS"])
SYNC_CRONJOB = os.environ.get("SYNC_CRONJOB", "")
DYNAMIC = json.loads(os.environ.get("DYNAMIC") or "[]")
TEMPLATE = json.loads(os.environ.get("INSTANCE_TEMPLATE") or "{}")
UPREFIX = os.environ.get("USERNAME_PREFIX", "system.serviceaccount")
INSTANCE_LABEL = "redis-demo/dynamic-instance"
INFRA = "/creds/infra"
ADMIN = ("acl-admin", read_secret(INFRA, "acl-admin-password"))
BLOCKED = {"SHUTDOWN", "DEBUG", "MONITOR", "SUBSCRIBE", "PSUBSCRIBE", "SSUBSCRIBE"}

events = []
ev_lock = threading.Lock()


def event(kind, msg):
    with ev_lock:
        events.insert(0, {"at": time.time(), "kind": kind, "msg": msg})
        del events[60:]


def node_host(i):
    return f"{FULL}-server-{i}.{FULL}.{NS}.svc"


def admin(i, port, *cmd, timeout=1.5):
    r = Redis(node_host(i), port, *ADMIN, timeout=timeout)
    try:
        return r.call(*cmd)
    finally:
        r.close()


# ----------------------------------------------------------------- Kubernetes API
SA = "/var/run/secrets/kubernetes.io/serviceaccount"
K8S = "https://kubernetes.default.svc"


def k8s(method, path, body=None, raw=False):
    with open(f"{SA}/token", encoding="utf-8") as f:
        token = f.read().strip()
    req = urllib.request.Request(K8S + path, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
    ctx = ssl.create_default_context(cafile=f"{SA}/ca.crt")
    with urllib.request.urlopen(req, context=ctx, timeout=5) as resp:
        data = resp.read()
        return data.decode(errors="replace") if raw else json.loads(data or b"{}")


# ----------------------------------------------------------------- state
def node_state(i):
    n = {"name": f"{FULL}-server-{i}", "up": False}
    try:
        repl = info(admin(i, 6379, "INFO", "replication"))
        ks = info(admin(i, 6379, "INFO", "keyspace"))
        acl = admin(i, 6379, "ACL", "LIST")
        db0 = dict(kv.split("=") for kv in ks.get("db0", "keys=0").split(","))
        n.update(up=True, role=repl.get("role"), offset=int(repl.get("master_repl_offset", 0)),
                 link=repl.get("master_link_status"), replicas=int(repl.get("connected_slaves", 0)),
                 keys=int(db0.get("keys", 0)), acl_users=len(acl),
                 acl_names=[line.split()[1] for line in acl if line.startswith("user ")],
                 acl_digest=hashlib.sha256("\n".join(acl).encode()).hexdigest()[:12])
    except (RedisError, OSError, ConnectionError, ValueError) as e:
        n["error"] = str(e)[:120]
    try:
        m = admin(i, 26379, "SENTINEL", "GET-MASTER-ADDR-BY-NAME", GROUP)
        n["sentinel_master"] = m[0] if m else None
    except (RedisError, OSError, ConnectionError) as e:
        n["sentinel_error"] = str(e)[:120]
    return n


def app_stats(url):
    try:
        with urllib.request.urlopen(url, timeout=2) as resp:
            return json.loads(resp.read())
    except (OSError, ValueError) as e:
        return {"unreachable": str(e)[:120]}


def store_get(path):
    with urllib.request.urlopen(f"{STORE_HTTP}/{path}", timeout=3) as resp:
        return resp.read().decode()


def backups():
    out = {"latest": None, "items": []}
    try:
        out["latest"] = store_get(f"{DR_PREFIX}/LATEST").strip()
    except (OSError, urllib.error.HTTPError):
        pass
    try:
        ids = sorted(set(re.findall(r'href="(\d{8}T\d{6}Z)/"', store_get(f"{DR_PREFIX}/"))), reverse=True)[:6]
        for bid in ids:
            item = {"id": bid}
            try:
                meta = dict(l.split("=", 1) for l in store_get(f"{DR_PREFIX}/{bid}/backup.meta").splitlines() if "=" in l)
                item.update(keys=meta.get("keyspace_at_snapshot_approx", "").strip(), source=meta.get("source_host", "").split(".")[0],
                            role=meta.get("source_role"), bytes=meta.get("rdb_bytes"))
            except (OSError, urllib.error.HTTPError, ValueError):
                pass
            out["items"].append(item)
    except (OSError, urllib.error.HTTPError) as e:
        out["error"] = str(e)[:120]
    return out


def backup_jobs():
    try:
        jobs = k8s("GET", f"/apis/batch/v1/namespaces/{NS}/jobs?labelSelector=app.kubernetes.io%2Fcomponent%3Ddr-backup")["items"]
    except (OSError, urllib.error.HTTPError, ValueError) as e:
        return [{"error": str(e)[:120]}]
    jobs.sort(key=lambda j: j["metadata"]["creationTimestamp"], reverse=True)
    out = []
    for j in jobs[:5]:
        s = j.get("status", {})
        state = "succeeded" if s.get("succeeded") else "failed" if s.get("failed") else "running"
        out.append({"name": j["metadata"]["name"], "state": state, "created": j["metadata"]["creationTimestamp"]})
    return out


def state():
    nodes = [None] * REPLICAS
    threads = [threading.Thread(target=lambda i=i: nodes.__setitem__(i, node_state(i))) for i in range(REPLICAS)]
    apps = {}
    threads += [threading.Thread(target=lambda k=k, u=u: apps.__setitem__(k, app_stats(u))) for k, u in APPS.items()]
    res = {}
    threads += [threading.Thread(target=lambda: res.__setitem__("backups", backups())),
                threading.Thread(target=lambda: res.__setitem__("jobs", backup_jobs())),
                threading.Thread(target=lambda: res.__setitem__("instances", instances()))]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    up = [n for n in nodes if n["up"]]
    masters = [n["name"] for n in up if n.get("role") == "master"]
    sentinel_view = {n.get("sentinel_master") for n in nodes if n.get("sentinel_master")}
    # dynamic users as every node sees them (ACLs are per node: all must agree)
    dyn_users = {}
    for d in DYNAMIC:
        pre = f"{UPREFIX}.{d['prefix']}-"
        for n in up:
            for u in n.get("acl_names", []):
                if u.startswith(pre):
                    dyn_users.setdefault(u, []).append(n["name"])
    for n in nodes:
        n.pop("acl_names", None)
    return {"now": time.time(), "namespace": NS, "nodes": nodes, "apps": apps, "masters": masters,
            "acl_identical": len({n.get("acl_digest") for n in up}) == 1 and len(up) == REPLICAS,
            "sentinel_agree": len(sentinel_view) == 1, "sentinel_master": next(iter(sentinel_view), None),
            "dynamic": DYNAMIC, "dynamic_acl_users": {u: len(v) for u, v in dyn_users.items()},
            "events": events[:25], **res}


# ----------------------------------------------------------------- dynamic namespaces
# The dashboard plays the platform's deployment app (demo only): create <prefix>-<ID>, run
# redis-ha-secure's acl-sync and WAIT (user + Vault credentials exist, ACLs loaded on every
# node), then deploy. Deleting runs the same steps in reverse.
progress = {}  # ns -> {"steps": [...], "state": running|ready|failed|deleting}
prog_lock = threading.Lock()


def step(ns, msg, state=None):
    with prog_lock:
        p = progress.setdefault(ns, {"steps": [], "state": "running"})
        p["steps"].append({"at": time.time(), "msg": msg})
        if state:
            p["state"] = state
    event("dynamic", f"{ns}: {msg}")


def run_sync(ns, why):
    """Start a Job from the acl-sync CronJob and wait until it completes."""
    cj = k8s("GET", f"/apis/batch/v1/namespaces/{NS}/cronjobs/{SYNC_CRONJOB}")
    name = f"{SYNC_CRONJOB[:40]}-dash-{int(time.time())}{random.randint(10, 99)}"
    tmpl = cj["spec"]["jobTemplate"]
    k8s("POST", f"/apis/batch/v1/namespaces/{NS}/jobs",
        {"apiVersion": "batch/v1", "kind": "Job",
         "metadata": {"name": name, "labels": tmpl.get("metadata", {}).get("labels", {}),
                      "annotations": {"cronjob.kubernetes.io/instantiate": "manual"}},
         "spec": tmpl["spec"]})
    step(ns, f"acl-sync Job {name} started ({why}), waiting ...")
    start = time.time()
    while time.time() - start < 600:
        time.sleep(3)
        conds = [c["type"] for c in k8s("GET", f"/apis/batch/v1/namespaces/{NS}/jobs/{name}").get("status", {}).get("conditions", [])
                 if c.get("status") == "True"]
        if "Complete" in conds:
            step(ns, f"acl-sync done in {time.time() - start:.0f}s: Vault credentials + ACL user on every node")
            return True
        if "Failed" in conds:
            step(ns, f"acl-sync Job {name} FAILED (kubectl -n {NS} logs job/{name})", "failed")
            return False
    step(ns, f"acl-sync Job {name} timed out", "failed")
    return False


def deploy_pod(ns, iid, sa, service):
    t = TEMPLATE
    k8s("POST", f"/api/v1/namespaces/{ns}/serviceaccounts",
        {"metadata": {"name": sa}, "automountServiceAccountToken": False})
    k8s("POST", f"/api/v1/namespaces/{ns}/configmaps",
        {"metadata": {"name": f"redis-demo-vault-{sa}"},
         "data": {"config-init.hcl": t["agentConfig"].replace("__NS__", ns).replace("__SA__", sa)}})
    k8s("POST", f"/api/v1/namespaces/{ns}/pods", {
        "metadata": {"name": sa, "labels": {"app.kubernetes.io/name": sa, INSTANCE_LABEL: "true"},
                     "annotations": {k: str(v).replace("__SA__", sa) for k, v in t["annotations"].items()}},
        "spec": {
            "serviceAccountName": sa, "automountServiceAccountToken": False,
            "securityContext": t["podSecurityContext"],
            "containers": [{
                "name": "app", "image": t["image"], "command": ["python", "/app/app.py"],
                "env": [{"name": "ROLE", "value": "cart-api"}, {"name": "SERVICE", "value": service},
                        {"name": "INSTANCE_ID", "value": iid},
                        {"name": "PYTHONDONTWRITEBYTECODE", "value": "1"}, {"name": "PYTHONUNBUFFERED", "value": "1"}],
                "ports": [{"name": "http", "containerPort": 8080}],
                "readinessProbe": {"httpGet": {"path": "/healthz", "port": "http"}, "periodSeconds": 5},
                "resources": t["resources"], "securityContext": t["containerSecurityContext"],
                "volumeMounts": [{"name": "code", "mountPath": "/app", "readOnly": True}]}],
            "volumes": [{"name": "code", "configMap": {"name": "redis-demo-code"}},
                        {"name": "vault-token", "projected": {"sources": [
                            {"serviceAccountToken": {"path": "token", "expirationSeconds": 3600}}]}}]}})


def provision(ns, iid, prefix, services):
    try:
        k8s("POST", "/api/v1/namespaces", {"metadata": {"name": ns, "labels": {INSTANCE_LABEL: "true", "redis-demo/prefix": prefix}}})
        step(ns, f"namespace {ns} created (ID {iid})")
        if not run_sync(ns, "new namespace"):
            return
        code = {}
        for f in ("app.py", "resp.py"):
            with open(f"/app/{f}", encoding="utf-8") as fh:
                code[f] = fh.read()
        k8s("POST", f"/api/v1/namespaces/{ns}/configmaps", {"metadata": {"name": "redis-demo-code"}, "data": code})
        for svc in services:
            deploy_pod(ns, iid, f"{svc}-{iid}", svc)
            step(ns, f"deployed {svc}-{iid} (ServiceAccount {svc}-{iid})")
        # Same namespace, the service name WITHOUT the -<ID> suffix: must get nothing.
        deploy_pod(ns, iid, services[0], services[0])
        step(ns, f"deployed impostor {services[0]} (no -{iid} suffix): expect no credentials", "ready")
    except Exception as e:  # report every failure to the UI
        step(ns, f"FAILED: {type(e).__name__}: {e}", "failed")


def teardown(ns):
    try:
        k8s("DELETE", f"/api/v1/namespaces/{ns}")
        step(ns, f"namespace {ns} deleted (terminating)", "deleting")
        if run_sync(ns, "namespace deleted"):
            step(ns, "ACL user removed from every node, Vault credentials deleted", "deleted")
    except Exception as e:
        step(ns, f"FAILED: {type(e).__name__}: {e}", "failed")


def pod_view(ns, p):
    st = p.get("status", {})
    v = {"name": p["metadata"]["name"], "sa": p["spec"].get("serviceAccountName"), "phase": st.get("phase"),
         "ready": any(c.get("ready") for c in st.get("containerStatuses", []) if c["name"] == "app")}
    for c in st.get("initContainerStatuses", []):
        s = c.get("state", {})
        # native sidecars (e.g. linkerd-proxy) keep running; the Vault agent must finish
        stuck = "waiting" in s or ("terminated" in s and s["terminated"].get("exitCode")) \
            or ("running" in s and c["name"].startswith("vault-agent"))
        if stuck:
            v["init"] = f"{c['name']}: {next(iter(s), '?')} {(s.get('waiting') or s.get('terminated') or {}).get('reason', '')}".strip()
            try:
                log = k8s("GET", f"/api/v1/namespaces/{ns}/pods/{v['name']}/log?container={c['name']}&tailLines=40", raw=True)
                lines = [l.strip(" |") for l in log.splitlines()]
                # Vault's reason ("* service account name not authorized") beats the generic error line
                err = [l for l in lines if l.startswith("* ")] or [l for l in lines if "error" in l.lower() or "denied" in l.lower()]
                v["init_log"] = (err or lines or [""])[-1][-220:]
            except (OSError, urllib.error.HTTPError):
                pass
            break
    if v["ready"] and st.get("podIP"):
        v["stats"] = app_stats(f"http://{st['podIP']}:8080/stats")
    return v


def instances():
    out = []
    if not DYNAMIC:
        return out
    try:
        nss = k8s("GET", "/api/v1/namespaces?labelSelector=" + urllib.parse.quote(f"{INSTANCE_LABEL}=true"))["items"]
    except (OSError, urllib.error.HTTPError, ValueError) as e:
        return [{"error": str(e)[:120]}]
    seen = set()
    for n in sorted(nss, key=lambda x: x["metadata"]["creationTimestamp"]):
        ns = n["metadata"]["name"]
        seen.add(ns)
        item = {"namespace": ns, "phase": n.get("status", {}).get("phase"), "pods": []}
        try:
            pods = k8s("GET", f"/api/v1/namespaces/{ns}/pods")["items"]
            item["pods"] = [pod_view(ns, p) for p in sorted(pods, key=lambda p: p["metadata"]["name"], reverse=True)]
        except (OSError, urllib.error.HTTPError, ValueError) as e:
            item["error"] = str(e)[:120]
        with prog_lock:
            item["progress"] = progress.get(ns)
        out.append(item)
    with prog_lock:  # being created (not listed yet) or deleted (gone already)
        for ns, p in progress.items():
            if ns not in seen and p["state"] not in ("deleted",) and time.time() - p["steps"][-1]["at"] < 120:
                out.append({"namespace": ns, "phase": "-", "pods": [], "progress": p})
    return out


def instance_create(body):
    if not DYNAMIC:
        return {"ok": False, "reply": "no projects.*.dynamicNamespaces in the GitOps project files"}
    prefix = body.get("prefix") or DYNAMIC[0]["prefix"]
    services = [d["service"] for d in DYNAMIC if d["prefix"] == prefix]
    if not services:
        return {"ok": False, "reply": f"unknown dynamic prefix {prefix}"}
    iid = "".join(random.choices(string.ascii_lowercase + string.digits, k=5))
    ns = f"{prefix}-{iid}"
    step(ns, "requested")
    threading.Thread(target=provision, args=(ns, iid, prefix, services), daemon=True).start()
    return {"ok": True, "reply": f"creating {ns}: namespace -> acl-sync (wait) -> deploy {', '.join(s + '-' + iid for s in services)}"}


def instance_delete(body):
    ns = body.get("namespace", "")
    if not any(ns.startswith(d["prefix"] + "-") for d in DYNAMIC):
        return {"ok": False, "reply": f"{ns} is not a dynamic instance namespace"}
    n = k8s("GET", f"/api/v1/namespaces/{ns}")
    if n["metadata"].get("labels", {}).get(INSTANCE_LABEL) != "true":
        return {"ok": False, "reply": f"{ns} was not created by this dashboard"}
    step(ns, "delete requested", "deleting")
    threading.Thread(target=teardown, args=(ns,), daemon=True).start()
    return {"ok": True, "reply": f"deleting {ns}: namespace -> acl-sync (wait) -> user + credentials gone"}


# ----------------------------------------------------------------- actions
def identity(name):
    if name in ("orders-api", "report-reader"):
        return read_secret(f"/creds/{name}", "username"), read_secret(f"/creds/{name}", "password")
    if name == "wrong-password":
        return read_secret("/creds/orders-api", "username"), "guess-123456"
    if name == "default":
        # Password-less, probe-only: the subchart's scripts cannot read a password from Vault.
        return "default", "any-password-works"
    return None, None  # anonymous


def acl_try(body):
    who = body.get("identity", "anonymous")
    try:
        cmd = shlex.split(body.get("command", ""))
    except ValueError as e:
        return {"ok": False, "reply": f"parse error: {e}"}
    if not cmd:
        return {"ok": False, "reply": "empty command"}
    if cmd[0].upper() in BLOCKED:
        return {"ok": False, "reply": f"{cmd[0].upper()} is disabled in the demo playground"}
    user, pw = identity(who)
    host, port = HAPROXY.rsplit(":", 1)
    r = Redis(host, port, timeout=3)
    try:
        r.connect()
        if pw is not None:
            r.call("AUTH", user, pw)
        reply = r.call(*cmd)
        result = {"ok": True, "reply": reply}
    except RedisError as e:
        result = {"ok": False, "reply": f"(error) {e}"}
    except (OSError, ConnectionError) as e:
        result = {"ok": False, "reply": f"(connection) {e}"}
    finally:
        r.close()
    event("acl", f"{who}: {' '.join(cmd)[:60]} -> {str(result['reply'])[:80]}")
    return result


def master_index():
    for i in range(REPLICAS):
        try:
            if admin(i, 6379, "ROLE")[0] == "master":
                return i
        except (RedisError, OSError, ConnectionError):
            pass
    return None


def failover(_):
    for i in range(REPLICAS):
        try:
            admin(i, 26379, "SENTINEL", "FAILOVER", GROUP, timeout=5)
            event("failover", f"SENTINEL FAILOVER {GROUP} sent to sentinel {i}")
            return {"ok": True, "reply": f"SENTINEL FAILOVER sent via sentinel {i}. Watch the master move."}
        except (RedisError, OSError, ConnectionError) as e:
            last = str(e)
    return {"ok": False, "reply": last}


def kill_master(_):
    i = master_index()
    if i is None:
        return {"ok": False, "reply": "no master found"}
    pod = f"{FULL}-server-{i}"
    k8s("DELETE", f"/api/v1/namespaces/{NS}/pods/{pod}")
    event("chaos", f"deleted master pod {pod}")
    return {"ok": True, "reply": f"deleted pod {pod}. Sentinel promotes a replica, the pod comes back as a replica."}


def backup_now(_):
    cj = k8s("GET", f"/apis/batch/v1/namespaces/{NS}/cronjobs/{CRONJOB}")
    name = f"{CRONJOB}-manual-{int(time.time())}"[-63:].lstrip("-")
    tmpl = cj["spec"]["jobTemplate"]
    body = {"apiVersion": "batch/v1", "kind": "Job",
            "metadata": {"name": name, "labels": tmpl.get("metadata", {}).get("labels", {}),
                         "annotations": {"cronjob.kubernetes.io/instantiate": "manual"}},
            "spec": tmpl["spec"]}
    k8s("POST", f"/apis/batch/v1/namespaces/{NS}/jobs", body)
    event("backup", f"started backup Job {name}")
    return {"ok": True, "reply": f"backup Job {name} started (snapshot from a replica, then upload)."}


def rogue_delete(_):
    user, pw = identity("orders-api")
    host, port = HAPROXY.rsplit(":", 1)
    r = Redis(host, port, user, pw, timeout=10)
    deleted, cursor = 0, "0"
    try:
        while True:
            cursor, keys = r.call("SCAN", cursor, "MATCH", "orders:*", "COUNT", "1000")
            if keys:
                deleted += r.call("DEL", *keys)
            if cursor == "0":
                break
    finally:
        r.close()
    event("disaster", f"rogue deploy deleted {deleted} orders:* keys (replicated to every node)")
    return {"ok": True, "reply": f"deleted {deleted} keys as orders-api. Replication copied the damage to every replica."}


ACTIONS = {"/api/acl": acl_try, "/api/failover": failover, "/api/kill-master": kill_master,
           "/api/backup": backup_now, "/api/rogue-delete": rogue_delete,
           "/api/instances/create": instance_create, "/api/instances/delete": instance_delete}


class Handler(BaseHTTPRequestHandler):
    def _send(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body, default=str).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path in ("/", "/index.html"):
            with open("/app/index.html", "rb") as f:
                return self._send(200, f.read(), "text/html; charset=utf-8")
        if self.path == "/api/state":
            return self._send(200, state())
        if self.path == "/healthz":
            return self._send(200, {"ok": True})
        self._send(404, {"error": "not found"})

    def do_POST(self):
        fn = ACTIONS.get(self.path)
        if not fn:
            return self._send(404, {"error": "not found"})
        try:
            n = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(n) or b"{}")
            self._send(200, fn(body))
        except Exception as e:  # report every failure to the UI
            self._send(500, {"ok": False, "reply": f"{type(e).__name__}: {e}"})

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    event("info", "dashboard started")
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
