# `v1.0.0-desktop` is digest-pinned to the Hermes Agent v1.0.0 stable build ("The Olympus
# Release", published 2026-12-08) with the `HERMES_BOT_DESKTOP=1` image variant. v1.0.0 rolls
# up everything since v0.23.0: ~22,110 commits / ~5,345 merged PRs / ~3,340 closed issues,
# including the v0.23.1-v0.23.6 patch tags (so also the v0.23.6 gateway routing-index fix:
# batched json_each upserts in persistence/sqlite/gateway/_routes.py, #156978/#159886).
# Changes that MATTER to this deployment:
#   - gateway: a channel can be enabled without restarting the gateway, and a restart waits
#     for in-flight work instead of killing it (#160180, #165535, #155532).
#   - Slack: forwards and pasted message links now reach the agent (#150477); the thread
#     status path is UNCHANGED, so saga-patches/slack-legacy-status.sh is still required.
#   - webhook: the body-only `X-Webhook-Signature` header is now REJECTED with 401; generic
#     senders must use X-Webhook-Signature-V2 + X-Webhook-Timestamp. GitHub
#     (X-Hub-Signature-256) and Linear headers are untouched - our PR-review route uses GitHub.
#   - approvals: an unattended turn (cron, webhook, Kanban wake, api_server) may not merge,
#     release, `gh api` write or push to main/master unless the matching key is in
#     `command_allowlist` (#163453/#163433). Feature-branch pushes stay allowed.
#   - subagents have NO step cap by default; `delegation.max_iterations` restores one.
#   - `prompt_caching.cache_ttl: auto` is on by default (keeps a cache warm only while cheaper
#     than re-sending, compacts idle chats before the cache expires).
#   - `_config_version` 56 -> 57 (the 56->57 step only unsets a stale `delegation.max_iterations:
#     250`, which we never set). docker/stage2-hook.sh runs the migration on boot.
# Same Hermes code as `v1.0.0`, plus the Bot Desktop display stack that variant installs:
# tigervnc-standalone-server, the Xfce components (panel/wm/desktop/settings/terminal),
# dbus-x11, x11-utils/xkb, xauth and chromium (~233 MB). DEVS-1068 needs it because the
# plain image ships no Xvnc, so `tools/bot_desktop/runtime.status()` reports the stack
# missing and nothing can start. We pin the explicit version tag so a `stable` re-point
# cannot move this service silently. amd64 manifest digest, verified via Docker Hub.
FROM nousresearch/hermes-agent:v1.0.0-desktop@sha256:70a3ffb7fa2604eaa332283b974e4dc5caace3a55a25556cd5f50d6bd897299b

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

ENV HERMES_HOME=/data/.hermes \
    HERMES_WRITE_SAFE_ROOT=/data/.hermes \
    HERMES_LAZY_INSTALL_TARGET=/data/.hermes/lazy-packages \
    HERMES_DASHBOARD=1 \
    HERMES_DASHBOARD_HOST=0.0.0.0 \
    HERMES_GATEWAY_BOOTSTRAP_STATE=running

ENTRYPOINT ["/usr/local/bin/hermes-railway-entrypoint"]
CMD ["gateway", "run"]
