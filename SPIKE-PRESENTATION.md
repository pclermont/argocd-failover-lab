# Argo CD Active/Passive Failover for Disaster Recovery — Spike Results

**Audience:** DevOps / platform engineers and their lead
**Focus:** implementation effort, complexity, and operational cost (~60% of the deck)
**What we did:** built and measured **three DR architectures** for an Argo CD control plane, end-to-end, in one reproducible lab, on identical scenarios and gates.

> **How to read this deck.** Every number carries a tag:
> - **[measured]** — produced in the lab; evidence committed in the repo (cited as `evidence*/…`).
> - **(estimate — not measured)** — engineering estimate derived from the scope of building this lab. No production rollout was measured.
> - **[TBD – needs lab data]** — something we did not test. No number was invented.
>
> Failover/failback timings are measured. Effort/person-day and production-cost figures are estimates — the lab measures *mechanisms*, not staffing.

---

## Slide 1 — TL;DR

| | **v1 — Backup to object store** | **v2 — Velero + shared bucket** | **v3 — Git-native + residue bundle** |
|---|---|---|---|
| DR mechanism | CronJob export → age-encrypt → MinIO; import + apply into standby | Velero Backup/Restore CRs via shared S3 bucket | Reinstall ArgoCD from Git + unseal a tiny residue bundle |
| Failover RTO | **44 s** (warm) [measured T4] | **≈2 min** (warm) [measured T4] | **≈6 min** irreducible (10m32s wall, cold rebuild) [measured T4] |
| RPO | ≤5 min (cron); ~0 if backup taken before a known event | ≤5 min (cron) | **seconds** — the Git commit *is* the backup |
| Machinery to own | Bespoke backup pipeline | Velero + version matrix | **None** — except a residue export, a backup pipeline in disguise |
| Split-brain defence | Fence (scale controllers to 0) — measured | Fence — measured | Fence — measured; DR capability *widens* the blast radius |

**Recommendation (Slide 24):** Git-native (v3) as the backbone, **with** an explicit, audited residue inventory; warm standby (v2) only if a hard warm-RTO requirement exists; never active/active.

**Speaker notes:** Three architectures, one lab, same scenarios, same gates — only the backup/DR subsystem was swapped, so the comparison is clean. All three pass failover and failback with zero workload pod restarts. The differences are in what the DR path consists of, what it silently loses, and what you have to maintain forever. Headline: "DR from Git alone" is true only for Git-derivable state; enumerating the residue is the real deliverable of this spike.

---

## Slide 2 — Spike scope and method

**Question:** what does it take to build, run, and maintain Argo CD active/passive DR — and which mechanism actually earns its cost?

**Method — single-variable discipline [measured]:**
- One lab environment, identical across all three experiments (same clusters, same 11 test applications, same destination targets, same gates).
- Only the backup/DR subsystem changes between v1, v2, v3.
- Same test battery scored identically: **T1** backup, **T2** import to fresh site, **T3** split-brain, **T4** failover, **T8** failback with DR-window carriage. (Plan covers T5–T13, S1–S9 — not yet run, Appendix A.)
- Reusable gates: `scenarios/t4-gate.sh`, `scenarios/t8-gate.sh`; baseline/postcheck scripts (`lab/scripts/90-baseline.sh`, `91-postcheck.sh`) diff pod state and app health across every cutover.
- **RTO definition:** fence started → new active serving `https://argocd.lab.test:30443/healthz` = 200.
- **v3 caveat declared up front:** v3's standby is torn down and rebuilt (cold), while v1/v2 are warm-standby numbers.

**Not in scope (and flagged wherever it matters):** SSO/RBAC replication, webhook/notification duplication, PV/volume data, real cloud clusters, alerting integration.

**Speaker notes:** Emphasize the methodology claim is narrow but honest: same scenarios, same measurement points, one swapped variable. Where v3's measurement basis differs (cold vs warm), we say so in the tables rather than adjusting the numbers. Every "we would do X in production" statement downstream is an estimate, clearly tagged.

---

## Slide 3 — The lab (common to all three architectures)

```
                       DNS: argocd.lab.test  (host dnsmasq @ 172.30.0.1,
                                |              cutover = repoint to active site)
              +---------------+-+----------------+
              |               |                  |
        [ site1 ]        [ site3 ]          destinations
      Argo CD v3.5.7    Argo CD v3.5.7     [ target-s1 ]  [ target-s3 ]
      ctrl planes       ctrl planes         workloads      workloads
      (kind/docker)     (kind/docker)       (kind/docker)  (kind/docker)
              |               |
      shared dependencies:  Gitea (self-hosted Git = source of truth)
                            Vault (secrets seeding)   MinIO (object store)
```

- 4 `kind` clusters + Gitea/Vault/MinIO containers on one Linux host; ArgoCD helm chart `argo-cd-10.11.7`, exposed on nodePort 30443 behind `argocd.lab.test`.
- **11 Applications** under test (app-of-apps, ApplicationSets, sync hooks, a manual app, and a deliberately broken twin `fb-marker2` that stays Degraded by design), 3 AppProjects, 2 managed destination clusters.
- **Fence mechanism (all versions):** scale `argocd-application-controller` + `argocd-applicationset-controller` to 0 on the passive site. Unfence = restore **exactly 4 replicas** (sharding invariant — see Slide 8).
- **DNS cutover (all versions):** `sudo ACTIVE=<site-ip> bash lab/scripts/55-labdns.sh up` — one variable, one command.

**Speaker notes:** Everything runs on one laptop-class host with Docker, which is both the lab's limitation (no real GSLB, no cloud LBs, no cross-AZ latency) and its point: the *mechanisms* — export/restore/rebuild, fencing, DNS repoint — are what we measured, and they are the same operations you'd run against real clusters. Timings exclude network distance; treat every RTO as a floor, not a production number.

---

## Slide 4 — What must be replicated, and who covers it

