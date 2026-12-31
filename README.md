# Hermes Agent Railway Template

Deploy [Hermes Agent](https://github.com/NousResearch/hermes-agent) on Railway using the official Nous Research image, dashboard, and s6 process supervision. A minimal compatibility entrypoint maps variables from existing template deployments before handing control to the upstream `/init` process.

[![Deploy on Railway](https://railway.com/button.svg)](https://railway.com/deploy/hermes-agent)

## Railway configuration

The Dockerfile is pinned to this official image:

```text
nousresearch/hermes-agent:v1.1.2-desktop@sha256:816a320281dc6b8f3e6dd40146db6497942006a10f0d7d1495e87f215c3da806
```

`v1.1.2-desktop` (digest-pinned) is Hermes Agent v1.1.2 — published 2026-12-28, rolling up the v1.1.0 marquee release plus the v1.1.1 / v1.1.2 patch windows (~2,700 PRs since v1.0.8; curated notes for this window ship with v1.2.0) — in its `HERMES_BOT_DESKTOP=1` variant: identical Hermes code, plus the Bot Desktop display stack (tigervnc-standalone-server, Xfce components, dbus-x11, xauth, chromium; ~233 MB) that the Bot Screen needs against a headless Railway host (DEVS-1068). Changes that matter to this deployment: v1.1.0+ is required for CommandCode's Dec-23 request-header change (#173004), and CommandCode is the provider our default model runs on; Slack enforces inbound file limits while streaming and names the skipped file in the attachment notice, and masks refresh/client/session-cookie tokens like bot tokens; Telegram keeps split code fences and emphasis intact in long replies; MCP discovery no longer blocks platform starts and is bounded per profile (an agent waits only for its own servers) — material at four profiles and ~13 MCP servers — an opaque tools/call failure now names the recorded HTTP rejection with Bearer redacted, oauth authorize never saves `auth: oauth` without a token, a plain-HTTP 401 parks as needs_auth, and a write whose reply was lost says it may already have run; cron gains proactive job suggestions (`cron.proactive`, default ON) with approval cards, batched cards and capability tiers, a suggestion never holds the turn that made it, script jobs always ask, and a multi-profile host no longer reports an external scheduler; skills gain skill-catalog providers, memory writes are budgeted the way they reload (exact-budget consolidation plus an overflow path for oversized entries), a resent delegate_task returns its original receipt and subagent results carry the checks they ran. The single-gateway topology is unchanged: named-profile s6 slots are registered down and the root slot shows their intent and multiplexes them (`gateway.multiplex_profiles: true` on our root config). `_config_version` 60 → 61 (rewrites a saved `voice.gpt_live.model` default only — our config has no `gpt_live` key), migrated on boot by `docker/stage2-hook.sh`. Defaults that changed and are NOT auto-applied: `cron.proactive` ON; terminal commands no longer inherit Hermes/plugin/MCP-header secrets (`terminal.env_passthrough`); `hermes dashboard` opens through a one-use link (`dashboard.public_url` behind a host-rewriting proxy); plugins auto-update daily; goals run to 250 turns; voice notes no longer use a paid STT API unless `stt.provider` is set. The explicit tag is pinned so a `stable`/`latest` re-point cannot move this service silently; the digest is the linux/amd64 manifest entry. The compatibility entrypoint delegates to this release's upstream entrypoint dispatcher so both normal PID-1 startup and Railway runtimes with an init wrapper are supported.
Note for upgrades: the Slack thread-status anchor `_AGENT_SESSIONS_SUPPORTED` is still present at v1.1.2 and the status path is unchanged, so `saga-patches/slack-legacy-status.sh` remains required (verified: the patch applies to the v1.1.2 adapter). The boot reconciler still registers every named-profile slot DOWN by design (`reconcile_profile_gateways` present) and the root slot multiplexes them, which is the topology `saga-patches/code-review-gateway.sh` already enforces through its multiplex branch — keep the patch and its COPY line. `saga-patches/deadline-abandoned-worker.sh` anchors were re-verified against v1.1.2's `agent/deadline.py` (all seven anchors still appear exactly once; patch applies cleanly, compiles) and the Dockerfile build-time gate still enforces it. `saga-patches/boot-ownership-scan.sh` patches the v1.1.2 `docker/stage2-hook.sh` at image build time (three anchors: the owner-check function, the `needs_chown` start, and the always-on loop); its build-time gate canary-checks a copy and fails the build on drift before touching the hook.

Use these service settings:

| Setting | Value |
|---|---|
| Start command | `/usr/local/bin/hermes-railway-entrypoint gateway run` |
| Volume mount | `/data` |
| Public port | `8080` |
| Health-check path | `/api/status` |
| Health-check timeout | `3600` s (`.railway/railway.ts`) |
| Restart policy | `Never` (`.railway/railway.ts`) |
| Replicas | `1` |

These settings are declared in [`.railway/railway.ts`](.railway/railway.ts), which replaces `railway.toml` (Railway Config as Code is only read until the 2027-01-01 cutoff, and a service cannot be managed by both files). Railway does not read `.railway/` during deploys, so a change there takes effect only when someone runs the Railway CLI from a checkout with the SDK installed (`npm ci`): `railway config plan` previews the change (expect no resource deletes and no change to the volume, variables, source, region, replicas or resource limits) and `railway config apply` saves the settings and redeploys the service with the newest commit on the connected branch. `restartPolicyType: "NEVER"` means a crashed or unresponsive container is not restarted automatically; `healthcheckTimeout: 3600` covers the observed ~31 minute worst-case boot because `NEVER` does not retry a failed deploy.

Railway continues building this GitHub repository so existing template consumers receive update notifications. The compatibility entrypoint only translates legacy environment variables, then executes the official image's `/init`; s6-overlay still supervises the Hermes gateway and dashboard.

### Variables

```dotenv
PORT=8080
ADMIN_USERNAME=admin
ADMIN_PASSWORD=<generated-password>
```

The compatibility entrypoint maps the existing `ADMIN_USERNAME` and sealed `ADMIN_PASSWORD` values to the official dashboard variables before starting `/init`. Existing deployments therefore keep the same login without adding, copying, revealing, or re-entering credentials. It does not modify `config.yaml`. If `ADMIN_PASSWORD` is absent, it generates and logs a password as the previous template did.

For zero-interaction migration, a stable 32-byte dashboard session-signing secret is derived from `ADMIN_PASSWORD`. Derivation supports legacy passwords shorter than Hermes's 16-byte minimum signing-key length while preserving the existing login. After migration, operators may add `HERMES_DASHBOARD_BASIC_AUTH_SECRET` as an independent sealed value containing at least 32 random bytes. Rotating only this secret logs dashboard users out; it does not change the dashboard password or Hermes data. Neither the password nor the derived secret is written to `config.yaml`.

The Dockerfile supplies the remaining official variables:

```dotenv
HERMES_HOME=/data/.hermes
HERMES_WRITE_SAFE_ROOT=/data/.hermes
HERMES_LAZY_INSTALL_TARGET=/data/.hermes/lazy-packages
HERMES_DASHBOARD=1
HERMES_DASHBOARD_HOST=0.0.0.0
HERMES_GATEWAY_BOOTSTRAP_STATE=running
```

The entrypoint maps `PORT` to `HERMES_DASHBOARD_PORT` at runtime.

Provider credentials, messaging channels, models, skills, profiles, and gateway state are managed through the official dashboard and persisted under `/data/.hermes`.

## Local patches

`saga-patches/` holds operator patches applied on top of the pinned upstream image. Runtime hooks are copied into `/etc/cont-init.d/`, so they run as root on every container start, before any supervised service. Each one is idempotent, must exit 0 unconditionally (a non-zero cont-init script aborts the container), and verifies its own edit before touching the installed tree. The exception is `boot-ownership-scan.sh`: it patches `docker/stage2-hook.sh`, which `/etc/cont-init.d/01-hermes-setup` execs — later cont-init scripts run too late to affect it — so the Dockerfile applies it at image **build** time, with a build-time gate that fails the build with a clear message (and leaves the hook untouched) if upstream's anchors drift.

| Patch | Purpose | Delete when |
|---|---|---|
| `slack-legacy-status.sh` | Forces the Slack adapter onto the legacy `assistant.threads.setStatus` / `setTitle` methods. Hermes v0.21.3 ships slack-sdk ≥ 3.44 and prefers `agents.sessions.setStatus`, but that endpoint only accepts the enum `active\|processing\|suspended\|closed`; Hermes sends free-form phrases ("is thinking..."), Slack answers `invalid_arguments`, the adapter swallows it, and the Slack thread indicator disappears. | Upstream stops sending free-form text to `agents.sessions.setStatus`, or Slack retires the legacy assistant API. |
| `code-review-gateway.sh` | Restores the named-profile gateway slots at boot. Hermes v0.21.4's `container_boot.reconcile_profile_gateways` registers every named slot DOWN (multiplex-only convergence) while the root gateway refuses to multiplex inside an s6 container (`gateway_migrate._host_supports_migration`), so nothing serves the secondary profile and its bot goes dark on every container restart. Also strips the `--replace` flag the rendered run script carries, which the host-singleton guard refuses (respawn storm). Under multiplex `(gateway.multiplex_profiles: true` on this host's root config) the hook only keeps the slots parked down and injects the profile `home/bin` onto the root slot's `PATH`. | Upstream's boot reconciler starts named slots again — i.e. `/data/.hermes/logs/container-boot.log` shows `action=started` for the profile on a fresh boot — or the root slot's rendered run script stops needing the profile `PATH` injection. |
| `deadline-abandoned-worker.sh` | Bounds and makes observable the abandoned-worker leak in `agent/deadline.py`. `run_bounded_sync` starts a daemon worker per call and, on timeout, logs `worker abandoned` and returns — leaking that thread forever (its own docstring says so), and the leaked worker keeps any lock it held. Measured 2026-12-04: **14** abandoned workers across all log rotations, all `terminal.wait:LocalEnvironment`, and **23** `state.db … writer mutex unavailable` warnings naming one of them as the holder — so a leak blocks unrelated sessions. It also churns threads (~7,900 `Thread-N` creations over 8.4h against 140–170 live) and the container's `pids.max=1000` cgroup hit its cap **1,589** times, but **this leak is not claimed to be that cause**: 14 threads is 1.4% of the cap, and the real producer is unidentified. The hook adds a module-level registry that reaps finished workers with `join(timeout=0)` on the next acquisition, warns at ≥8 live workers naming each label and age (rate-limited to one line per 60s), and escalates at ERROR when a worker *or task* outlives its deadline by `max(300s, 10×timeout)` — for both the sync and async flavours. It does not kill threads (impossible in CPython) and changes no timeout, caller deadline or config value: a timed-out terminal command still returns `timed_out=True`. Reporting is sample-driven, so a wedged worker is named on the next call through the layer, not at the instant it wedges. | Upstream stops abandoning the worker — i.e. `agent/deadline.py` ships its own abandoned-worker registry or a bounded worker. The Dockerfile also runs this patch against the pinned image's `deadline.py` at **build** time, so an upstream refactor that moves its anchors fails the build instead of silently disabling the mitigation. |
| `boot-ownership-scan.sh` | Stops the boot-time ownership check in `docker/stage2-hook.sh` from descending into the coding agent's repo copies and their `node_modules` sitting **directly** under `profiles/<name>/` (`cache/scratch`, `cache/wt-*`, `cache/pr[0-9]*`, `cache/worktrees`, `sandboxes`, `tmp`, `.scratch`, `release-wt`, `wt`, `work`, `worktrees`), including copies created later under new names inside those locations, and logs `[stage2] Ownership check took <N>ms` on every boot. Those copies are ~1.86M of the ~2.28M files the scan read on 2026-12-30, and boot spent 11m42s–31m02s in `stage2-hook.sh` while Slack stayed offline. The skip patterns are exact direct paths (glob metacharacters in `HERMES_HOME` escaped), so nested folders with the same names (under `home`, `state`, `artifacts`) and non-copy cache entries (`cache/pruned`, `cache/prompt_cache_routes.json`) are still checked, as is every other profile path (config, state, skills, sessions, logs, home, lsp, cron, memory, etc.) and `cron`, `installs`, `cache/uv`, `platforms/pairing`, `pairing`. Each skipped copy folder **itself** is still owner-checked before its contents are pruned. A wrong owner on any checked path still triggers the existing `chown -R hermes:hermes "$HERMES_HOME/profiles"` repair, which walks everything including the pruned copies; a root-owned file *inside* a pruned copy is no longer found or repaired at boot (boot/gateway do not read those copies, so only the agent's use of that copy would break). The timing line measures only the ownership check/repair blocks (from before `needs_chown` to after the always-on loop), not config migration, dependency refresh, plugin preflight, skills sync, profile reconcile, gateway start or image build. Applied at **build** time, not cont-init, with a canary copy + marker + `sh -n` + executable-bit gate so upstream anchor drift (or a failed mode-preserving install) fails the build and never leaves the hook half-edited, non-executable or unpatched. | Upstream stops walking repo copies under `profiles` in its own ownership scan (or the copies no longer live under `$HERMES_HOME/profiles`); verify the boot log's `Ownership check took` line no longer scales with copies before deleting the COPY/RUN lines. |

## Upgrading Hermes

Update the pinned release and digest in `Dockerfile` deliberately after reviewing the upstream [release notes](https://github.com/NousResearch/hermes-agent/releases) and validating the new image. Do not use `latest`. Because the template remains GitHub-backed, merging an upgrade to the default branch notifies existing template consumers.

See the official [Hermes Docker documentation](https://hermes-agent.nousresearch.com/docs/user-guide/docker) for image behavior and configuration details.
