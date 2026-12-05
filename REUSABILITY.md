# Rebuilding the lab on a fresh machine

Audited 2026-12-04 after the v3 campaign. The question: can `git clone` + one
command reproduce this lab, or is it secretly welded to the original host?

## The path

```bash
git clone <this repo> && cd argocd-failover-lab/lab
make preflight        # checks every prerequisite below, prints fixes
make up               # networks/infra -> clusters -> coredns -> argocd ->
                      #   bootstrap -> terraform  (scripts 05..50)
```

`make up` runs: `00-hosts-check` → `10-clusters` → `00-prepare` (infra
containers: gitea, minio, vault, via docker-compose) → `20-coredns` →
`30-install-argocd` → `40-bootstrap` → `50-terraform`.

## Host prerequisites (enforced by `make preflight`)

- Binaries: docker, kind (**v0.30.0** — every evidence run used it), kubectl,
  helm, terraform, age, git, curl, jq.
- Docker daemon reachable; user in the docker group.
- Passwordless sudo (host dnsmasq in `55-labdns`, netns routes in
  `50-terraform`). Without it those steps prompt, they don't fail.
- `fs.inotify.max_user_instances` ≥ 4096 and `max_user_watches` ≥ 262144 —
  stock 128 broke kind on this host during the v2 rebuild; persist via
  `/etc/sysctl.d/`.
- Python3 + bcrypt (imported by `40-bootstrap`; pip3-installs itself if pip
  is present).
- Optional: `gitleaks` (`make gitleaks`), velero CLI (v2 scenarios only),
  `~/vault.age` or `$VAULT_AGE_KEY` for unattended vault unseal
  (`00-hosts-check.sh` prints the exact terraform invocation for your case).

## What a clone carries (verified by inspection)

- **No machine-specific paths**: scripts derive `LAB` from their own location;
  the Makefile self-locates; the DNS resolver/gateway IPs are derived from
  `docker network inspect argolab-internal` (docker may pick a different
  subnet on a fresh host — old code hardcoded `172.30.0.1` and would have
  bricked DNS there).
- **Helm repos self-register**: `30-install-argocd.sh` and
  `62-velero-install.sh` run `helm repo add` when the repo is missing, so a
  clone with an empty helm cache works.
- **Terraform is pinned**: `.terraform.lock.hcl` (with hashes) is tracked.
  The provider binaries are **not** in Git (GitHub's 100 MB per-file limit;
  the argocd provider is ~129 MB) — run `lab/terraform/fetch-provider.sh`
  once on a fresh clone to pull them from the `lab-deps` GitHub Release,
  then `terraform init` works offline from the restored cache.
- **Pinned images**: kind node `v1.31.4`, gitea, vault `1.17.2`, minio
  (digest-pinned) compose files under `lab/infra/`.
- **Secrets regenerate**: `lab/state/` is gitignored and rebuilt by
  `00-prepare`/`40-bootstrap`; `v3-age.{key,pub}` regenerate on first
  `70-gitdr-export-residue.sh` run. (Deliberate — see project rule #134.)

## Caveats — what "reproducible" does NOT mean

- **A fresh lab is not a campaign state.** After `make up` you have a working
  two-site lab; the fence states, DNS active-site choice, residue bundles,
  and evidence directories only exist after you run scenarios
  (`scenarios/`, `evidence-v3/` scripts).
- **Not yet drilled end-to-end on a virgin host.** The prerequisites above are
  each backed by a real failure this lab hit and fixed, and `preflight`
  encodes them, but no from-scratch clone→`make up`→full-campaign run on a
  clean machine has been recorded. Treat the first fresh-host run as a check.
- Registry pulls (kind images, gitea, ghcr/docker.io images) need network at
  build time; images are not vendored.
- If the host has an existing `argolab-internal` docker network at a different
  gateway, tear it down first (`make down`) rather than overriding `GW_IP`.