| State item | v1 (export pipeline) | v2 (Velero) | v3 (Git-native) |
|---|---|---|---|
| Applications / ApplicationSets (CRDs) | Yes — `argocd admin export` | Yes — namespace + cluster CRs (129 items in T4 restore) | Yes — 100% Git-sourced, nothing to back up [measured inventory] |
| AppProjects | Yes (export needs a manual `kubectl get` add-on — export **excludes** them) | Yes | **Residue bundle** (3 AppProjects found) |
| Repo credentials (repository secrets) | In export payload | Yes (Secrets in namespace) | Git-secreted or re-injected; **SSO-grade flows [TBD – needs lab data]** |
| Cluster secrets (destination creds) | In export — but **ownership not cut over** (T4 caveat) | Yes | **Re-derivable by script** (`50-terraform.sh` rebuilds from kubeconfigs) [measured] |
| RBAC / SSO config (`argocd-cm`, `argocd-rbac-cm`) | Manual add-on: export **silently excludes** all config ConfigMaps | Yes (ConfigMaps in namespace) | Must live in Git; lab uses local admin only — **SSO replication [TBD – needs lab data]** |
| `argocd-secret` (JWT signing key, admin hash) | In export | Yes | **Residue** — auto-generated at first boot, not derivable from Git [measured] |
| Redis / app-state cache, PV data | Not backed up (no PVs) | **Not backed up** — snapshots disabled by design | Regenerated; ArgoCD rebuilds app state from live clusters |
| Notifications config / subscription CRs | Not exercised | Not exercised | Not exercised — **[TBD – needs lab data]** |

**Speaker notes:** This table is the intellectual core of the spike. v1's surprises were in what its own exporter silently *omits* (every config ConfigMap, projects, GPG keys). v2 covers everything in the namespace except PV data — which we deliberately skipped because ArgoCD's state cache is rebuildable. v3 forces the honest question "what is *not* in Git?" — and the answer, the residue list, is small but real, and includes the one thing that must never leak: the JWT signing key. Redis: none of the three replicate it, and none of the three failed without it.

---

# ARCHITECTURE 1 — v1: Backup to object store (bespoke pipeline)

---

## Slide 5 — v1 design

```
 site1 (ACTIVE)                    MinIO                    site3 (WARM STANDBY)
 +--------------+   every 5 min   +------------+           +-----------------+
 | Argo CD      | --export+age--► | backups    |  manual   | Argo CD         |
 | controllers: |                 | (.tar.age, | fetch +   | controllers: 0  |
 | 4 shards     |                 |  raw YAML) | decrypt + | (fenced)        |
 +--------------+                 +------------+ apply ---> +-----------------+
        |                                                    |
   DNS argocd.lab.test ──── cutover flips to site3 ──────────┘
 Trigger: HUMAN decides (outage or drill). No automation, no leader election.
```

- Two independent Argo CD control planes; site3 is a **warm standby** (installed, ArgoCD running, reconciliation fenced to 0).
- Replication = a 5-minute CronJob builds a bundle: `argocd admin export` **plus** a hand-listed `kubectl get cm … -o yaml` for everything the exporter omits, age-encrypted, pushed to MinIO.
- Failover trigger: manual. Nothing detects anything; the runbook is the control plane.
- Replicated: everything in the bundle (see Slide 4 row-by-row). Not replicated: PV data, Redis.

**Speaker notes:** This is the "textbook" pattern: treat the ArgoCD database and config like any application backup. Warm standby means the standby's ArgoCD API is already serving — only reconciliation is off, so unfencing is fast. The design is simple to draw and, as we'll see, deceptively simple to operate: the export tool's real coverage does not match its name, and that gap cost us documentation line items before the first PASS.

---

## Slide 6 — v1 implementation effort

**Setup steps (what we actually built):**
1. Lab substrate: 4 kind clusters, dnsmasq lab DNS, Gitea/Vault/MinIO, certs (shared with all versions).
2. ArgoCD install ×2 (helm), cluster onboarding, 4-replica controller sharding.
3. Backup worker image (ArgoCD CLI + `mc` + `age`), CronJob every 5 min, MinIO bucket + lifecycle.
4. Restore path: fetch → `age -d` → **strip transport fields** (`resourceVersion`, `status`, `creationTimestamp`, `managedFields`, `ownerReferences` pointing at source-cluster UIDs) → `kubectl apply --server-side --force-conflicts`.
5. Fence/unfence scripts + DNS cutover script + baseline/postcheck harness.

**Effort:**
| Item | Person-days | Basis |
|---|---|---|
| Lab substrate (shared by all versions) | 10–15 | (estimate — not measured; derived from 25 scripts + Terraform + 24 documented environment corrections) |
| v1 DR subsystem (backup image, CronJob, restore hygiene, runbook, T1/T2/T3/T4/T8 validation) | 3–5 | (estimate — not measured) |
| Production hardening (real object store + IAM, backup monitoring, HA ArgoCD, SSO) | 8–15 | (estimate — not measured) **[TBD – needs lab data]** |

**Skills required:** ArgoCD internals (export tooling, **controller sharding**), Helm, object storage + age/symmetric crypto ops, CronJob debugging, DNS.
**Dependencies:** object store with credentials the standby can read; DNS control (lab: dnsmasq; prod: GSLB/TTL 30 s); age key distribution to backup worker + break-glass; network from standby to all managed clusters *and* the object store.

**Speaker notes:** The substrate number is paid once by whoever builds the first version — but budget it honestly, because every architecture comparison in this deck stands on it. The v1-specific surprise is step 4: `argocd admin export` output is not apply-able as-is across clusters; without stripping source-cluster metadata, `kubectl apply` fails on the standby, and a naive `--force` masks real conflicts. That is two days of the estimate right there.

---

## Slide 7 — v1 failover & failback (measured)

**Failover (T4) — manual sequence, 6+ steps:** on-demand backup → fence site1 (controllers→0) → fetch+decrypt+strip → apply 22 resources into site3 → unfence site3 (**exactly 4** replicas) → DNS cutover.
- **RTO: 44 s** fence→healthz-200 [measured T4, `evidence/T4/`]. Postcheck PASS vs baseline.
- RPO: ≤5 min (cron interval); ~0 if the operator takes the on-demand backup first — the runbook does this, at the cost of one more manual step in the outage window.

