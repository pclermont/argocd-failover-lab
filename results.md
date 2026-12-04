# ArgoCD Failover Lab — Results & Corrections

Companion to `~/argocd-failover.md` (source of truth — never edited). Test evidence lives in `evidence/`.

## Applied corrections to the source procedure (rule #64)

1. §1022 T1 backup: `argocd admin export` **excludes** `argocd-cm`, `argocd-cmd-params-cm`, `argocd-rbac-cm`, `argocd-ssh-known-hosts-cm`, `argocd-tls-certs-cm`, `notifications-control-cm`, GPG keys, projects, and secrets. T1 = export **plus** `kubectl get cm,argocd-cm... -o yaml`.
2. §1026: `argocd admin gpg` subcommand does not exist in 3.x.
3. §1037 T2: `applicationsets.applicationsets.argoproj.io` double-grouping — use `applicationsets.argoproj.io`.
4. Backup payload is raw YAML (not tar.gz) despite the `.tar.age` name — decrypt with `age -d -i state/backup-age.key` and pipe straight to `kubectl apply -f -`; no tar extraction step.
5. Kube contexts in this environment are `kind-site1`, `kind-site3`, `kind-target-s1`, `kind-target-s3`.
6. §1048 `argocd cluster add`: SA `argocd-manager` must be created before `ClusterRoleBinding argocd-manager-role` — reverse the order.
7. Vault dev-mode wipe: KV data is in-memory; restart loses seeds. Seed Vault and run Terraform without restarting Vault in between.
8. `vault_generic_secret` double-prefixes KV v2 paths → use `vault_kv_secret_v2`.
9. ArgoCD reports cluster connectivity via the **kubernetes** service ClusterIP (`10.244.0.1:6443`), not the docker IP; cluster secrets must use the same dest server (in-cluster DNS).
10. AppProject `managedNamespaces` (3.4+) must include lab namespaces (`demo`, `lab-demo`, `podinfo`), else `namespace is not managed`.
11. `argocd-config` token needs `accounts, update` privileges to self-mint tokens.
12. `50-terraform.sh` must `set -a; source state/argocd-tokens.env; set +a`.
13. Post-sync hook target `lab-echo.lab-demo.svc` needed a real HTTP listener (httpd), not a sleep loop.
14. Backup CronJob: `AGE_PUBKEY_FILE=/data/age-pub`, `age --encrypt -R`; MinIO S3 endpoint `http://minio:9000` on `argolab-internal`.
15. Lab DNS via host dnsmasq bound to `172.30.0.1:53` (CoreDNS containers in this env answer NOERROR/empty for custom zones; Docker ignores `/etc/hosts` bind mounts); cutover = `ACTIVE=<site-ip> scripts/55-labdns.sh up`; coredns rollout-restart needed after node resolv.conf changes (dnsPolicy Default).
16. Evidence scripts must never swallow kubectl stderr (silent empty captures); `91-postcheck.sh` loops now `|| true` per pipeline (contexts without Argo CRDs), include `kind-site3`, and match apps across contexts with `head -1` (split-brain-safe).
17. Fence mechanism: Kubernetes taints gate scheduling, not RBAC — they do not block writes. The effective fence here = `argocd-application-controller` + `argocd-applicationset-controller` scaled to 0 on the old site (per doc). RBAC deny rules do not exist in K8s — never write "deny" ClusterRoles.
18. The ArgoCD API write probe authenticates as user `kube-system:argocd` (not the controller SA) when testing fences with `kubectl auth can-i`-style probes.
19. Application-controller sharding: helm `controller.replicas: 4` bakes `ARGOCD_CONTROLLER_REPLICAS=4` into the pod env; running fewer STS replicas than that silently orphans whole clusters (target-s3 hashes to shard 1) — apps never reconcile, in no pod's log, with no error. Fencing scale-to-0 is fine, but unfencing must restore **4** replicas. (Discovered during T8 when `fb-marker` sat Unknown; also means the T4 postcheck "all apps Synced" only covered shard-0 clusters — `cluster-target-s3-podinfo` was Unknown on site3 during T4 and was not caught.)
20. Cross-cluster import hygiene: `argocd admin export` output carries `resourceVersion`, `status`, `creationTimestamp`, `managedFields` and `ownerReferences` pointing at **source-cluster UIDs** — `kubectl apply` on the destination fails until all are stripped; the destination's own controllers re-adopt the children.
21. `55-labdns.sh` serves only the docker network. The **host** needs its own route for `lab.test`: systemd-resolved drop-in `/etc/systemd/resolved.conf.d/lab.conf` (`DNS=172.30.0.1`, `Domains=lab.test`).
22. `curl` of lab URLs needs `-4`: IPv6 AAAA attempts hang and consume the whole timeout (looks like connection failure; the A record answers in ms).
23. `91-postcheck.sh` compared whole kubectl `custom-columns` lines (space-padded per column) against single-space-joined baseline fields — never matched, falsely reported "pod restarted". Now compares field-by-field. (Latent until T8 because earlier baselines' pod captures were empty; those PASSes skipped the check.)
24. The lab ArgoCD endpoint is nodePort **`:30443`**, not `:443` — the doc's portless `https://argocd.lab.test/healthz` is production hostname form; on this host 443 has no listener. Host checks: `curl -4 https://argocd.lab.test:30443/healthz`. (Found at v1 close-out; final-state re-gate 2026-12-04 PASS: site1=4, site3=0, DNS→172.30.0.5, healthz 200. Reusable gates saved as `scenarios/t4-gate.sh`, `scenarios/t8-gate.sh`.)

## Test results

| Test | Result | Notes |
|---|---|---|
| T1 backup | PASS | `argocd admin export` → MinIO, age-encrypted, decrypts (raw YAML). |
| T2 import (fresh site) | PASS | Import to site3 (passive, controllers 0) — CRs created; no reconciliation by design. |
| T3 split-brain | PASS | Controller-off → apps frozen (no new `reconciledAt`); controller-on → resumed; back to passive. |
| T4 warm failover | PASS* | Full chain in **44 s**: backup → fence (controllers 0 @ t0) → import 22 resources to site3 (`--server-side --force-conflicts`) → controllers up → apps Synced/Healthy → **DNS cutover** to site3 → `https://argocd.lab.test` serves site3 → postcheck PASS (baseline t4b). |
| T8 failback site3→site1 | PASS | DR-window changes staged on site3 (`fb-marker` value change; broken `fb-marker2`) **carried back** through export→fence→import(22/22, hygiene per #20)→unfence site1 (0→**4**)→DNS→site1. Final: 24 apps, all Synced+Healthy except `fb-marker2` (OutOfSync — faithfully carries its broken state, correct). Zero pod restarts (postcheck PASS, baseline t8-090226); host `healthz` 200; gitleaks: 12 findings, all lab-generated export payloads. Timings: export+fence+import ≈30 s, unfence→healthy ≈2 min, DNS serving ≈90 s (after #21/#22). |


\* T4 caveat / open item: site3's controller became leader and apps show `Synced`, but the target cluster secrets it syncs through were **created by site1** and Terraform on site3 cannot `get` them (`forbidden ... clusters ... User "system:anonymous"` — site3's kubeconfig token lacks cluster-secret read). In this lab both sites' controllers were wired to the same Vault-managed credentials; for a true ownership cutover, site3 needs its own cluster-target secrets re-registered (doc T5 / failback scope). Pod restarts across cutover: none (all workload pods predate the fence).
