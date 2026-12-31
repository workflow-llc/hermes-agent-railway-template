# `v1.1.2-desktop` is digest-pinned to the Hermes Agent v1.1.2 stable build (published
# 2026-12-28) with the `HERMES_BOT_DESKTOP=1` image variant. v1.1.2 rolls up the v1.1.0
# marquee release plus the v1.1.1 / v1.1.2 patch windows (~2,700 PRs since v1.0.8; curated
# notes for this window ship with v1.2.0).
# Changes that MATTER to this deployment:
#   - CommandCode: the Dec-23 request-header change needs v1.1.0+ (#173004) — this is the
#     provider our default model runs on.
#   - Slack: inbound file limits enforced while streaming and a skipped file is named in the
#     attachment notice; refresh/client/session-cookie tokens masked like bot tokens. The
#     assistant thread-status path is UNCHANGED — the `_AGENT_SESSIONS_SUPPORTED` anchor is
#     present at v1.1.2, so saga-patches/slack-legacy-status.sh is still required.
#   - Telegram: split code fences and emphasis survive long-reply chunking.
#   - MCP: platforms start without waiting for MCP discovery and per-profile discovery is
#     bounded (an agent waits only for its own profile's servers) — matters with 4 profiles
#     and ~13 MCP servers; an opaque tools/call failure now names the recorded HTTP rejection
#     (Bearer redacted); oauth authorize never saves `auth: oauth` without a token and a
#     plain-HTTP 401 parks as needs_auth; a write whose reply was lost says it may have run.
#   - cron: proactive job suggestions (`cron.proactive`, default ON) with approval cards,
#     batched cards and capability tiers; a suggestion never holds the turn that made it;
#     script jobs always ask; a multi-profile host no longer reports an external scheduler.
#   - skills/memory/subagents: skill-catalog provider support; memory writes are budgeted the
#     way they reload (exact-budget consolidation, an overflow path for oversized entries);
#     a resent delegate_task returns its original receipt and subagent results carry the
#     checks they ran.
#   - `_config_version` 60 -> 61 (rewrites a saved voice.gpt_live.model default only; our
#     config has no gpt_live key). docker/stage2-hook.sh runs it on boot.
#   - Defaults that changed, none auto-applied: cron.proactive now ON (set false to keep chats
#     quiet); terminal commands no longer inherit Hermes/plugin/MCP-header secrets
#     (terminal.env_passthrough); `hermes dashboard` opens through a one-use link (set
#     dashboard.public_url behind Railway's host-rewriting proxy); plugins auto-update daily;
#     goals run up to 250 turns; voice notes no longer use a paid STT API unless stt.provider
#     is set; lsp.enabled is reset off (we have no lsp section).
#   - Multiplex topology unchanged (gateway.multiplex_profiles: true, named slots stay down —
#     reconcile_profile_gateways / _host_supports_migration / the rendered `--replace` are all
#     still present at v1.1.2, so saga-patches/code-review-gateway.sh multiplex branch is still
#     required). saga-patches/deadline-abandoned-worker.sh: all seven agent/deadline.py anchors
#     still appear exactly once at v1.1.2, so the patch applies; the build-time gate below
#     enforces it on this image.
# Same Hermes code as `v1.1.2`, plus the Bot Desktop display stack that variant installs:
# tigervnc-standalone-server, the Xfce components (panel/wm/desktop/settings/terminal),
# dbus-x11, x11-utils/xkb, xauth and chromium (~233 MB). DEVS-1068 needs it because the
# plain image ships no Xvnc, so `tools/bot_desktop/runtime.status()` reports the stack
# missing and nothing can start. We pin the explicit version tag so a `stable` re-point
# cannot move this service silently. amd64 manifest digest, verified via Docker Hub.
FROM nousresearch/hermes-agent:v1.1.2-desktop@sha256:816a320281dc6b8f3e6dd40146db6497942006a10f0d7d1495e87f215c3da806

COPY --chmod=0755 docker-entrypoint.sh /usr/local/bin/hermes-railway-entrypoint

# Bot Screen viewer page (DEVS-1068): a plain-browser noVNC client served by the dashboard at
# /api/plugins/bot-viewer/page. Installed as a bundled dashboard plugin — the image's own
# plugins/ dir is on the same discovery path as kanban/achievements, so no volume surgery and
# no root-owned /data/.hermes/plugins. Static only: the page drives the gateway's existing
# display.observe / display.lease.* RPCs and the /api/display/ws bridge. See bot-viewer/README.md.
COPY bot-viewer /opt/hermes/plugins/bot-viewer