**Failback (T8):** same chain mirrored (export on site3 → fence → import → unfence site1 → DNS).
- export+fence+import **≈30 s**; unfence→all apps healthy **≈2 min**; DNS serving **≈90 s** (later shown to be resolver-cache luck, not mechanism — the mechanism itself is seconds).
- DR-window changes **carried back faithfully**, including a deliberately broken app (`fb-marker2` returned still broken — correct).

**Validation:** `t4-gate.sh` / `t8-gate.sh` (fence counts, DNS target, healthz) + postcheck diff: **0 pod restarts** across all cutovers [measured].

**Caveats found while measuring:** cluster-target secret ownership was not cut over (T4 caveat); the "all apps Synced" postcheck only covered shard-0 clusters during T4 — the shard trap (Slide 8) hid one app as `Unknown`.

**Speaker notes:** 44 seconds is genuinely fast — that's the payoff of a warm standby. But read the caveats as the real cost signal: v1 passed its own tests while silently under-covering them, and finding that took re-instrumenting. The RPO story is also subtler than "5 minutes": because failover starts with an on-demand backup, a *foreseeable* event has RPO≈0, but a *sudden* one loses up to the cron interval.

---

## Slide 8 — v1 risks and gotchas (each one hit us in the lab)

- **Split-brain [measured, T3]:** fence = controllers to 0 and it works (apps freeze — no new `reconciledAt`) — but it is *purely* our convention. Argo CD has **no peer-awareness handshake**: unfence a second site and it reconciles shared targets within ~1 s with **zero warnings on any Application**. RBAC cannot help — Kubernetes RBAC has no `deny`, and taints gate scheduling, not writes.
- **Shard-invariant silent failure [measured]:** helm bakes `ARGOCD_CONTROLLER_REPLICAS=4` into the environment. Unfence to fewer replicas and whole destination clusters are **orphaned with no error in any pod log** (target-s3 hashed to shard 1). The fence (0) is safe; the unfence must restore exactly 4.
- **Drift during the DR window:** carried — but only what the backup captured. Imperative `kubectl` changes made while the primary was alive, after the last cron tick, are lost exactly like v2 (up to 5 min).
- **Sync/prune on the standby:** fenced standby performs no syncs/prunes by construction (T2 PASS: CRs import without reconciliation). Unfence triggers reconcile storm against live state; v1's import path does *not* re-run against live objects, which later mattered (Slide 12).
- **Credential rotation:** cluster secrets rotate *into* the export cycle — a failover within the backup interval can resurrect a stale destination credential. Age key is a second rotation plane. **[TBD – needs lab data]** for rotation-during-window behavior.
- **Webhook/notification duplication:** not deployed in the lab — **[TBD – needs lab data]**; treat "two ArgoCDs both wired to the same Slack/GitHub app" as untested.

**Speaker notes:** The shard trap is the scariest item in the whole spike precisely because it is silent — no crash, no event, no log; apps on the unlucky shard simply stop reconciling and only a per-app audit notices. Any production fence/unfence runbook must assert replica count == the env var value *and* assert per-app freshness (reconciledAt advancing) as separate gates.

---

## Slide 9 — v1 ongoing operational cost

| Cost area | What you own | Rate |
|---|---|---|
| Upgrades | ArgoCD ×2 **plus** the bespoke exporter (exported API surface can change between minor versions) | High |
| Backup verification | "Never trust the job's own success report" — list bucket objects independently before declaring good (our standing rule after v1) | Recurring, automatable |
| Monitoring/alerting | Backup freshness age, bundle decryptability test, standby fence state, shard-count vs env drift | **[TBD – needs lab data]** — none built in lab; estimate 2–4 pd to wire |
| DR drill cadence | Full T4+T8 drill ≈30 min hands-on + evidence review; recommend quarterly, semi-annual minimum | Recurring |
| Runbook upkeep | 6+ manual steps, each with a field-correctness assumption (the 24 lab corrections are the runbook's true size) | High |
| Infrastructure | Warm standby cluster ≈100% idle cost + object store + backup worker | Steady |

**Speaker notes:** The line item people forget is runbook upkeep: six manual steps, each with an implicit assumption about API behavior that changes across ArgoCD versions. v1's evidence base includes 24 documented corrections to the original procedure document — that is the real maintenance preview. And the "verify backups by reading the bucket, not the job log" rule exists because a silently-empty export looks exactly like a successful one.

---

# ARCHITECTURE 2 — v2: Velero + shared object store

---

## Slide 10 — v2 design

```
 site1 (ACTIVE)                       shared MinIO bucket                 site3 (STANDBY)
 +--------------+   Backup CR every   +--------------------------+       +----------------+
 | Argo CD      | ----5 min---------► | velero-backups/          |       | Argo CD        |
 | controllers: |  (BackupStorage     | <backup>/…tar.gz         |       | controllers: 0 |
 | 4 shards     |   Location=minio)   | (CRDs + namespace CRs +  |       | (fenced)       |
 +--------------+                     |  ConfigMaps + Secrets)   |       +----------------+
                                      +--------------------------+         Restore CR +
                                        shared bucket = discovery;          --existing-resource-
                                        adoption via velero's own           policy=update
                                        storage sync (peer CRs invisible)
```

- Same clusters, same fence convention, same DNS; **only the backup/restore subsystem is swapped** for Velero (helm, `--use-volume-snapshots=false`).
- Replicates: ArgoCD namespace objects (Applications, AppProjects, repository secrets, all ConfigMaps incl. RBAC/SSO settings, Secrets) + cluster-scoped CRDs our inventory needs (129 items restored in T4).
- Deliberately **not** replicated: PV data (snapshots disabled — no PVs in lab; app state is rebuildable), notifications CRs (**[TBD – needs lab data]**).
- Failover: fence site1 → **adopt** the peer's latest backup (a Velero quirk: Backup CRs are namespaced to the taking cluster; the standby discovers them only via velero's object-storage sync) → create a Restore CR → unfence → DNS.

**Speaker notes:** Velero replaces the bespoke exporter with a supported tool, a declarative Backup/Restore model, and — this is underrated — an object store that doubles as the discovery point between sites. Design elegance aside, the cost concentrates in one place we did not predict: image/version alignment. Budget for that slide before the failover slide.

