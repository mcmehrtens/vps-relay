# vps-relay

Infrastructure-as-code for a locked-down public-facing relay VPS. A bare Linode
(Debian, Chicago) runs Traefik + a tagged Tailscale node and reverse-proxies
public traffic into home services over the tailnet. Four services today: a
public **Minecraft Java** server, **Immich** (`photos.mehrtens.com`), the
**authentik** IdP (`auth.mehrtens.com`) that backs Immich's OIDC login for
off-tailnet users, and an **iCloud MCP** connector (`mcp.mehrtens.com`) that only
Claude's servers may reach — all hosted on the home NAS.

The box is disposable: everything here reproduces it from scratch. Secrets live
only in `.env` (gitignored) and in the Linode user-data field — never in git.

---

## Architecture

**Minecraft** (raw TCP, no TLS):

```
player (off-tailnet)
  → mc.mehrtens.com  (Cloudflare A → VPS public IP)
  → VPS Traefik :25565  (raw TCP, HostSNI(`*`))
  → tailnet dial → 100.102.3.49:25565  (NAS traefik node, tag:home-infra)
  → NAS tailscale serve → NAS Traefik :25565
  → minecraft container
```

**Immich** (TLS passthrough, SNI-routed):

```
family (off-tailnet)
  → photos.mehrtens.com  (Cloudflare A → VPS public IP, grey cloud)
  → VPS Traefik :443  (TCP, HostSNI(`photos.mehrtens.com`), tls.passthrough)
  → tailnet dial → 100.102.3.49:8443  (NAS traefik node, tag:home-infra)
  → NAS tailscale serve --tcp=8443 → NAS Traefik :8443 ("public" entrypoint)
  → immich_server:2283  ← TLS terminates HERE, on the NAS, with the LE cert
```

**authentik** (TLS passthrough, SNI-routed, **with real client IP preserved**):

```
browser (off-tailnet)
  → auth.mehrtens.com  (Cloudflare A → VPS public IP, grey cloud)
  → VPS Traefik :443  (TCP, HostSNI(`auth.mehrtens.com`), tls.passthrough)
       VPS TCP service prepends PROXY v2 header  ← real client IP captured here
  → tailnet dial → 100.102.3.49:8444  (NAS traefik node, tag:home-infra)
  → NAS tailscale serve --tcp=8444 (transparent pipe, NO --proxy-protocol)
  → NAS Traefik :8444 ("public-auth" entrypoint, parses PROXY v2)
  → authentik server:9000  ← TLS terminates HERE, on the NAS, with the LE cert
```

**iCloud MCP** (TLS passthrough, SNI-routed, PROXY v2, **Anthropic-only at L4**):

```
Claude (Anthropic's servers, 160.79.104.0/21 + 153.61.208.0/20)
  → mcp.mehrtens.com  (Cloudflare A/AAAA → VPS public IP, grey cloud)
  → VPS Traefik :443  (TCP, HostSNI(`mcp.mehrtens.com`), tls.passthrough,
       TCP ipAllowList: anyone else is dropped here)
       VPS TCP service prepends PROXY v2 header
  → tailnet dial → 100.102.3.49:8445  (NAS traefik node, tag:home-infra)
  → NAS tailscale serve --tcp=8445 (transparent pipe, NO --proxy-protocol)
  → NAS Traefik :8445 ("public-mcp" entrypoint, parses PROXY v2,
       HTTP ipAllowList on the real client IP + rate limit)
  → mcp-gateway:3000 (agentgateway: authentik JWT + per-tool allowlist)
  → icloud-mcp:8000 (internal-only network)
```

authentik is the third SNI-routed HTTPS service, and the first to use the
**PROXY protocol** chain: the VPS emits a PROXY v2 header on its TCP service, the
plain `tailscale serve --tcp` passes it through untouched, and the NAS
`public-auth` entrypoint parses it (`proxyProtocol.trustedIPs: 127.0.0.1`) to
recover the genuine client IP for authentik's audit log. Immich and Minecraft do
**not** use this today (they log the loopback/relay IP); the same emit/parse pair
can be added to them later — Minecraft additionally needs a PROXY-aware server
(Paper) to consume it. See **HTTPS services** below for the full mechanism and
the one rule that matters (serve must stay a transparent pipe).

The four never interact: Minecraft on its own `:25565` entrypoint with
`HostSNI(*)`, Immich, authentik and the MCP connector on the shared `:443`
entrypoint matched by exact SNI to separate NAS backend ports (`:8443` Immich,
`:8444` authentik, `:8445` MCP). The public port for all HTTPS services is
**`:443`**; `:8443`–`:8445` are only the NAS-side backends the relay dials over
the tailnet — they never appear in a URL or a firewall rule.