# Operator patch hook: s6 cont-init.d runs as root before any supervised service
# starts. See saga-patches/slack-legacy-status.sh for what it does and why it can
# be deleted (restores the Slack assistant thread-status indicator that Hermes
# v0.21.3 drops by sending free-form text to agents.sessions.setStatus, which
# only accepts active|processing|suspended|closed).
COPY --chmod=0755 saga-patches/slack-legacy-status.sh /etc/cont-init.d/020-slack-legacy-status.sh

# Operator patch hook: restores the named-profile gateway slots that Hermes
# v0.21.4's boot reconciler registers DOWN (while the root gateway refuses to
# multiplex inside an s6 container), so the secondary profile's bot survives a
# container restart. Also strips the `--replace` flag from the rendered s6 run
# script, which the host-singleton guard refuses. See saga-patches/code-review-gateway.sh.
COPY --chmod=0755 saga-patches/code-review-gateway.sh /etc/cont-init.d/021-code-review-gateway.sh

# Operator patch hook: registers and bounds the workers `agent.deadline.run_bounded_sync` /
# `run_bounded_async` abandon on timeout. Each abandoned worker leaks a daemon thread forever and
# keeps whatever locks it was holding — measured: 14 abandoned `terminal.wait:LocalEnvironment`
# workers and 23 `state.db ... writer mutex unavailable` warnings naming one as the holder, so a
# leak blocks unrelated sessions. The hook adds a module-level registry that reaps finished
# workers on the next acquisition, warns once the live set crosses 8 (naming each label + age) and
# escalates a genuinely wedged worker or task at ERROR, for both the sync and async flavours.
# It changes no timeout or caller contract. It is NOT claimed to be the cause of the container's
# pids.max=1000 exhaustion (14 threads is 1.4% of the cap); it makes the leak observable so the
# real producer can be identified. See saga-patches/deadline-abandoned-worker.sh.
COPY --chmod=0755 saga-patches/deadline-abandoned-worker.sh /etc/cont-init.d/022-deadline-abandoned-worker.sh

# Build-time gate for the patch above. The runtime hook must fail-safe to a no-op when an
# upstream refactor moves its anchors, but for a digest-pinned image that drift should fail the
# BUILD, not surface months later as a silently unpatched leak. Run the same script against the
# pinned image's own file and require that it actually applied, then compile the result.
RUN set -eu; \
    py="$(command -v python3 || true)"; \
    [ -n "$py" ] || py=/opt/hermes/.venv/bin/python3; \
    [ -x "$py" ] || { echo "deadline patch gate: no python3 to verify with" >&2; exit 1; }; \
    cp /opt/hermes/agent/deadline.py /tmp/deadline-check.py; \
    SAGA_PATCH_DEADLINE=/tmp/deadline-check.py sh /etc/cont-init.d/022-deadline-abandoned-worker.sh; \
    grep -q SAGA_DEADLINE_ABANDONED_WORKER_PATCH /tmp/deadline-check.py || { \
        echo "deadline patch: anchors missing against the pinned image — update saga-patches/deadline-abandoned-worker.sh" >&2; \
        exit 1; }; \
    "$py" -m py_compile /tmp/deadline-check.py; \
    "$py" -c 'import ast,sys;t=ast.parse(open("/tmp/deadline-check.py").read());f=[n for n in t.body if getattr(n,"name","")=="run_bounded_sync"];sys.exit(2 if not f else (0 if [a.arg for a in f[0].args.args]==["fn","timeout"] and [a.arg for a in f[0].args.kwonlyargs]==["label","on_timeout","backend"] else 1))' || { \
        echo "deadline patch: run_bounded_sync missing or its signature changed against the pinned image — review the patch" >&2; \
        exit 1; }; \
    rm -f /tmp/deadline-check.py /tmp/deadline-check.py.orig /tmp/deadline-check.py.saga-patch.tmp