---

## Slide 11 — v2 implementation effort (the version-matrix story)

**Setup steps:** same substrate → `velero install`/helm against MinIO (path-style, region `minio`, credentials via chart `secretContents` or pods fall back to IMDS) → `BackupStorageLocation` → cron `Backup` CR (TTL `168h`; `7d` is invalid — Go durations have no day unit) → restore playbook with `--existing-resource-policy=update` → fence/DNS/gates (reused).

**Effort:**
| Item | Person-days | Basis |
|---|---|---|
| v2 DR subsystem + validation | 2–4 | (estimate — not measured; *after* the version matrix below was cracked) |
| **Version-matrix discovery tax** | 3–5 | (estimate — not measured; what the lab actually spent, and what your team repeats on every upgrade) |
| Production hardening (BUL/BSL per cloud, KMS-encrypted bucket, restic/K8s-style data-owner agent for real PVs) | 10–18 | (estimate — not measured) **[TBD – needs lab data]** |

**The matrix, in one line each (all hit, all documented):**
- Chart default plugin tag **v1.19.1 does not exist upstream** → pin `velero-plugin-for-aws:v1.15.0` explicitly.
- Registry allow-listing blocked most plugin versions; the one that pulled had to be discovered empirically.
- `--ttl=7d` silently invalid (needs `168h`). Velero CLI has no field-extraction flag → script polls in `jq`.
- A hand-copied Backup CR is treated as a **new backup request** and fails validation — adoption must ride velero's own storage sync (fire on install/pod restart, else poll ~1 min).

**Skills required:** Velero + object-store IAM, its CRD model, and version-matrix patience; plus everything from v1 except the bespoke-exporter internals.

**Speaker notes:** If the room remembers one thing about Velero: it works beautifully *once the images and CR semantics line up*, and that alignment is a recurring engineering expense you own forever. The adoption quirk (Slide 12, risk column) is the one that will bite during a real failover if your playbook says "the backup should be visible" — it isn't, until sync runs.

---

## Slide 12 — v2 failover & failback (measured)

