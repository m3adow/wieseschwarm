import http.client
import json
import os
import signal
import ssl
import sys
import time
import urllib.request
from datetime import datetime, timezone

SA = "/var/run/secrets/kubernetes.io/serviceaccount"
DRIVER_DS = "/apis/apps/v1/namespaces/csi-rclone/daemonsets/csi-rclone-node"
DRIVER_PODS = "/api/v1/namespaces/csi-rclone/pods?resourceVersion=0"
HEAL = "rclone.wieseschwarm/heal"
HEAL_SELECTOR = "labelSelector=rclone.wieseschwarm%2Fheal%3Dtrue&resourceVersion=0"
OPTED_IN = f"/api/v1/namespaces?{HEAL_SELECTOR}"
API_ERRORS = (OSError, ValueError, http.client.HTTPException)


def decide(daemonset, driver_pods, pvcs, pods, now):
    status = daemonset["status"]
    want = status["desiredNumberScheduled"]
    if (status.get("observedGeneration", 0) < daemonset["metadata"]["generation"]
            or status.get("updatedNumberScheduled", 0) < want
            or status.get("numberAvailable", 0) < want):
        return []

    ds_uid = daemonset["metadata"]["uid"]
    driver_start = {}
    for d in driver_pods:
        owners = d["metadata"].get("ownerReferences", [])
        if d["metadata"].get("deletionTimestamp") or not any(
            o.get("controller") and o["uid"] == ds_uid for o in owners
        ):
            continue
        for c in d["status"].get("containerStatuses", []):
            if c["name"] == "rclone" and "running" in c["state"]:
                driver_start[d["spec"]["nodeName"]] = c["state"]["running"]["startedAt"]

    rclone_claims = {
        p["metadata"]["name"] for p in pvcs if p["spec"].get("storageClassName") == "rclone"
    }
    selected = []
    for pod in pods:
        meta, spec, status = pod["metadata"], pod["spec"], pod.get("status", {})
        owners = meta.get("ownerReferences", [])
        controller = next((o["kind"] for o in owners if o.get("controller")), None)
        d = driver_start.get(spec.get("nodeName"))
        if (meta.get("labels", {}).get(HEAL) != "true" or meta.get("deletionTimestamp")
                or controller not in ("ReplicaSet", "StatefulSet") or not d):
            continue
        d_time = datetime.fromisoformat(d)
        if d_time > now:
            continue
        volumes = {
            v["name"] for v in spec.get("volumes", [])
            if v.get("persistentVolumeClaim", {}).get("claimName") in rclone_claims
        }
        statuses = {c["name"]: c for c in status.get("containerStatuses", [])}
        pod_start = status.get("startTime")
        may_be_blocked = (
            status.get("phase") in ("Pending", "Running")
            and not any("running" in c.get("state", {}) for c in status.get("initContainerStatuses", []))
            and pod_start and datetime.fromisoformat(pod_start) < d_time
            and (now - d_time).total_seconds() > 120
        )
        for c in spec["containers"]:
            if not volumes & {m["name"] for m in c.get("volumeMounts", [])}:
                continue
            cs = statuses.get(c["name"], {})
            started = cs.get("state", {}).get("running", {}).get("startedAt")
            if started and datetime.fromisoformat(started) < d_time:
                selected.append((pod, f"{c['name']} started {started} before driver {d}"))
                break
            # A run after D had a live mount: a dead one fails at start (startedAt 1970).
            last = cs.get("lastState", {}).get("terminated", {}).get("startedAt")
            if (not started and may_be_blocked
                    and not (last and datetime.fromisoformat(last) > d_time)):
                why = f"{c['name']} not running, pod started {pod_start} before driver {d}"
                selected.append((pod, why))
                break
    return selected