**Security model.** The VPS is treated as hostile. It can reach exactly four
ports on one home tailnet node — `traefik-node:25565` (Minecraft),
`traefik-node:8443` (Immich), `traefik-node:8444` (authentik), and
`traefik-node:8445` (MCP) — and nothing else, enforced by a port-scoped Tailscale ACL, machine-checked on every policy
save. It never terminates TLS (Immich/authentik pass through by SNI; Minecraft is
raw TCP), so a compromised relay holds no keys and can read no traffic. On the
NAS side, `:8443`–`:8445` are dedicated Traefik entrypoints that each serve
**one app only** (entrypoint scoping), so even a forged-SNI request can't reach
`watch`/the dashboard — a second, independent layer beneath the ACL. authentik
adds a third guard: its **public** router 403s `/if/admin` and the API paths that can
change code (reachable only over the tailnet/LAN). The PROXY-protocol parse on the NAS side
trusts loopback only (`127.0.0.1`), which is safe because `:8444`/`:8445` are
reachable solely via `serve` over loopback — never widen it, and never enable PROXY parsing
on the VPS's public `:443` (the VPS only *emits*; parsing there would allow IP
forgery). The host's `sshd` is purged; admin is Tailscale SSH (`tag:vps-admin`)
only, with LISH as break-glass. The containers are locked down too: Traefik runs as a
non-root user without capabilities, and Tailscale has only the two it needs.
`scripts/check-hardening.py` (part of `lint.sh`) fails when a service loses a setting.

**Repo contents**

| File                     | Purpose                                                                       |
| ------------------------ | ----------------------------------------------------------------------------- |
| `bootstrap.sh`           | Idempotent host setup: hardening, Docker, host TS, stack                      |
| `update.sh`              | One-command maintenance: apt upgrade, image bumps, reboot if needed (see **Updates**); also run nightly by the timer |
| `host/`                  | Host config: nightly 04:00 update timer, needrestart config, `install.sh` (run by `bootstrap.sh` and every update) |
| `renovate.json`          | Dependency updates: 1-day cooldown, digest pins, automerge short of majors |
| `.github/workflows/`     | `ci.yml` (gates every PR into `main`), `renovate.yaml` (self-hosted Renovate) |
| `scripts/`               | `lint.sh` / `smoke.sh`: what CI runs (and the pre-push hook)               |
| `compose.yaml`           | Traefik + tagged Tailscale relay container                                    |
| `traefik.yaml`           | Static config: `:25565` + `:443` entrypoints, file provider                   |
| `traefik/minecraft.yaml` | Dynamic TCP router (Minecraft) → NAS traefik node `:25565`                    |
| `traefik/immich.yaml`    | Dynamic TCP router (Immich, SNI passthrough) → NAS traefik node `:8443`       |
| `traefik/authentik.yaml` | Dynamic TCP router (authentik, SNI passthrough, **PROXY v2 emit**) → NAS traefik node `:8444` |
| `traefik/mcp.yaml`       | Dynamic TCP router (iCloud MCP, SNI passthrough, **Anthropic-only allowlist**, PROXY v2 emit) → NAS traefik node `:8445` |
| `cloud-init.yaml`        | User-data: clone + inject secrets + run bootstrap (NOT committed; holds keys) |
| `.env` / `.env.example`  | Two Tailscale auth keys (`.env` gitignored)                                   |
| `mc-temp/`               | NAS-outage playbook (**dormant**): disposable Linode that hosts Minecraft itself while the NAS is down (see its README) |

---

## External prerequisites (live outside this repo)

These persist across VPS rebuilds. Set them up once.

### 1. Tailscale auth keys

Two keys, from the Tailscale admin console → Settings → Keys. Both:
**Reusable**, **Ephemeral**, **Pre-approved**.

| Key                | Tag             | Used by                          |
| ------------------ | --------------- | -------------------------------- |
| `TS_AUTHKEY_ADMIN` | `tag:vps-admin` | `bootstrap.sh` (host node)       |
| `TS_AUTHKEY_RELAY` | `tag:vps-relay` | `compose.yaml` (relay container) |

Reusable so rebuilds re-auth without minting new keys; ephemeral so destroyed
nodes self-prune; pre-approved so a node never stalls awaiting manual approval.

The matching ACL must already grant `tag:vps-relay → traefik-node:25565`,
`traefik-node:8443`, `traefik-node:8444`, and `traefik-node:8445` and nothing else (the data-plane
lockdown). The tailnet policy lives separately from this repo.

### 2. Cloud Firewall `relay-fw`

A persistent Linode resource — created once, selected at every VPS create.
See **Recreating `relay-fw`** below if it's ever deleted. Day to day you just
pick it in the create flow.

### 3. Cloudflare DNS

A records `mc.mehrtens.com`, `photos.mehrtens.com`, and `auth.mehrtens.com` →
VPS public IP, all **DNS only (grey cloud)**. See **DNS** below.

### 4. This repo, public on GitHub

`cloud-init.yaml` clones it by HTTPS. No secrets are committed, so public is
fine. Update the clone URL in `cloud-init.yaml` to match. The box deploys
whatever is on `main` every night, so apply **One-time GitHub setup** below.

---

## Secrets — `.env`

Copy the example and fill in the keys:

```
cp .env.example .env
# edit .env — paste the two tskey-auth-... values and the ping key
```

`HEALTHCHECKS_PING_KEY` is optional: the ping key of the Healthchecks.io project that
watches the nightly run (see Updates).

`.env` is gitignored. `docker compose` auto-loads it for `${TS_AUTHKEY_RELAY}`
interpolation; `bootstrap.sh` sources it for `${TS_AUTHKEY_ADMIN}`.

---

## Provision a fresh VPS (canonical workflow)

1. Fill `cloud-init.yaml`: set the GitHub clone URL and paste the real keys
   into the `write_files` `.env` block. (This filled-in file holds secrets —
   keep it local, don't commit it.)
2. Validate: `cloud-init schema --config-file cloud-init.yaml`
3. Linode → Create Linode:
   - Debian, Chicago region, Nanode 1 GB.
   - **Firewall: select `relay-fw`** (attaches at create).
   - **User Data:** paste the contents of `cloud-init.yaml`.
   - Create.
4. Wait ~3–5 min, then **don't SSH** — test from off-tailnet (see Verification).

That's it. No post-create steps in the normal case.

> Fallback: if your account's networking mode won't let a firewall attach at
> create (newer "Linode Interfaces" mode), attach `relay-fw` via the Linode's
> Network tab after create. Recent creates have attached at create time.

---

## Rebuild (same IP)

Linode → the Linode → **Rebuild**. Provide Debian + the same user-data. The OS
is reinstalled, cloud-init re-runs, the **public IP is retained** (so Cloudflare
needs no change). Old ephemeral nodes self-prune; new ones re-register. Use this
for a clean OS reset without churning DNS.

## Reboot

A plain reboot does **not** re-run cloud-init. Containers return via
`restart: unless-stopped`; the host Tailscale node and the relay container
re-auth from persisted state. Expect a few seconds of Traefik dial errors
before the tailnet comes up, then steady state. Nothing to do.

## Updates

### What's automatic

Everything. `main` is the desired state, and the box converges on it every night.

| Component | Updated by | When it lands on the box |
| --- | --- | --- |
| Traefik / relay Tailscale images | Renovate PR → CI → automerge (major: waits for you) | next 04:00 run |
| Debian packages, Docker engine, host Tailscale | `apt full-upgrade` in the nightly run | 04:00, every night |
| Debian security updates | also `unattended-upgrades` (~06:00, never reboots) | daily |
| Services on replaced libraries (glibc, OpenSSL, …): `tailscaled`, `containerd`, … | `needrestart -r a` in the nightly run | 04:00, only those affected |
| Reboot (new kernel, `/run/reboot-required`) | the nightly run | 04:00, only if needed |
| This repo (`git pull --ff-only`) | the nightly run | 04:00 |

**The nightly run** is `host/vps-relay-autoupdate.timer` (04:00
America/Chicago, installed by `bootstrap.sh`, so a re-roll keeps it). It pulls
the repo, then runs `update.sh --spawn`: exactly the run `./update.sh` does by
hand (apt full-upgrade + autoremove → git pull → converge `host/` (timer units,
needrestart) → needrestart → `docker compose pull && up -d`, with rollback → prune →
reboot if needed), in the same
`vps-relay-update` unit, logging to the same `/var/log/vps-relay-update.log`.
So a manual run and the nightly one can never overlap, and `./update.sh
--status` / `--follow` report on either. Expect a minute or two of relay
downtime most nights (container recreate, Docker or `tailscaled` restarts) and
2–3 minutes on reboot nights.

**needrestart** (`host/needrestart.conf`) closes the gap a library update
leaves: the new glibc/OpenSSL is on disk, but running daemons keep the old copy
mapped until restarted. Its apt hook only *lists* (so unattended-upgrades'
morning run never restarts anything); the nightly run restarts the affected
services at 04:00, skipping that step on nights it reboots anyway. It never
restarts `docker` (upstream default: that would bounce the containers; the
engine restarts on every docker-ce upgrade and reboot instead) or
`vps-relay-*` (the update run itself). Containers carry their own libraries and
are unaffected; their fixes come via image bumps. A library update that lands
after 04:00, and a kernel, wait for the next night.

The timer isn't `Persistent`: if the box was down at 04:00 it skips that night
rather than rebooting at a random hour when it comes back.

**A failed step doesn't stop the run.** If apt can't reach a repo, the images still
update, and the other way round. The run then ends in `RESULT: failed` with every
problem listed. It doesn't reboot after a failed `full-upgrade`, because a
half-installed kernel may not boot.

**A container update that breaks the relay is rolled back.** After `up -d`, both
containers must run, the relay's Tailscale node must be connected, and `auth.` and
`photos.mehrtens.com` must answer through this box's Traefik, within 3 minutes and
still so 20 s later. Only a name that answered before the update counts, so a NAS
outage doesn't cause a rollback. (`mcp.` lets only Anthropic in and Minecraft isn't
HTTPS, so neither is asked.) If the relay fails, the run starts the last config that
passed. If that works, it holds the new one back until it changes in git. To retry it
sooner, `rm /var/lib/vps-relay/held` and run `./update.sh`.