# Operator patch applied at BUILD time (not a cont-init hook): the boot ownership scan in
# docker/stage2-hook.sh walks every file under $HERMES_HOME/profiles on every boot. The coding
# agent's repo copies and their node_modules live directly under profiles/<name>
# (cache/scratch, cache/wt-*, cache/pr[0-9]*, cache/worktrees, sandboxes, tmp, .scratch,
# release-wt, wt, work, worktrees) and grew to ~1.86M of ~2.28M scanned files, costing 11-31
# minutes of boot while Slack was offline. The patch prunes only those direct copy locations
# (exact paths, including future copies under new names inside them) but still owner-checks
# each copy folder itself, and logs how long the ownership check/repair blocks took. Nested
# folders with the same names (e.g. under home, state or artifacts) and non-copy cache entries
# (e.g. cache/pruned, cache/prompt_cache_routes.json) are still checked, as is every other
# profile path and the other roots. Any mismatch on a checked path still runs the existing
# `chown -R` over profiles, including the pruned copies. The timing line measures only the
# ownership check/repair blocks, not other stage2 or boot work. A cont-init hook numbered
# after 01 would run too late (01 executes stage2-hook.sh), so this is applied in the image
# build rather than copied to /etc/cont-init.d.
# See saga-patches/boot-ownership-scan.sh.
COPY --chmod=0755 saga-patches/boot-ownership-scan.sh /opt/hermes/saga-patches/boot-ownership-scan.sh

# Build-time gate: canary-run the same patch against a copy of the pinned image's hook and
# require the marker + timing line + syntax + executable bit before applying it to the real
# hook (and verify the real hook too). The patch script stages the patched copy with the
# original hook's mode and owner and only then replaces it, so the hook is never in place with a
# different mode or owner; if staging the mode/owner fails it leaves the hook untouched and this
# gate fails the build because the marker is missing. An upstream refactor that moves the anchors
# leaves both files untouched but also fails the build with the clear message below; the hook is
# never left half-edited, non-executable or unpatched. Re-running the patch is harmless (marker
# short-circuit).
RUN set -eu; \
    cp /opt/hermes/docker/stage2-hook.sh /tmp/stage2-ownership-check.sh; \
    SAGA_PATCH_STAGE2=/tmp/stage2-ownership-check.sh sh /opt/hermes/saga-patches/boot-ownership-scan.sh; \
    grep -q SAGA_BOOT_OWNERSHIP_SCAN_PATCH /tmp/stage2-ownership-check.sh || { \
        echo "boot-ownership-scan patch: anchors missing against the pinned image — update saga-patches/boot-ownership-scan.sh" >&2; \
        exit 1; }; \
    grep -q 'Ownership check took' /tmp/stage2-ownership-check.sh || { \
        echo "boot-ownership-scan patch: timing line missing after patch — update saga-patches/boot-ownership-scan.sh" >&2; \
        exit 1; }; \
    /bin/sh -n /tmp/stage2-ownership-check.sh; \
    test -x /tmp/stage2-ownership-check.sh || { \
        echo "boot-ownership-scan patch: canary hook is not executable after patch — update saga-patches/boot-ownership-scan.sh" >&2; \
        exit 1; }; \
    SAGA_PATCH_STAGE2=/opt/hermes/docker/stage2-hook.sh sh /opt/hermes/saga-patches/boot-ownership-scan.sh; \
    grep -q SAGA_BOOT_OWNERSHIP_SCAN_PATCH /opt/hermes/docker/stage2-hook.sh || { \
        echo "boot-ownership-scan patch: patch did not apply to /opt/hermes/docker/stage2-hook.sh" >&2; \
        exit 1; }; \
    /bin/sh -n /opt/hermes/docker/stage2-hook.sh; \
    test -x /opt/hermes/docker/stage2-hook.sh || { \
        echo "boot-ownership-scan patch: /opt/hermes/docker/stage2-hook.sh is not executable after patch" >&2; \
        exit 1; }; \
    rm -f /tmp/stage2-ownership-check.sh /tmp/stage2-ownership-check.sh.saga-patch.tmp

ENV HERMES_HOME=/data/.hermes \
    HERMES_WRITE_SAFE_ROOT=/data/.hermes \
    HERMES_LAZY_INSTALL_TARGET=/data/.hermes/lazy-packages \
    HERMES_DASHBOARD=1 \
    HERMES_DASHBOARD_HOST=0.0.0.0 \
    HERMES_GATEWAY_BOOTSTRAP_STATE=running

ENTRYPOINT ["/usr/local/bin/hermes-railway-entrypoint"]
CMD ["gateway", "run"]