def self_test():
    d, before, after = "2026-01-01T12:00:00Z", "2026-01-01T11:00:00Z", "2026-01-01T12:01:00Z"
    late = datetime.fromisoformat("2026-01-01T12:03:00Z")
    early = datetime.fromisoformat("2026-01-01T12:00:30Z")
    ds = {
        "metadata": {"uid": "ds", "generation": 3},
        "status": {"observedGeneration": 3, "desiredNumberScheduled": 2,
                   "updatedNumberScheduled": 2, "numberAvailable": 2},
    }

    def driver(node, started, owner="ds", deleting=False):
        state = {"running": {"startedAt": started}} if started else {"waiting": {}}
        meta = {"ownerReferences": [{"kind": "DaemonSet", "uid": owner, "controller": True}]}
        if deleting:
            meta["deletionTimestamp"] = after
        return {
            "metadata": meta,
            "spec": {"nodeName": node},
            "status": {"containerStatuses": [{"name": "rclone", "state": state}]},
        }

    def pod(name, started, start_time=before, claim="files", mounted=True, kind="ReplicaSet",
            node="n1", deleting=False, phase="Running", labeled=True):
        state = {"running": {"startedAt": started}} if started else {"waiting": {}}
        owners = [{"kind": kind, "uid": "x", "controller": True}] if kind else []
        meta = {"name": name, "uid": name, "ownerReferences": owners}
        if labeled:
            meta["labels"] = {HEAL: "true"}
        if deleting:
            meta["deletionTimestamp"] = after
        mounts = [{"name": "v", "mountPath": "/v"}] if mounted else []
        return {
            "metadata": meta,
            "spec": {
                "nodeName": node,
                "volumes": [{"name": "v", "persistentVolumeClaim": {"claimName": claim}}],
                "containers": [{"name": "app", "volumeMounts": mounts}],
            },
            "status": {
                "phase": phase,
                "startTime": start_time,
                "containerStatuses": [{"name": "app", "state": state}],
            },
        }

    pvcs = [
        {"metadata": {"name": "files"}, "spec": {"storageClassName": "rclone"}},
        {"metadata": {"name": "db"}, "spec": {"storageClassName": "piraeus-replicated"}},
    ]
    drivers = [driver("n1", d), driver("n2", None)]

    def picked(pods, now=late, daemonset=ds, driver_pods=drivers):
        return [p["metadata"]["name"] for p, _ in decide(daemonset, driver_pods, pvcs, pods, now)]

    assert picked([pod("a", before)]) == ["a"]
    assert decide(ds, drivers, pvcs, [pod("a", before)], late)[0][1] == (
        f"app started {before} before driver {d}"
    )
    assert picked([pod("a", after, after)]) == []
    assert picked([pod("a", after)]) == []
    assert picked([pod("a", None)]) == ["a"]
    assert picked([pod("a", None)], now=early) == []
    assert picked([pod("a", None, after)]) == []
    assert picked([pod("a", before, claim="db"), pod("b", before, mounted=False)]) == []
    assert picked([pod("a", before, node="n2"), pod("b", before, node="n3")]) == []
    assert picked([pod("a", before, kind=None), pod("b", before, kind="Job")]) == []
    assert picked([pod("a", before, deleting=True)]) == []
    opted_out = pod("c", before)
    opted_out["metadata"]["labels"][HEAL] = "false"
    assert picked([pod("a", before, labeled=False), pod("b", None, labeled=False), opted_out]) == []
    for field in ("updatedNumberScheduled", "numberAvailable", "observedGeneration"):
        rolling = {**ds, "status": {**ds["status"], field: 1}}
        assert picked([pod("a", before)], daemonset=rolling) == []
    unobserved = {**ds, "status": {k: v for k, v in ds["status"].items() if k != "observedGeneration"}}
    assert picked([pod("a", before)], daemonset=unobserved) == []
    assert picked([pod("a", before)], now=datetime.fromisoformat("2026-01-01T11:59:00Z")) == []

    initializing = pod("a", None, phase="Pending")
    initializing["status"]["initContainerStatuses"] = [
        {"name": "init", "state": {"running": {"startedAt": after}}}
    ]
    crashing = pod("a", None)
    crashing["status"]["containerStatuses"][0]["lastState"] = {"terminated": {"startedAt": after}}
    failed = pod("a", None, phase="Failed")
    failed["status"]["containerStatuses"][0]["state"] = {"terminated": {"startedAt": before}}
    for healthy in (initializing, crashing, failed):
        assert picked([healthy]) == []
    dead_mount = pod("a", None)
    dead_mount["status"]["containerStatuses"][0]["lastState"] = {
        "terminated": {"reason": "StartError", "startedAt": "1970-01-01T00:00:00Z"}
    }
    assert picked([dead_mount]) == ["a"]

    two = pod("a", after)
    two["spec"]["containers"].append({"name": "side", "volumeMounts": []})
    two["status"]["containerStatuses"].append(
        {"name": "side", "state": {"running": {"startedAt": before}}}
    )
    assert picked([two]) == []
    # The controller pod also has a container named rclone; only the DaemonSet's count.
    other = driver("n1", "2026-01-01T12:02:00Z", owner="rs")
    assert picked([pod("a", after)], driver_pods=[driver("n1", d), other]) == []
    assert picked([pod("a", before)], driver_pods=[driver("n1", d, deleting=True)]) == []


def main():
    base = f"https://{os.environ['KUBERNETES_SERVICE_HOST']}:{os.environ['KUBERNETES_SERVICE_PORT']}"
    ctx = ssl.create_default_context(cafile=f"{SA}/ca.crt")
    interval = int(os.environ.get("INTERVAL", "30"))
    calls_ok = 0

    def api(method, path, body=None):
        nonlocal calls_ok
        with open(f"{SA}/token") as f:
            token = f.read().strip()
        req = urllib.request.Request(
            base + path,
            method=method,
            data=json.dumps(body).encode() if body else None,
            headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=10, context=ctx) as r:
            result = json.load(r)
        calls_ok += 1
        return result

    # As PID 1 without a handler, SIGTERM is ignored until the grace period ends.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    print(f"started, a pass every {interval} s")
    known, failed_passes = None, 0
    while True:
        calls_ok = 0
        try:
            ds = api("GET", DRIVER_DS)
            drivers = api("GET", DRIVER_PODS)["items"]
            namespaces = sorted(n["metadata"]["name"] for n in api("GET", OPTED_IN)["items"])
            if namespaces != known:
                print(f"opted-in namespaces: {', '.join(namespaces) or 'none'}")
                known = namespaces
            now = datetime.now(timezone.utc)
            for ns in namespaces:
                try:
                    pvcs = api("GET", f"/api/v1/namespaces/{ns}/persistentvolumeclaims?resourceVersion=0")
                    pods = api("GET", f"/api/v1/namespaces/{ns}/pods?{HEAL_SELECTOR}")
                    for pod, why in decide(ds, drivers, pvcs["items"], pods["items"], now):
                        name, uid = pod["metadata"]["name"], pod["metadata"]["uid"]
                        api("DELETE", f"/api/v1/namespaces/{ns}/pods/{name}", {"preconditions": {"uid": uid}})
                        print(f"deleted {ns}/{name} on {pod['spec']['nodeName']}: {why}")
                except API_ERRORS as e:
                    print(f"{ns}: {e}")
        except API_ERRORS as e:
            print(f"pass failed: {e}")
        failed_passes = 0 if calls_ok else failed_passes + 1
        if failed_passes >= 10:
            sys.exit("10 passes in a row without one successful API call, exiting")
        time.sleep(interval)


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        self_test()
        print("self-test ok")
    else:
        main()