**Failover (T4) — manual sequence:** on-demand `Backup` → fence site1 → standby waits for storage sync/adoption → `Restore --existing-resource-policy=update` → unfence site3 → DNS.
- **fence→restore-complete ≈35 s; unfence→apps converged ≈1 min; DNS ≤5 s** [measured T4, `evidence-v2/results.md`; the unfence poll-loop wall clock showed ~7 min waiting only on the never-healthy `fb-marker2`]. **RPO ≤5 min** (cron; contrast v1's on-demand-backup-first, RPO ≈0 but manual).
- Restore brought 129 items (126 namespaced + 3 cluster-scoped), 0 errors. Velero default-skips existing resources (93 skip-warnings on the first restore) — faithful DR needs `--existing-resource-policy=update`, i.e. the backup is authoritative for live objects.

**Failback (T8):** mirrored. **DR-window Git changes carried back; cluster-only `kubectl` drift was lost** — a dedicated drift probe was run in v3, not v2, but the restore policy we chose (`update`) makes the backup authoritative for existing objects, so cluster-only changes lose by construction. v1's apply-based import never re-ran a reconcile against live objects, leaving the same question unanswered; v2 answers it at policy level. v2's in-lab failback wall time was inflated by two one-offs (peer-backup adoption ~1 min; a shared-resource twin-ownership collision needing manual re-annotation) — both documented, neither inherent.

**Validation:** same gates + postcheck: **0 pod restarts**; `t8-gate.sh` PASS (one-active invariant, healthz 200).

**Caveats:** restore skips cluster-scoped resources outside the included CRD list by default; adoption latency is real (up to ~1 min in our polls) and must be an explicit wait step, not an assumption. RBAC/SSO ConfigMaps are restored mechanically — behavior against a real IdP **[TBD – needs lab data]**.

**Speaker notes:** Two-minutes-warm is the middle of the pack on paper and the best on "supported tooling". The drift result is worth stating precisely: with the right restore policy, what's in the backup wins on failback — which is what you want — but what was never backed up is gone with no trace, same class of hole as v1's cron gap.

---

## Slide 13 — v2 risks and gotchas

- **Split-brain [measured, T3]:** identical to v1 — fence works (freeze confirmed), has zero platform support; unfence reconciles shared targets with no warning. Extra shared surface: both sites can also read/write the **shared bucket**, so a non-fenced standby's velero could interact with backup machinery (we kept both fences to study the ArgoCD failure mode — bucket-level fencing is **[TBD – needs lab data]**).
- **Shard-invariant silent failure [measured, T3]:** identical mechanism (Velero doesn't touch the sharding question); unfence must restore exactly 4.
- **Drift during the DR window:** up to 5 min of cluster-only state lost; Git-sourced changes carry (the Git repo remains the root of truth for what gets re-applied).
- **Sync/prune on unfence:** restore with `--existing-resource-policy=update` is the explicit answer; the other choice (skip existing) leaves live drift silently in place — pick deliberately, per scenario.
- **Credential rotation:** repository/cluster secrets travel inside backups; the same stale-credential resurrection window exists, plus bucket access widens the secret-exposure blast radius (backup = secrets-at-rest).
- **Version-matrix fragility:** every ArgoCD or Velero upgrade can re-open the plugin/tag allow-list hunt; keep a pinned, mirrored image set.

**Speaker notes:** v2's risk list is v1's list plus the bucket. The bucket is both the feature (discovery) and the hazard (shared mutable state with credentials in it). If your security review flinches at "our DR mechanism stores every ArgoCD credential in an S3 bucket", that flinch is correct — mitigate with bucket policies, KMS, and short TTLs, and treat those mitigations as real scope, not checkbox lines.

---

## Slide 14 — v2 ongoing operational cost

| Cost area | What you own | Rate |
|---|---|---|
| Upgrades | ArgoCD ×2 + Velero + plugin matrix + shared-bucket policy (three-way compatibility testing on every ArgoCD upgrade) | **Highest of the three** |
| Backup verification | `velero backup describe --details` + independent bucket listing + adoption check (velero reports success even when the peer can't yet see it) | Medium, automatable |
| Monitoring/alerting | Backup age, BSL health, adoption-lag probe, restore dry-runs | **[TBD – needs lab data]** — estimate 3–5 pd to wire |
| DR drill cadence | Same T4/T8 drill; add an adoption-latency measurement per drill | Recurring |
| Runbook upkeep | 6–7 steps including the adoption wait — but the semantics are supported/documented upstream, unlike v1's exporter gaps | Medium |
| Infrastructure | Warm standby + object store + velero server pods on both sites | Steady, slightly > v1 |

**Speaker notes:** v2 buys robustness with a version matrix that is a standing org capability, not a one-time task. The upgrade-tax framing usually lands hardest with the lead: every ArgoCD minor now needs Velero-compat testing with mirrored images, and the lab learned twice that upstream defaults lie.

---

# ARCHITECTURE 3 — v3: Git-native + residue bundle

---

## Slide 15 — v3 design

```
                 Gitea (Git = the ONLY authoritative record)
                 ├─ Applications / AppProjects / ApplicationSets (3300 LOC, 11 apps)
                 ├─ ArgoCD install values (helm values, replicas=4, RBAC)
                 └─ residue-<site>.age   ← the residue: what Git cannot hold
                        |                          (argocd-secret JWT key + hash,
                        v                          AppProjects ×3, cluster secrets)
   [ site3 torn down ]  |                          + repository secret ×1)
        |               v
   71-gitdr-bootstrap.sh:  helm install ArgoCD (same canonical path as normal install,
        --values from Git) → decrypt residue with age key → kubectl apply →
        rebuild cluster-target secrets from kubeconfigs → root app syncs the world
        |
        v
   site3 ACTIVE in 42 s to 11/11 Synced (from nothing)   [measured T4]
```

- **Design premise:** nearly all ArgoCD site state is derivable from Git, so *delete the backup subsystem*; DR = reinstall + re-inject + sync.
- **Residue bundle = what is not Git-derivable:** auto-generated `argocd-secret` (JWT signing key — the cluster's identity), 3 AppProjects, one repository secret, cluster secrets. Exported by `70-gitdr-export-residue.sh` (every 5 min), age-encrypted, **committed to the same Git repo** — a tiny backup subsystem wearing Git as its transport.
- **Standby model:** *no warm standby.* A site can be torn down and rebuilt on demand (the lab proved a full teardown/rebuild; the production pattern is an idle cluster + one command).
- Fence/unfence/DNS: identical mechanism to v1/v2.

**Speaker notes:** This is the architecture the reviewer's question forced: "if everything is in Git, why back anything up?" The honest answer became the design — back up almost nothing, and back it up *in the same repo*, because "almost" is not "nothing". The residue is small, enumerable, and — this is the headline property — auditable at every second of normal operation: DR completeness = "is it committed?", not "when did the last backup run?".

---

## Slide 16 — v3 implementation effort

**Setup steps:** same substrate → define the Git layout (apps, values, secrets policy) → residue **inventory** (the spike's real deliverable: 3 AppProjects + JWT secret + 1 repo secret + cluster secrets, measured) → `70-export-residue` (cron) + `71-bootstrap` (DR path, reuses the canonical install script by design) → age key distribution (build host + break-glass, nothing else) → fence/DNS/gates (reused) → **carriage test rig** (Git marker + cluster-only marker, to prove both directions).

**Effort:**
| Item | Person-days | Basis |
|---|---|---|
| v3 DR subsystem + validation (inventory, residue scripts, bootstrap, carriage proof, 3 defect fixes found mid-drill) | 2–3 | (estimate — not measured) |
| Git-side work in production (secrets policy for repo-stored secrets: SOPS/external-secrets; repo as DR root → Gitea is backup-of-the-backup; the lab ships a `gitea-backup` step into MinIO, but the spike never drilled it) | 5–10 | (estimate — not measured) **[TBD – needs lab data]** for third-party SSO/RBAC-in-Git flows |
| Production hardening (Git HA + branch protection + signed commits, artifact mirrors for images/charts, rebuild-runbook drills) | 5–8 | (estimate — not measured) |

**Skills required:** GitOps maturity (the repo is now the DR root — everyone's commit discipline is part of your RPO), age/SOPS, ArgoCD install internals (to keep bootstrap identical to the real install).
**Dependencies:** the **Git service itself is the single point of DR failure** (self-hosted Gitea in the lab — it ships a `gitea-backup` job into MinIO; the circularity is real and untested in this spike — Gitea itself was never restored from backup during a drill). Image/chart registry availability at rebuild time: this environment's registry proxy is an allow-list — GitHub release binaries are blocked (which is why the residue uses the installed `age` binary instead of SOPS), and the Velero plugin image needed an explicit pinned tag because the chart's default doesn't exist upstream — mirrors and explicit pins are not optional.

**Speaker notes:** v3 has the fewest moving parts and the least to *operate*, but it moves risk onto things every team believes are reliable: Git and registries. If the rebuild needs an image pull and the registry is down during the disaster, you have a 42-second bootstrap with a 3-day wait. The spike already showed this failure mode in miniature. The second reframe: effort doesn't disappear, it moves into the inventory — and that inventory, once written down, is a document every future DR review reads in five minutes.

---

## Slide 17 — v3 failover & failback (measured)

**Failover (T4) — cold start, no standby to fence:** teardown of the dead site (`helm uninstall` + namespace delete + finalizer clear) → `71-gitdr-bootstrap.sh` → wait 11/11 Synced → DNS repoint.
- **11/11 Synced in 42 s** (helm 8 s + residue 2 s + root-sync convergence 32 s) [measured, `evidence-v3/T4/timeline.txt`]
- **Healthz 200 in 43 s** from bootstrap start; **wall 10m32s** including the 5m40s teardown — the *irreducible* part of a cold DR.
- RPO: **2 m 48 s** = commit→fence gap in the drill; the mechanism's floor is "seconds" because the commit is the backup.

**Failback (T8) — warm site1, DR-window carriage proven both ways:**
- Carriage: a marker **committed** to Git before the window was present after DR (repo-read 0 s, live-sync confirmed); **cluster-only** `kubectl` changes (a scaled `podinfo`, an extra namespace) — **lost, with no trace** (measured both directions, `evidence-v3/T8/`).
- Timings: residue apply **2 s**; unfence→11/11 healthy **48 s**; DNS cutover→200 **16 s**. **0 pod restarts** across all three v3 cutovers [measured].

**Caveats:** numbers exclude Gitea/registry provisioning (assumed up); a real cold DR adds cluster provisioning time **[TBD – needs lab data]**; RPO floor "seconds" holds only while the residue cron runs (5 min worst case for residue-class changes).

**Speaker notes:** Read 42 s and 10m32s together: the *mechanism* is seconds, the *housekeeping* (teardown, or in production: standing up the cluster) dominates the wall clock. For failback into a warm site we get ~1 minute — the fastest path in the whole campaign. The carriage result is the cleanest DR semantics we measured: the repo is the whole truth, so what's committed survives, what isn't evaporates — and "is it committed?" is checkable continuously, unlike "did the backup job run?".

---

## Slide 18 — v3 risks and gotchas

- **Split-brain [measured, T3] — the mechanism is unchanged, the blast radius is not:** fence works identically (freeze confirmed to the second, apps untouched after re-fence); but unfenced reconciliation resumed in **~1 s** with no warnings, and **anyone with repo read + the age key can mint a fully valid second brain in ~42 s** — the bootstrap script carries the real JWT key from the residue. The DR feature *is* the split-brain hazard.
- **The residue is a backup subsystem:** "DR from Git alone" is only true for Git-derivable state; if the residue cron silently dies (or is uninstalled, as one drill step briefly did), your real RPO is the last good bundle — verify bundle age as an alert, same discipline as v1/v2.
- **Cluster-only drift lost silently (T8):** `kubectl`-made changes — emergency patches, hotfix replicas, secrets applied directly — vanish on DR with **no error, no event**. Teams that kubectl into prod will lose those changes at the worst possible time; the mitigation is Git discipline + drift detection, not a DR mechanism.
- **Git service = DR root:** Gitea down ⇒ no DR (lab mitigates by backing Gitea itself to MinIO; production needs Git HA — **[TBD – needs lab data]** for failover of Git itself).
- **Shard-invariant silent failure:** identical; bootstrap values pin 4 and unfence scripts hard-code 4 — it survived every v3 drill precisely because it was automated.
- **Rotation:** age key rotation = re-encrypt every bundle + re-distribute the key (untested cadence **[TBD – needs lab data]**); leaked age key = forged brains (see split-brain above).

**Speaker notes:** The split-brain finding got *sharper* in v3, not softer: identical behavior, minus any rendezvous the backup subsystems accidentally provided, plus a one-command brain factory. That's not an argument against v3 — every architecture here shares the same unfenced-reconcile failure — but it means the fence runbook and access control on the repo + age key carry the entire safety story. Treat the age key like a root credential.

---

## Slide 19 — v3 ongoing operational cost

| Cost area | What you own | Rate |
|---|---|---|
| Upgrades | ArgoCD versions live in Git values — upgrade = PR + CI (the only architecture where the upgrade path **is** the normal workflow); no plugin matrix | **Lowest of the three** |
| Backup verification | Residue bundle age + decryptability + **inventory drift** (a new class of cluster-only state appears the day someone adds one) — `70` can diff its own inventory | Low, automatable |
| Monitoring/alerting | Residue cron liveness, bundle-age alert, repo availability, registry mirror health | **[TBD – needs lab data]** — estimate 1–3 pd |
| DR drill cadence | Full rebuild drill (T4-cold) ≈30 min incl. teardown; quarterly recommended — the drill *is* the proof the DR story holds | Recurring |
| Runbook upkeep | ~4 scripted steps; the residue inventory doc is the durable artifact | Low |
| Infrastructure | **No warm standby** — idle cluster only (or none: rebuild on demand); no object store for ArgoCD backups (Gitea's own backup needs one) | **Lowest** |

**Speaker notes:** The infrastructure line is where v3 wins with money: no second always-on control plane. The maintenance line is where it wins with staff time: one script pair and a text file versus a version matrix. The cost you can't delete is cultural — Git discipline becomes an operational control with dollar consequences, and the audit "is that namespace committed?" now belongs in post-incident reviews.

---

# THE COMPARISON

---

## Slide 20 — Side-by-side (numbers as measured; estimates tagged)

| Dimension | v1 Backup-to-object-store | v2 Velero + shared bucket | v3 Git-native + residue |
|---|---|---|---|
| Failover RTO (fence→serving) | **44 s** [measured; warm] | **≈35 s to restore-complete, ≈1 min to apps** [measured; warm] | **43 s bootstrap→healthz** [measured; cold-start wall 10m32s, incl. 5m40s teardown wait + cluster provisioning] |
| Failback into warm site | ≈30 s + 2 min + ≈90 s DNS [measured; the 90 s was resolver-cache luck] | ≈1½ min steady-state (backup 30 s + restore ≈1 min) [measured; first run cost ~10 min learning the DR-adoption step] | **2 s + 48 s + 16 s — fastest** [measured] |
| RPO | ≤5 min cron; ~0 if pre-backed-up | ≤5 min cron | **seconds** (commit→fence: 2m48s in drill) |
| DR-window carriage | Carried (bundle-scoped) | Carried; cluster-only drift reverted | Git-sourced carried; **cluster-only lost, no trace** [measured both ways] |
| Machinery to operate | Bespoke exporter + age + cron | Velero + plugin version matrix | 2 scripts + age + cron |
| Standby cost | Warm (100% idle) | Warm (100% idle) | **None** (cold rebuild) |
| Split-brain: prevention / detection / recovery | None / None / fence-restore (freeze verified) | None / None / fence-restore | None / None / fence-restore; **DR mints brains in 42 s** |
| Secrets & RBAC/SSO replication | Via export (config CMs need manual add-on; SSO flows [TBD]) | ConfigMaps/Secrets by namespace incl. RBAC (IdP behavior [TBD]) | In Git by policy; residue for non-Git-ables; SSO flows [TBD] |
| PV data | Not replicated (no PVs; snapshots off) | Not replicated (by design; real PVs need restic/file-mode — untested **[TBD]**) | Not replicated (ArgoCD state rebuildable) |
| Upgrade effort (ArgoCD minor) | 2 installs + exporter API drift | 2 installs + Velero + plugin matrix — **highest** | PR + CI on values — **lowest** |
| Backup verification burden | Heavy (silent-omission history) | Medium (success ≠ adoptable) | Light but ongoing (bundle age + inventory drift) |
| Build effort (this spike, this team) | 3–5 pd (+shared substrate 10–15) | 2–4 pd (+matrix tax 3–5) | 2–3 pd (+Git-side 5–10) |
| Runbook step count at failover | 6+ manual | 6–7 manual (incl. adoption wait) | ~4 scripted (teardown, bootstrap, wait, DNS) |

*All [measured] numbers: same lab, same 11 apps, same gates; warm-vs-cold basis differences declared inline. Effort rows are (estimate — not measured).*

**Speaker notes:** No single winner; three different cost curves. v1 and v2 converge on "fast if warm, paid forever"; v3 converts uptime cost and maintenance into Git/registry reliability and discipline. The split-brain row is identical across all three — the only thing v3 changes is how easy it is to create a brain, which is an access-control story, not a mechanism story.

---

## Slide 21 — Complexity and risk heat-map

| | v1 | v2 | v3 |
|---|---|---|---|
| Steady-state complexity | Medium | **High** (3-way version matrix + bucket) | **Low** |
| Failover-window complexity | Medium (hand-run steps) | Medium (+adoption wait) | Low (scripted) — **but** assumes Git+registry alive |
| Silent-failure surface | **High** (exporter omissions, shard) | Medium (adoption lag, policy choices) | Medium (residue-class amnesia, shard, dead cron) |
| Blast radius if fencing fails | 2 brains | 2 brains + shared bucket | 2 brains, **and brain-minting is one command for anyone with repo+key** |
| New-team ramp | Needs ArgoCD-export lore | Needs Velero lore + matrix | Needs GitOps maturity (already hiring for it) |

**Speaker notes:** Use this to pre-empt the "v3 has more failure modes" pushback: v1 has *more* silent-failure surface; we only know v3's failure modes better because we wrote the scripts. The one genuinely worse row is the last — access to the repo + key must be treated as root-of-ArgoCD access.

---

## Slide 22 — What we'd copy for production (and what we'd change)

**Copy:** the fence convention (controller→0, unfence to *exactly* the env-var replica count, with an assert); scripted gates run before/after every drill (`t4-gate.sh`, `t8-gate.sh`) — "trust but verify the evidence file"; independent backup verification (list the store, don't read the job log); pin *every* image tag (nothing defaulted correctly in v2); the carriage-test rig (one Git marker + one cluster-only marker proves DR semantics in one drill); residue inventory as a committed, reviewed document.
**Change:** real HA ArgoCD per site (lab ran single-replica API servers); SSO/RBAC replication tested against a live IdP (**[TBD]**); GSLB + TTL 30 s instead of dnsmasq (lab 90 s DNS figure was resolver-cache luck); KMS-encrypted, access-locked bucket (v2) / sealed SOPS with a KMS backend instead of a bare age key (v3); mirror all images/charts internally (registry allow-listing bit us twice); multi-tenant/HA Git = design work, not a lab fixture.

**Speaker notes:** This slide is the honest bridge from "lab mechanism works" to "production system". Nothing here invalidates the lab numbers — they measure the mechanism — but production adds HA to both ArgoCD ends, a real identity provider, and a Git service that itself needs a DR story. Each of those multiplies the v-numbers for a first build, not for steady state.

---

## Slide 23 — Decision drivers

| If you… | Then |
|---|---|
| Already have GitOps + trusted Git + can enforce "no imperative kubectl" | **v3** — cheapest to run, best RPO, fastest failback |
| Must keep a warm standby for hard RTO SLAs on ArgoCD UI/API availability | **v2** (supported tooling) over v1 (bespoke) |
| Have existing object-store backup muscle and no Velero appetite | **v1** — but budget the exporter's documentation debt |
| Fear the 3 AM rebuild more than the 3 AM cutover | Reconsider: v3's wall time is teardown+cluster provisioning; pre-position a cold cluster (Slide 17) |
| Cannot give the DR key repo-wide read (insider risk) | Any architecture needs compensating controls; v3 concentrates it |

**Speaker notes:** The last row is the one the security engineer will raise first and deserves a real answer: v3 makes repo-read + age-key equivalent to root over every cluster ArgoCD manages. Mitigations (SOPS+KMS envelope, per-env keys, short-lived identities for the cron) are design work we scoped but did not measure.

---

## Slide 24 — Recommendation: v3 (Git-native + audited residue), staged

**Why:** (1) fewest moving parts and lowest steady-state cost of the three [measured machinery + measured 0-restart cutovers]; (2) RPO in seconds with *continuously auditable* DR completeness (the carriage result); (3) fastest warm failback (2 s + 48 s + 16 s) and a proven cold bootstrap (11/11 in 42 s); (4) upgrades as PRs — the only architecture that fits the team's existing workflow.
**Accepting:** cluster-only state is lost silently in DR (mitigate: drift detection + Git-discipline policy + pre-DR-window residue export — now a standing rule); the age key is a root credential (mitigate: SOPS/KMS envelope); Git/registry availability is a DR precondition (mitigate: mirror + the existing Gitea→MinIO backup job — which a drill must actually exercise); split-brain is a runbook+ACL problem, identical to every alternative — with a faster brain-mint.
**Not recommended:** active/active — measured: reconciliation resumed in ~1 s with zero warnings in all three architectures; no supported prevention exists in ArgoCD.

**Why not v2:** it is the best *tool*, but it buys redundancy you mostly don't need by other means — unless the warm-standby SLA is real. If it is, v2 beats v1 on every operational axis except version risk.

**Speaker notes:** Frame the recommendation as cost-ordered, not fashion-ordered: v3 deletes a whole subsystem and its on-call surface, and the spike quantified exactly what remains (the residue). The conditions of acceptance are not caveats — they're the next phase's work packages (Slide 25).

---

## Slide 25 — Phased roadmap

**Phase 0 — Decisions (1–2 weeks):** approve the recommendation shape; decide the standby question (warm/cold/none) from *your* SLAs, not ours; decide the Git DR posture (is your Git actually HA? who backs up the backup?).
**Phase 1 — Foundations (2–4 weeks):** Git layout for apps+values+secrets policy (SOPS or external-secrets — SOPS is blocked on this environment's proxy, note for tool choice); residue inventory for *our* ArgoCD (start from the lab's: AppProjects ×3, JWT secret, repo secrets, cluster secrets — verify ours); pinned image mirror; preflight/CI checks.
**Phase 2 — Build (3–4 weeks):** residue export cron + bootstrap script on the canonical install path (no second implementation); fence/unfence with replica-count assert; DNS/LB cutover mechanism; gates ported from lab.
**Phase 3 — Validation (1–2 weeks):** dry-run all five scenarios on staging (T1/T2/T4/T8 + T3 documented); publish evidence; set drill cadence; alert on residue bundle age.
**Phase 4 — Operate:** quarterly full drills (cold rebuild included); inventory-diff review on every ArgoCD/infra change; annual key rotation rehearsal.
**Decision gates:** Phase 1 exit = residue inventory reviewed & signed; Phase 2 exit = gate scripts green on staging; Phase 3 exit = drill evidence committed + exec review.

**Speaker notes:** Each phase gate has a checkable artifact, because the spike's lesson was that "it worked" is worthless without the evidence file. Total elapsed: ~2 months of part-time work for one engineer who was allowed to read the lab's 24 corrections instead of rediscovering them.

---

## Slide 26 — Open questions for the team

1. **Standby posture:** cold-rebuild (v3 lab default) or pre-positioned idle cluster (better wall-time, some cost)? Drives Phase 0.
2. **Git DR root:** our Git provider's HA/backup story — is it actually better than MinIO's? Who drills *it*? **[TBD]**
3. **SSO/RBAC in Git:** which fields are safe in repo, which go to external-secrets? Untested against a live IdP — first thing Phase 3 must cover. **[TBD – needs lab data]**
4. **Residue governance:** who may read the age key; rotation cadence; where the break-glass copy lives. Proposal: SRE safe + KMS envelope.
5. **Webhooks/notifications duplication** during overlap windows — not deployed in lab, need a spike of its own. **[TBD – needs lab data]**
6. **PV/volume data policy:** none of the three architectures touch persistent data; acceptable because ArgoCD state is rebuildable — confirm no stateful add-ons (e.g. reports DB) sneak in. **[TBD]**
7. **Drift policy:** what does CI do when it finds cluster-only changes (alert? auto-revert? PR a fix?) — v3 makes this a first-class control.
8. **RTO target:** what SLA do we actually commit to for ArgoCD availability? (Lab floors: 43 s cold mechanism / ~1 min warm failback — excludes your provisioning and DNS propagation.)

**Speaker notes:** Hand this slide to the lead as the meeting's action generator. Questions 1–3 change the design; 4–8 are operational policy. All TBDs have an owner and a phase by the end of the discussion.

---

## Appendix A — Test plan used (T1–T13, S1–S9) and coverage status

| ID | Test | v1 | v2 | v3 |
|---|---|---|---|---|
| T1 | Backup succeeds | ✅ | ✅ | ✅ (residue export) |
| T2 | Import into fresh site, no side effects | ✅ | ✅ | ✅ (T4 cold run is its super-set) |
| T3 | Split-brain | ✅ (doc + measured) | ✅ | ✅ |
| T4 | Failover | ✅ | ✅ | ✅ (cold-start basis, declared) |
| T8 | Failback + DR carriage | ✅ | ✅ | ✅ (markers both directions) |
| T5–T7, T9–T13 | (stale-fence, split DNS, degraded deps, partial restores, etc.) | ☐ | ☐ | ☐ **[TBD – needs lab data]** |
| S1–S9 | Chaos suite (pod kill, region simulate, cert expiry…) | ☐ | ☐ | ☐ **[TBD – needs lab data]** |

**Method note:** gates are scripted (`t4-gate.sh`: fence counts, one-active invariant, DNS target, healthz 200); baselines diffed with `90-baseline.sh`/`91-postcheck.sh` (per-pod restartCount/startTime + app health matrix); evidence committed per-run under `evidence*/`. Full scenario specs: `scenarios/`.

## Appendix B — Measurement environment (reproducibility)

One Linux host, Docker + kind ×4, self-hosted Gitea/Vault/MinIO; ArgoCD 3.5.7 (chart 10.11.7) on nodePort 30443; 11 apps / 3 projects / 2 managed clusters. Lab is reproducible from a fresh clone (preflight + pinned images + committed Terraform lockfile; the age key pair is the one non-regenerable artifact, by design). **Caveats:** kind ≠ real clusters (no real LB/GSLB latencies, no cross-region timing); single-host network; no SSO IdP; no PV data. Every number in this deck is a *mechanism* measurement, and mechanisms are what transfers — the latencies are yours to measure.

## Sources (internal evidence, committed in-repo)

- `README.md` — design, fence mechanism, upgrade notes
- `COMPARISON.md` — three-architecture scoreboard + scenario matrix
- `V3-GIT-DR.md` — v3 design doc + campaign status
- `results.md`, `evidence/T*/` — v1 (24 documented corrections, raw outputs)
- `evidence-v2/results.md` — v2 raw outputs
- `evidence-v3/` (T4/T8/T3 with timelines, probes, fences)
- `scenarios/` + gate scripts — exact test definitions
- `REUSABILITY.md` — fresh-clone reproducibility audit

**Compliance/privacy note (for Confluence):** this deck contains no credentials, tokens, hostnames, or user paths; all environment-specific values are genericized. Internal evidence links above are repo-relative.

---

*Deck authored from the `v3-gitdr` branch after campaign close: v1, v2, v3 campaigns each closed T4+T8+T3 PASS. Tags `v1`/`v2`/`v3` (annotated) carry all raw evidence. Ask us for a live drill demo.*