**The containers run from a copy of the config**, not from the checkout: each run copies
`compose.yaml`, `traefik.yaml` and `traefik/` to `/var/lib/vps-relay/configs/<hash>/`. So
a `git pull` alone changes nothing, `./update.sh` applies it, and any change to these files
restarts Traefik, which drops open connections. A plain `docker compose up -d` (and so
`bootstrap.sh`) uses the checkout instead, until the next run.

**Healthchecks.io tells you when a night goes wrong.** `host/vps-relay-check.timer` runs
`update.sh --check` at 04:30. It waits for a run or reboot to finish, then pings the
check `vps-relay-update` (cron `30 4 * * *`, America/Chicago, grace 1 hour). It reports
a failure if tonight's run never happened or had a problem, the relay is unhealthy, or
any systemd unit has failed. If the box is down or the timer is gone, the missing ping
alerts. For details, run `./update.sh --status` from the laptop.

What does *not* wait a day or for review: Debian, Docker engine and host
Tailscale packages come straight from their apt repos. A Docker engine major
lands on the box the night it's published. If that ever bites, hold it with
`apt-mark hold docker-ce docker-ce-cli` and say so here.

### Turning it off

`systemctl disable --now vps-relay-autoupdate.timer` on the box. The next manual
`./update.sh` (or `bootstrap.sh`) turns it back on, because both reinstall the
units; to keep it off, delete the timer units from `host/` instead.

### Running it by hand

From a repo checkout on your laptop:

```
./update.sh              # upgrade everything; reboot only if one is pending
./update.sh --no-reboot  # same, but leave the reboot to you
./update.sh --follow     # re-attach to the current run (alias --attach)
./update.sh --status     # wait for a definitive result + health check
```

It SSHes to `root@vps-relay` (override with `VPS_HOST=...`) and runs
`/root/vps-relay/update.sh` there, which: `apt full-upgrade` + autoremove →
`git pull --ff-only` → `host/install.sh` → `needrestart -r a` →
`docker compose pull && up -d`, with rollback → `docker image prune -a` → reboot if `/run/reboot-required` exists or a newer kernel is installed.

**Why it survives the SSH drop.** Admin SSH *is* `tailscaled`, and apt may
upgrade it. When `tailscaled` restarts, every session drops and anything running
inside it can be killed too, including a half-finished `dpkg`. So the work runs in
a transient systemd unit (`vps-relay-update`, its own cgroup) that logs to
`/var/log/vps-relay-update.log` (previous run: `.log.prev`); the SSH session only
tails that log.

**How it knows it's done.** How a streaming session ends proves nothing: a
session killed by a `tailscaled` restart or by shutdown exits with an arbitrary
code. So after every stream the laptop side asks the box for `--status`, and
retries through drops and the reboot (up to 15 min) until the box reports a
result. Success means the run's result is `ok` (or it rebooted, and this boot is
newer than that result), the system is `running`, both containers are up, and the
relay's Tailscale node is connected. Unhealthy within 5 min of boot counts as
"still coming up"; after that it's a failure. Ctrl-C while streaming only
detaches; the run keeps going.

Expect a short outage of all three services: the Docker engine upgrade restarts
the containers, a `tailscaled` restart takes the admin path away for a minute or
two, and a reboot takes about 2–3 minutes.

Each start runs `git pull` on the box *before* launching, so the run always uses
the script you just pushed.

## Dependency updates (Renovate)

Renovate is self-hosted (`.github/workflows/renovate.yaml`, daily and on every
push to `main`) and uses a GitHub App token, so its PRs trigger CI. The push
trigger matters because `main` requires PR branches to be up to date: each
automerge leaves the other open PRs behind, and the rerun rebases them so they
merge one after another instead of one per scheduled run. Renovate skips a
rebase that wouldn't change the branch's files (a PR that already holds what
just merged), which would leave that PR behind with its automerge blocked, so
a step before Renovate puts the `rebase` label on every automerge PR that is
behind and Renovate rebases it regardless. The daily run is scheduled for 04:17
Chicago time, but GitHub often starts it hours late. `renovate.json` covers the
images in `compose.yaml`, the CI tool images and zizmor version in
`scripts/lint.sh`, GitHub Actions and Renovate's own image. It leaves the dormant
`mc-temp/compose.yaml` alone (its README says when to update that):

- **Nothing is adopted until it's a day old.** The relay is on the public
  internet, so patches matter more than extra caution. This only works where Renovate
  gets a release date: Docker Hub (all the relay's images) and PyPI. Docker Hub
  dates are the tag's *last push*, so a re-pushed tag (official images like
  `traefik` are rebuilt when their base image changes) restarts the clock.
- **Images are pinned by digest** (`traefik:v3.8.0@sha256:…`), so the box pulls
  exactly the bytes CI tested. A re-pushed tag arrives as a `digest` PR.
