# Argo CD Active/Passive Failover Lab

A reproducible lab that designs, runs, and **measures three disaster-recovery
architectures for an Argo CD control plane** — end to end, on identical
scenarios and gates, so the architectures can be compared honestly.

Built and measured Nov–Dec 2026. All three campaigns are complete; the
conclusions and every number live in the docs below.

## Start here

| Question | Read |
|---|---|
| Presentation of results (26 slides, Confluence-ready) | [`SPIKE-PRESENTATION.md`](SPIKE-PRESENTATION.md) |
| The scoreboard: v1 vs v2 vs v3 side by side | [`COMPARISON.md`](COMPARISON.md) |
| How v3 (Git-native DR) was designed and run | [`V3-GIT-DR.md`](V3-GIT-DR.md) |
| Rebuilding the lab on a fresh machine | [`REUSABILITY.md`](REUSABILITY.md) |
| Corrections applied to the source procedure | [`results.md`](results.md) |
| Raw evidence per campaign | `evidence/` (v1), `evidence-v2/`, `evidence-v3/` |
| Editable diagrams | [`SPIKE-DIAGRAMS.drawio`](SPIKE-DIAGRAMS.drawio) (PNGs in `images/`) |

## The three architectures

| | Mechanism | Git anchor | Write-up |
|---|---|---|---|
| **v1** | Manual export → age-encrypt → MinIO, restore by hand | tag `v1` (`8f0470e`) | `results.md`, `evidence/` |
| **v2** | Velero with one shared MinIO bucket, storage-sync adoption | tag `v2` (`ad543bc`) | `evidence-v2/` |
| **v3** | Git-native: repo is the backup; DR = `71-gitdr-bootstrap.sh` + age-sealed residue bundle | tag `v3` (`aa7c858`), branch `v3-gitdr` | `V3-GIT-DR.md`, `evidence-v3/` |

All three campaign tags are annotated and sit on one linear history line —
`git diff v1 v2`, `git diff v2 v3` compare architectures directly.
Caveat: the tracked `v3/` directory shadows the tag in bare references; use
`refs/tags/v3` when resolving it.

**Headline result:** v3 is the fastest mechanism path (RPO in seconds; a torn-out
site rebuilds to 11/11 Synced in 42 s — ~10.5 min wall including teardown;
failback ~66 s), and DR completeness becomes auditable at any moment
("is it committed?"). But Git adds **no split-brain protection** — two
unfenced brains both reconcile within ~1 s, silently — and the residue bundle
is a real (tiny) backup subsystem, because cluster-only state cannot be
reconstructed from Git.

## Bringing the lab up

```bash
git clone <this repo> && cd argocd-failover-lab/lab
make preflight      # checks host prerequisites, prints fixes
make up             # hosts -> clusters -> infra -> coredns -> argocd ->
                    #   bootstrap -> terraform
make down           # full teardown
```

Requirements (enforced by `make preflight`, details in `REUSABILITY.md`):
Linux with docker + kind `v0.30.0`, kubectl, helm, terraform, `age`, `jq`;
passwordless sudo for the host dnsmasq and netns-route steps. DNS:
`argocd.lab.test` resolves to the **active** site; Argo CD UI on nodePort 30443.

`lab/scripts/` are numbered by phase: `00–02` prep/certs/Gitea, `10–31`
clusters + Argo CD, `40–55` bootstrap/RBAC/Terraform/DNS, `60–64` v1/v2
backup tooling, `70–71` v3 residue export + bootstrap, `90–99` baseline,
teardown, checks.

## Testing

Scenario definitions and pass/fail gates: `scenarios/` (`t4-gate.sh`,
`t8-gate.sh`); the full T1–T13 / S1–S9 test plan with honest per-version
coverage is Appendix A of the deck. Rerun rules that keep results
comparable: fences are verified before every scenario (passive site =
`argocd-application-controller` at 0 replicas), and one site is active at
all times.

## Safety and repo hygiene

- **One brain active.** Never unfence the passive site against live shared
  destinations outside a controlled test — Argo CD has no fencing handshake.
- `lab/state/` (secrets, tfstate, age keys) and `evidence/**/secrets/` are
  gitignored and exist only on the lab host. The Vault unseal key pair is
  the only non-regenerable state — back it up before wiping.
- `v3/residue/*.age` bundles are Git-**tracked by design** (age-encrypted;
  under Git-native DR the repo must carry them).
- The v1 reference worktree (`~/argocd-failover-lab-v1`) is read-only; never
  commit there.
- `scripts/99-gitleaks.sh` runs the leak scan used before commits; the one
  known historical finding (a deliberately planted key in `evidence/T4/`) is
  documented and expected.
