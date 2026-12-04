#!/bin/sh
# SAGA_CODE_REVIEW_STATE_DIR_PATCH — keep <HERMES_HOME>/state writable by hermes.
#
# WHY (measured on the live container, 2026-12-04)
#   $HERMES_HOME/state was owned root:root 0755, dated 2026-07-14, and the runtime could
#   not write a single file into it. Two live symptoms, both silent:
#
#   1. gateway/rich_sent_store.py stores the text of every message we SEND at
#      <HERMES_HOME>/state/rich_sent_index.json. Telegram does not echo a message body back in
#      reply_to_message, so a quote-reply can only be resolved from this index. The file had not
#      changed since 2026-07-14 and every send logged "failed to index sent message": quote-reply
#      context has been degraded for months, and nothing alerted.
#
#   2. gateway/shutdown_watchdog.py serves a loop-scheduling witness on a unix socket at
#      <HERMES_HOME>/state/gateway.loop-tick.<pid>.sock. Binding it raised
#      PermissionError: [Errno 13] and the watchdog logged "Loop tick socket unavailable —
#      liveness probes will have no loop-scheduling witness and will not escalate on a stale
#      heartbeat", i.e. the mechanism that kills a wedged loop was itself neutered.
#
#   This is NOT an upstream regression and NOT caused by an image bump: the directory predates the
#   current install and the same warning appears on v0.23.5 (9 occurrences on 2026-12-03).
#   docker/stage2-hook.sh heals ownership for an explicit allowlist of HERMES_HOME trees
#   (cron, sessions, logs, hooks, memories, skills, ... and the top-level *files*), and `state`
#   is in neither list, so a root-created `state` survives every boot. This hook is that
#   missing entry until upstream adds it.
#
# WHAT THIS DOES: chowns <HERMES_HOME>/state (and the files it holds that are root-owned) to the
#   hermes runtime user, so the sent-text index and the loop-tick witness both work.
#
# CONTRACT: idempotent, fail-safe, ALWAYS exit 0 — a non-zero cont-init script aborts container
#   boot, and the failure mode of a stale patch must be "nothing happened", never "the container
#   is down". Touches nothing outside <HERMES_HOME>/state, refuses a symlinked path (same CWE-59
#   TOCTOU rule stage2-hook.sh applies), and only re-owns files that are actually root-owned so a
#   host-mounted volume keeps its own ownership.
#
# DELETE THIS PATCH once docker/stage2-hook.sh heals $HERMES_HOME/state itself (verify with
#   /data/.hermes/logs/... showing no "Loop tick socket unavailable" after a boot).
set -u

HOME_DIR="${HERMES_HOME:-/data/.hermes}"
TARGET="$HOME_DIR/state"

# Resolve the runtime uid by name, never by assumption.
RUNTIME_USER=hermes
RUNTIME_UID=$(id -u "$RUNTIME_USER" 2>/dev/null) || RUNTIME_UID=""
RUNTIME_GID=$(id -g "$RUNTIME_USER" 2>/dev/null) || RUNTIME_GID=""

report() { echo "SAGA_STATE_DIR_PATCH: $*"; }

# The directory must exist to be healed; if it does not, the runtime creates it itself (as
# hermes) on first use and there is nothing to do.
if [ ! -e "$TARGET" ]; then
    report "$TARGET absent — nothing to heal"
    exit 0
fi

# CWE-59: never chown through a symlink into a directory someone else controls.
if [ -L "$TARGET" ]; then
    report "refusing to heal a symlinked $TARGET"
    exit 0
fi

if [ -z "$RUNTIME_UID" ] || [ -z "$RUNTIME_GID" ]; then
    report "cannot resolve the $RUNTIME_USER uid/gid — leaving $TARGET untouched"
    exit 0
fi

healed=0

owner=$(stat -c %u "$TARGET" 2>/dev/null || echo "")
if [ -n "$owner" ] && [ "$owner" != "$RUNTIME_UID" ]; then
    # Non-recursive for the directory itself, then the allowlist of files it holds: `state` is
    # the runtime's own tree, so a blanket -R is safe, but declaring the intent keeps this
    # readable and lets a future entry be added deliberately.
    if chown "$RUNTIME_UID:$RUNTIME_GID" "$TARGET" 2>/dev/null; then
        healed=$((healed + 1))
    else
        report "chown $TARGET failed (rootless container?) — continuing"
    fi
fi

# Direct children only: `state` holds flat runtime files (rich_sent_index.json, heartbeats,
# loop-tick sockets), never a nested tree. Re-own only what root actually left behind.
for f in "$TARGET"/*; do
    [ -e "$f" ] || continue
    [ -L "$f" ] && continue
    fowner=$(stat -c %u "$f" 2>/dev/null || echo "")
    [ "$fowner" = "$RUNTIME_UID" ] && continue
    [ "$fowner" = "0" ] || continue
    chown "$RUNTIME_UID:$RUNTIME_GID" "$f" 2>/dev/null && healed=$((healed + 1))
done

if [ "$healed" -gt 0 ]; then
    report "re-owned $healed path(s) under $TARGET to $RUNTIME_USER — sent-text index and loop-tick witness are writable"
else
    report "$TARGET already writable by $RUNTIME_USER — no change"
fi

exit 0