- **GitHub Actions and Renovate itself wait 7 days.** They run with this repo's
  secrets and nobody reviews their bumps, so the wait gives others time to spot a
  malicious release.
- **Patch, minor and digest** bumps of everything share **one PR**, which
  automerges once CI (`lint`, `smoke`) is green. The box picks them up at 04:00.
  An update that is still too young is left out of the PR; it doesn't hold the
  others up. The tools CI itself uses (`scripts/`) get their own PR, so a new
  linter version that fails CI can't hold back the relay's patches.
- **Major** bumps (Traefik v4, Tailscale v2) and **minors of anything before 1.0**
  open a PR labelled `needs-review` and wait for you.
- **Security fixes** (GitHub and OSV.dev advisories) open their own PR labelled
  `security`, after the same 1-day wait. It automerges unless it's a major.
- **An action's existing tag moving to another commit** waits for review. That is
  how tag hijacks look, and the 7-day wait can't catch it (the tag is dated by its
  original release). CI fails on it too: zizmor compares each pin with its version
  comment. Find out why it moved before merging.
- **An action with a published vulnerability** fails CI on every PR until it's
  updated (zizmor; Dependabot doesn't alert on SHA-pinned actions). To skip the
  7-day wait, tick the update in the Dependency Dashboard and run
  `gh workflow run renovate.yaml`.
- **You get an email only when a PR needs you.** `reviewers` requests your
  review on every PR that won't merge itself (such as majors), and on an
  automerge PR only if its checks fail (Renovate's default for automerge PRs).
  A review request is a *participating* notification, so with the GitHub
  settings below it emails you, while PRs that merge themselves stay silent.
- **Healthchecks.io tells you when Renovate stops.** After each successful run the
  workflow pings the check `vps-relay-renovate` (period 1 day, grace 1 day, because
  GitHub starts daily runs up to 22 h late). The check goes down after two days of
  silence, or at once if a PR that should merge itself has been open for more than two
  days. If no runs are failing, look at the repo's **Actions tab**: GitHub can block a
  repo's workflows without telling anyone, and only that page shows it.
- **Urgent CVE?** Don't wait for the cooldown: bump the tag (and digest) in
  `compose.yaml` on a branch, open a PR, merge it once `lint` + `smoke` pass
  (~2 min), then run `./update.sh`. Nobody can push to `main` directly, you
  included.

CI (`.github/workflows/ci.yml`) is what makes automerge safe: `lint` runs
shellcheck, actionlint, zizmor, Renovate's config validator and `docker compose config`; `smoke` pulls the
pinned images and boots Traefik with this repo's static + dynamic config, failing
on any `ERR`. Run the same locally with `scripts/lint.sh` and `scripts/smoke.sh`,
or enable the pre-push hook once per clone: `git config core.hooksPath .githooks`.

## One-time GitHub setup

`main` deploys itself to a box on the tailnet, so who can change `main` is the
security boundary. Settings that live in GitHub, not in this repo:

1. **Renovate app:** install the existing Renovate GitHub App on this repo
   (keep the app on *Only select repositories*), and add `RENOVATE_CLIENT_ID`
   and `RENOVATE_APP_PRIVATE_KEY` as Actions repository secrets, plus
   `HEALTHCHECKS_PING_KEY`, the Healthchecks.io project's ping key.
2. **General:** allow **squash merging** only; enable **Allow auto-merge**,
   **Always suggest updating pull request branches**, **Automatically delete head
   branches**, **Require contributors to sign off on web-based commits** and
   **immutable releases**. **Code security:** CodeQL default setup, *Extended*
   query suite.
3. **Ruleset `main`** (Settings → Rules → Rulesets), target the default branch,
   **no bypass list at all** (not admins, never the Renovate app):
   - Restrict deletions; block force pushes
   - Require linear history; require signed commits (squash merges are signed
     by GitHub, so every commit on `main` shows as Verified)
   - Require a pull request before merging: 0 approvals, dismiss stale
     approvals, require conversation resolution, allowed merge method **squash**
   - Require status checks `lint` and `smoke`, source **GitHub Actions** (so no
     other app can post a passing status), and require branches to be up to
     date (what merges is exactly what CI tested; Renovate rebases its
     branches when they fall behind)
   - No code scanning rule: CodeQL reports on PRs but doesn't gate merging.
     Only what `scripts/lint.sh` and `scripts/smoke.sh` check (the same as the
     pre-push hook) may block a merge, so a push that passes locally passes CI.
   - Plus a **ruleset `tags`**: all tags, creation/update/deletion blocked, no
     bypass (nothing here uses tags).
4. **Actions:** allow only selected actions, with **Require actions to be pinned
   to a full-length commit SHA** (the workflows pin exact commits, so the list
   only needs names). Allowlist exactly what this prints:

   ```sh
   grep -rhoE 'uses: [^ ]+@' .github/workflows | cut -d' ' -f2 | sort -u | sed 's/$/*/'
   ```

   A PR that adds a new action ends in `startup_failure` until it's on the list:
   add it, then re-run CI (`gh workflow run ci.yml --ref <branch>`).

   Workflow permissions: **Read repository contents**; leave **Allow GitHub
   Actions to create and approve pull requests** off. Fork PRs: **Require
   approval for all external contributors**.

5. **Notifications** (your account, github.com/settings/notifications):
   **Participating, @mentions and custom** → Email on (review requests);
   **Actions** → Email, *failed workflows only* (scheduled `renovate` runs
   email you when they fail, e.g. an expired app key); **Dependabot alerts** →
   Email. On the repo's **Watch** menu pick **Participating and @mentions**
   (not *All Activity*, which emails every self-merging PR) or **Custom** →
   *Security alerts*.

## Manual bootstrap (on a live box)

Over Tailscale SSH (`ssh root@vps-relay`), in `/root/vps-relay`:

```
git pull
./bootstrap.sh
```

Idempotent — converges to the desired state. Use after editing repo files on
the live box (fast iteration loop).

---

## Recreating `relay-fw` (only if deleted)

1. Create a firewall from the **Public** template; name it `relay-fw`.
2. **Delete the template's `accept-inbound-ssh` (TCP 22) rule.** Public SSH
   stays closed — admin is Tailscale SSH only and `sshd` is purged. Leaving :22
   open contradicts the design.
3. Keep `accept-inbound-icmp` (ping — liveness, negligible risk).
4. Add inbound `accept-inbound-minecraft`: TCP `25565`, sources
   `0.0.0.0/0` + `::/0`, Accept.
5. Add inbound `accept-inbound-https`: TCP `443`, sources `0.0.0.0/0` + `::/0`,
   Accept. (Public port for Immich, authentik and MCP — they share `:443`,
   separated by SNI. The NAS-side `:8443`–`:8445` backends are reached over the
   tailnet and are **not** firewall rules.)
6. Default inbound **Drop**; default outbound **Accept** (relay needs egress
   for Tailscale coordination/DERP + the tailnet dial).

Final inbound: ICMP, TCP 25565, TCP 443, no :22.

---

## DNS

Cloudflare A records, zone `mehrtens.com`:

| Name     | Type | Value         | Proxy                     |
| -------- | ---- | ------------- | ------------------------- |
| `mc`     | A    | VPS public IP | **DNS only** (grey cloud) |
| `photos` | A    | VPS public IP | **DNS only** (grey cloud) |
| `auth`   | A    | VPS public IP | **DNS only** (grey cloud) |
| `mcp`    | A    | VPS public IP | **DNS only** (grey cloud) |

`auth` and `mcp` also have AAAA records → the VPS's public IPv6; the relay serves
IPv6 (verified 2026-11-13). Anthropic has no outbound IPv6 range, so Claude
always reaches `mcp` over IPv4 and the allowlist drops any IPv6 client.

**Grey cloud is mandatory for all of them.** Cloudflare's proxy only handles
HTTP/HTTPS, so it cannot proxy Minecraft's raw TCP on :25565 at all. For Immich
and authentik the reason differs but the answer is the same: the design is
end-to-end TLS **passthrough** with the cert living on the NAS and the VPS
holding nothing — orange cloud would terminate TLS at Cloudflare's edge and break
that chain (and, for authentik, would also break the PROXY-protocol client-IP
chain). So all stay DNS-only, returning the real VPS IP and stepping out of the
path. Add an AAAA only for a service that should be reachable over IPv6 (the
Linode's public IPv6 and `relay-fw`'s `::/0` rules already work).

### Resolution paths (the three legs)

`mc.mehrtens.com`, `photos.mehrtens.com`, and `auth.mehrtens.com` resolve
identically (they share the relay):

| Path             | Resolver             | Resolves to                   |
| ---------------- | -------------------- | ----------------------------- |
| Public (off-net) | Cloudflare           | VPS public IP                 |
| Tailnet (away)   | Unbound tailnet view | `100.102.3.49` (traefik node) |
| Local (at home)  | Unbound default view | `10.0.0.22` (LAN)             |

On the tailnet and at home the **service** differs by port behind that one IP
(Minecraft `:25565`; Immich and authentik both on `:443` via the normal private
entrypoint, separated by SNI); the relay's `:8443`/`:8444` backends are used only
by the VPS, never by tailnet/LAN clients.

> **Private Relay caveat.** Because all three names also have *public* records,
> Safari with iCloud Private Relay resolves them via its own DNS (ignoring
> MagicDNS/Unbound) and takes the **public** path even with Tailscale connected —
> split-tunnel Tailscale doesn't disable Private Relay. For authentik this means
> Safari hits the public path where `/if/admin` is blocked. See the authentik
> reference for the full explanation and workarounds.

### ⚠ After a full destroy/recreate

A **Rebuild** keeps the IP. A full **destroy/recreate** assigns a NEW public IP:

- Update **all** Cloudflare A records (`mc`, `photos`, `auth`, `mcp`) and the
  AAAA records (`auth`, `mcp`) to the new IPs.
- Unbound tailnet/LAN entries are unaffected (they point at NAS nodes).

---

## Verification

After any provision/rebuild, from a machine **not on the tailnet** (a friend, or
your phone on cellular with Tailscale off):

```
dig mc.mehrtens.com +short        # → VPS public IP (skip right after a new IP)
nc -zv <VPS_public_IP> 25565      # → succeeded   (tests the path by IP)
nc -zv mc.mehrtens.com 25565      # → succeeded   (tests the name too)

dig photos.mehrtens.com +short    # → VPS public IP
nc -zv photos.mehrtens.com 443    # → succeeded   (firewall + name)
curl -sI https://photos.mehrtens.com/   # → HTTP/2 200 (full passthrough chain, LE cert)

dig auth.mehrtens.com +short      # → VPS public IP
curl -sI https://auth.mehrtens.com/        # → HTTP/2 302 into the flow (LE cert, PROXY chain OK)
curl -sI https://auth.mehrtens.com/if/admin/  # → HTTP/2 403 (admin UI blocked on the public path)

curl -sv https://mcp.mehrtens.com/mcp # → connection closed, no HTTP response (not an Anthropic IP)
```

> A clean `200`/`302` on `auth.mehrtens.com/` also proves the PROXY-protocol pair
> is wired correctly: a mismatched emit/parse corrupts the TLS stream and the
> request fails at the TLS layer. Confirm the real client IP landed by checking
> authentik → Events → Logs (should show the caller's public IP, not `127.0.0.1`).

Then over the tailnet (`ssh root@vps-relay`):

```
docker compose ps                 # both containers Up
docker compose logs tailscale-relay | grep -i tun   # → tailscale0 (NOT userspace)
cat /var/log/bootstrap.log        # clean run; sshd purged (fresh boots)
```

In the Tailscale admin console: `vps-relay` (admin) and `vps-relay-data`
(relay) both present and correctly tagged; no stale duplicates (ephemeral
nodes self-prune). The `tag:vps-relay` data-plane ACL test still passes on save.

### Test matrix

| Test                  | Re-runs cloud-init? | IP      | DNS action         |
| --------------------- | ------------------- | ------- | ------------------ |
| Reboot                | No                  | Same    | None               |
| Manual `bootstrap.sh` | No                  | Same    | None               |
| Rebuild (user-data)   | Yes                 | Same    | None               |
| Delete + recreate     | Yes                 | **New** | Update `mc`/`photos`/`auth`/`mcp` records |

---

## HTTPS services (Immich) — implemented

`photos.mehrtens.com` is live via TLS passthrough. The original plan named
PhotoPrism and a public `:8443`; what shipped is Immich, and the public port is
`:443` (`:8443` is only the NAS-side backend). Recorded here as built:

1. **VPS `traefik.yaml`:** add the `websecure: ":443"` entrypoint, address only —
   **no `certResolver`/TLS** (passthrough terminates nothing).
2. **VPS `traefik/immich.yaml`:** TCP router on `websecure`, rule
   `HostSNI(\`photos.mehrtens.com\`)`, `tls.passthrough: true`, service →
   `100.102.3.49:8443`.
3. **VPS `compose.yaml`:** publish `443:443` (alongside `25565:25565`).
4. **Tailnet ACL:** `tag:vps-relay → traefik-node:25565` **and**
   `traefik-node:8443`; relay test accepts `:8443`, still denies `traefik:443` /
   `nas:443` / `router:53`.
5. **`relay-fw`:** inbound TCP `443` (the public port; `:8443` is tailnet-only,
   never a firewall rule).
6. **NAS side:** a scoped `public` entrypoint on `:8443` (Immich router only,
   carrying the upload timeouts) + `tailscale serve --bg --tcp=8443
   tcp://127.0.0.1:8443` on the `tailscale-traefik` node. See the home
   remote-access reference for the NAS-side detail.
7. **Cloudflare:** `photos` A → VPS IP, grey cloud (passthrough, VPS holds no
   cert).

## HTTPS services (authentik) — implemented

`auth.mehrtens.com` is the third SNI-routed service and the first to preserve the
real client IP end-to-end via the **PROXY protocol**. It's the IdP that backs
Immich's OIDC login, so it had to be publicly reachable for off-tailnet users.
The authentik-internal config (groups, passkey-only flows, onboarding, hardening)
lives in the **authentik public IdP reference**; the relay/plumbing half is here.
As built:

1. **VPS `traefik/authentik.yaml`:** TCP router on `websecure`, rule
   `HostSNI(\`auth.mehrtens.com\`)`, `tls.passthrough: true`, service →
   `100.102.3.49:8444`, **with `loadBalancer.proxyProtocol.version: 2`** on the
   service (this is the only difference from `immich.yaml` — it prepends a PROXY
   v2 header carrying the real client IP).
2. **Tailnet ACL:** add `traefik-node:8444` to the `tag:vps-relay` grant; relay
   test accepts `:8444`, still denies `traefik:443` / `nas:443` / `router:53`.
3. **`relay-fw`:** no change — authentik shares the existing inbound TCP `443`
   with Immich (separated by SNI). `:8444` is tailnet-only, never a firewall rule.
4. **NAS side:** a scoped `public-auth` entrypoint on `:8444` (authentik router
   only) **with `proxyProtocol.trustedIPs: [127.0.0.1/32, ::1/128]`** to parse the
   VPS-emitted header, plus the `/if/admin` deny router, plus `tailscale serve
   --bg --tcp=8444 tcp://127.0.0.1:8444` on the `tailscale-traefik` node. See the
   home remote-access reference for the NAS-side detail.
5. **Cloudflare:** `auth` A → VPS IP, grey cloud (passthrough + PROXY chain, VPS
   holds no cert).

### The PROXY-protocol chain (the one rule that matters)

To recover the real client IP through a TLS-passthrough relay, the IP is carried
in a PROXY v2 header at L4, in front of the (still-encrypted) TLS bytes:

- **VPS emits** it: `proxyProtocol.version: 2` on the dynamic TCP **service**.
  The VPS sees the genuine client (Linode firewall only filters; Cloudflare is
  grey-cloud), so this captures the true source.
- **`tailscale serve --tcp` passes it through untouched** — it's a transparent L4
  pipe. **Never** pass `--proxy-protocol` to serve here: serve would prepend its
  *own* header showing the relay's tailnet IP and corrupt the chain. Plain
  `--tcp` only.
- **NAS parses** it: `proxyProtocol.trustedIPs` on the backend entrypoint,
  trusting **loopback only** (serve connects from `127.0.0.1` inside the shared
  netns). This is safe precisely because that port is reachable only via serve.
  Do **not** widen `trustedIPs`, and do **not** enable PROXY *parsing* on the
  VPS's public `:443` (it only emits — parsing inbound there would let any client
  forge their IP).

This was validated empirically (`serve` carries an upstream PROXY header verbatim;
confirmed end-to-end by a real client IP appearing in authentik's event log).

## HTTPS services (iCloud MCP) — implemented

`mcp.mehrtens.com` is a remote MCP server for Claude's custom connector, giving
Claude read access to iCloud mail, calendar and contacts plus drafts and event
edits (nothing can be sent or deleted). Claude calls connectors **from Anthropic's
servers**, so it has to be public, but only to Anthropic's published outbound
ranges. The server and gateway half lives in the hardened fork
(`mcmehrtens/icloud-mcp`, see `HARDENED.md`); the relay half is here. As built:

1. **VPS `traefik/mcp.yaml`:** the authentik pattern (passthrough + PROXY v2 emit
   → `100.102.3.49:8445`) plus a TCP `ipAllowList` middleware on the router for
   `160.79.104.0/21` and `153.61.208.0/20`, so everyone else is dropped at L4
   before anything crosses the tailnet.
2. **Tailnet ACL:** add `traefik-node:8445` to the `tag:vps-relay` grant; relay
   test accepts `:8445`, still denies `traefik:443` / `nas:443` / `router:53`.
3. **`relay-fw`:** no change — shares inbound TCP `443` (SNI-separated).
4. **NAS side:** a scoped `public-mcp` entrypoint on `:8445` (same shape as
   `public-auth`), the same allowlist again as an HTTP middleware on the real
   client IP plus a rate limit, `tailscale serve --bg --tcp=8445
   tcp://127.0.0.1:8445`, and the `icloud-mcp` TrueNAS app (agentgateway in front
   of the iCloud server, which sits on an internal-only network).
5. **Cloudflare:** `mcp` A + AAAA → VPS, grey cloud. No Unbound entries: only
   Claude uses this name, so it resolves publicly everywhere.

If Anthropic changes its outbound ranges, the connector fails closed: update the
allowlist here **and** in the NAS `dynamic/mcp.yaml`.

**Kill switches**

| Action | Effect |
| - | - |
| On the box: `rm /var/lib/vps-relay/configs/*/traefik/mcp.yaml`. Then delete `traefik/mcp.yaml` here too, or the next config change brings it back | Public path closes immediately |
| Revoke the `claude-mcp` app-specific password at account.apple.com | iCloud access ends immediately |
| Stop the `icloud-mcp` TrueNAS app | Everything off |
| Deactivate the `icloud-mcp` application in authentik | No new tokens; existing ones expire within 5 minutes |

### Adding another SNI-routed HTTPS service

Reuse the Immich pattern (no client IP) or the authentik pattern (with client
IP): a new `HostSNI` passthrough router on the shared VPS `:443` entrypoint → a
dedicated NAS backend port, a matching plain `tailscale serve --tcp=<port>`, the
ACL grant + deny-test line, and a grey-cloud Cloudflare record. Add
`proxyProtocol.version: 2` on the VPS service **and** `proxyProtocol.trustedIPs`
on the NAS entrypoint only if you want real client IPs. The VPS `:443` entrypoint
is shared across all SNI-routed HTTPS services; only the dynamic router file and
the NAS backend port are per-service.
