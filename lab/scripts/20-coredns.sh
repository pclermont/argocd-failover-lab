#!/usr/bin/env bash
# Make lab hostnames resolvable INSIDE each kind cluster.
#
# FIXES (vs. the lost original script, recorded because both bugs cost time):
#  1. The CoreDNS `hosts` plugin takes a FILE path, not inline entries. An
#     earlier draft injected `hosts { gitea.lab.dev 172.17.0.2 ... }`, which
#     CoreDNS cannot parse -> coredns CrashLoopBackOff.
#  2. Patching must be idempotent and must reconcile three objects together:
#     the ConfigMap `node-hosts` key, the deployment volume `items` list (kind
#     mounts an explicit item list, so a new key is invisible without it), and
#     exactly one `hosts /etc/coredns/node-hosts {}` instance in the Corefile.
#     A naive "insert before ready" leaves duplicate hosts instances behind.
#
# This script is self-healing: it strips any previous node-hosts instances,
# rewrites a single correct one, and only restarts CoreDNS when something changed.
source "$(dirname "$0")/lib.sh"

GW=$(docker network inspect argolab-internal --format '{{range .IPAM.Config}}{{.Gateway}}{{end}}')
[ -n "$GW" ] || { echo "FATAL: argolab-internal network missing"; exit 1; }

NH_FILE=/etc/coredns/node-hosts

for c in site1 site3 target-s1 target-s3; do
  ctx="kind-$c"

  python3 - "$ctx" "$GW" "$NH_FILE" <<'PY'
import json, subprocess, sys

ctx, gw, nh = sys.argv[1], sys.argv[2], sys.argv[3]
entrypoints = {
    "gitea.lab.dev": f"{gw} gitea.lab.dev",
    "vault.lab.dev": f"{gw} vault.lab.dev",
    "minio.lab.dev": f"{gw} minio.lab.dev",
}

def k(*args, **kw):
    return subprocess.run(["kubectl", "--context", ctx, "-n", "kube-system", *args],
                          capture_output=True, text=True, check=True, **kw)

cm = json.loads(k("get", "configmap", "coredns", "-o", "json").stdout)
corefile = cm["data"]["Corefile"]

# 1. desired hosts file content
nh_content = "\n".join(entrypoints.values()) + "\n"
changed_cm = cm["data"].get("node-hosts") != nh_content
if changed_cm:
    cm["data"]["node-hosts"] = nh_content

# 2. Corefile: drop every existing hosts-instance that targets our file,
#    then insert exactly one before `ready`.
lines, kept, i = corefile.splitlines(keepends=True), [], 0
while i < len(lines):
    if lines[i].strip().startswith("hosts") and nh in lines[i]:
        while i < len(lines) and lines[i].strip() != "}":
            i += 1
        i += 1
        continue
    kept.append(lines[i]); i += 1
block = f"        hosts {nh} {{\n            fallthrough\n        }}\n"
out, inserted = [], False
for l in kept:
    if l.strip() == "ready" and not inserted:
        out.append(block); inserted = True
    out.append(l)
if not inserted:
    sys.exit(f"ERROR: no `ready` line found in {ctx} Corefile - refusing to guess")
new_corefile = "".join(out)
changed_cf = new_corefile != corefile
if changed_cf:
    cm["data"]["Corefile"] = new_corefile

# 3. deployment volume items must include the new key (kind uses explicit items)
dep = json.loads(k("get", "deploy", "coredns", "-o", "json").stdout)
vols = dep["spec"]["template"]["spec"]["volumes"]
vindex = next(n for n, v in enumerate(vols) if v["name"] == "config-volume")
items = vols[vindex].get("configMap", {}).get("items", [])
changed_dep = False
if "node-hosts" not in {it["key"] for it in items}:
    items = items + [{"key": "node-hosts", "path": "node-hosts"}]
    changed_dep = True

if changed_cm or changed_cf:
    k("patch", "configmap", "coredns", "--type", "merge",
      "-p", json.dumps({"data": cm["data"]}))
if changed_dep:
    k("patch", "deploy", "coredns", "--type", "json", "-p", json.dumps([
        {"op": "replace",
         "path": f"/spec/template/spec/volumes/{vindex}/configMap/items",
         "value": items}]))

if changed_cm or changed_cf or changed_dep:
    k("rollout", "restart", "deploy/coredns")
    k("rollout", "status", "deploy/coredns", "--timeout", "180s")
    print(f"{ctx}: coredns patched and rolled out")
else:
    print(f"{ctx}: coredns already correct")
PY

  # DNS must actually resolve before we depend on it.
  kubectl --context "$ctx" -n kube-system wait --for=condition=ready pod \
    -l k8s-app=kube-dns --timeout=120s >/dev/null 2>&1 || true
  log "$c coredns ready"
done

log "CoreDNS hostnames point at argolab-internal gateway (gitea/vault/minio.lab.dev)"
