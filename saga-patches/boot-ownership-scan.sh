#!/bin/sh
# SAGA_BOOT_OWNERSHIP_SCAN_PATCH — stop the boot ownership scan descending into
# coding-agent repo copies, and log how long the scan took.
#
# WHY
#   /opt/hermes/docker/stage2-hook.sh (run by /etc/cont-init.d/01-hermes-setup) runs an
#   always-on ownership check over $HERMES_HOME/{profiles,cron,installs,cache/uv,platforms/pairing,pairing}.
#   tree_has_non_hermes_owner() does a full physical `find` of every target on every boot. Under
#   profiles/<name>/ the coding agent's worktrees and clones live in cache/scratch, cache/wt-*,
#   cache/pr*, cache/worktrees, sandboxes, tmp, .scratch, release-wt, wt, work and worktrees —
#   ~1.86M of the ~2.28M scanned files, mostly node_modules. Railway boot logs measured 11m42s to
#   31m02s in this step, while Slack stayed offline until the gateway started.
#
# WHAT THIS DOES
#   1. Keeps the owner check for every path Hermes needs at boot and run time, but when the
#      target is $HERMES_HOME/profiles it prunes those copy roots by path BEFORE the owner test,
#      so it never descends into a copy or its node_modules. Pruning is by location pattern, so
#      copies created later under any new name or profile name inside those locations are
#      skipped too, and the number of files read does not grow as copies accumulate.
#   2. Logs `[stage2] Ownership check took <N>ms` after the check/repair blocks, so a restart
#      shows the effect in the boot log.
#
# WHAT IS NO LONGER CHECKED
#   Anything beneath a directory matching profiles/<profile>/<location> for the locations above
#   (including repository worktrees/clones and their node_modules). A root-owned file placed
#   there is no longer found or repaired at boot; boot and the gateway do not read those copies,
#   so a wrong owner would only break the coding agent's use of that copy (and repos can be
#   recreated), not the service's own boot/runtime state. Every other profile path (config,
#   state, skills, sessions, logs, home, lsp, cron, etc.) and every other target (cron, installs,
#   cache/uv, platforms/pairing, pairing) is still checked and repaired exactly as before.
#
# CONTRACT: idempotent (MARK), atomic (validated temp file + replace; never leaves the hook
# half-edited), fail-safe (missing anchor -> untouched + exit 0; the Dockerfile build gate greps
# the marker and fails the BUILD with a clear message on upstream drift). Applied at BUILD time,
# not via cont-init.d: scripts numbered after 01 run after 01-hermes-setup has already exec'd
# stage2-hook.sh.
set -u

TARGET="${SAGA_PATCH_STAGE2:-/opt/hermes/docker/stage2-hook.sh}"
MARK="SAGA_BOOT_OWNERSHIP_SCAN_PATCH"
PY="$(command -v python3 2>/dev/null || true)"
[ -n "$PY" ] || PY="/opt/hermes/.venv/bin/python3"

if [ ! -x "$PY" ]; then
    echo "[saga-patch] no python3 available to patch $TARGET" >&2
    exit 1
fi

if [ ! -f "$TARGET" ]; then
    echo "[saga-patch] $TARGET not found — nothing to patch"
    exit 0
fi

if grep -q "$MARK" "$TARGET" 2>/dev/null; then
    echo "[saga-patch] already patched — boot ownership check skips profile repo copies"
    exit 0
fi

"$PY" - "$TARGET" "$MARK" <<'PY' || echo "[saga-patch] WARNING: patch failed; $TARGET left untouched"
import os
import subprocess
import sys

path, mark = sys.argv[1], sys.argv[2]

FUNC_ANCHOR = r'''tree_has_non_hermes_owner() {
    target="$1"
    find "$target" \( ! -user hermes -o ! -group hermes \) -print -quit 2>/dev/null | grep -q .
}
'''

FUNC_REPLACEMENT = r'''# SAGA_BOOT_OWNERSHIP_SCAN_PATCH — do not walk coding-agent repo copies under profiles.
# Repo worktrees/clones (and their node_modules) live in the locations below by profile;
# they are not needed at boot and grow with every agent task, so prune those paths before
# the owner test. Every other path under profiles is still checked and repaired normally.
tree_has_non_hermes_owner() {
    target="$1"
    if [ "$target" = "$HERMES_HOME/profiles" ]; then
        find "$target" \
            \( -path "$target/*/cache/scratch" \
            -o -path "$target/*/cache/wt-*" \
            -o -path "$target/*/cache/pr*" \
            -o -path "$target/*/cache/worktrees" \
            -o -path "$target/*/sandboxes" \
            -o -path "$target/*/tmp" \
            -o -path "$target/*/.scratch" \
            -o -path "$target/*/release-wt" \
            -o -path "$target/*/wt" \
            -o -path "$target/*/work" \
            -o -path "$target/*/worktrees" \) -prune -o \
            \( ! -user hermes -o ! -group hermes \) -print -quit 2>/dev/null | grep -q .
        return
    fi
    find "$target" \( ! -user hermes -o ! -group hermes \) -print -quit 2>/dev/null | grep -q .
}
'''

NEEDS_ANCHOR = '''needs_chown=false
if [ "$(stat -c %u "$HERMES_HOME" 2>/dev/null)" != "$actual_hermes_uid" ]; then
'''

NEEDS_REPLACEMENT = '''_ownership_start_ns="$(date +%s%N 2>/dev/null || true)"
needs_chown=false
if [ "$(stat -c %u "$HERMES_HOME" 2>/dev/null)" != "$actual_hermes_uid" ]; then
'''

LOOP_ANCHOR = '''for sub in profiles cron installs cache/uv platforms/pairing pairing; do
    if [ -d "$HERMES_HOME/$sub" ] && tree_has_non_hermes_owner "$HERMES_HOME/$sub"; then
        chown_hermes_tree "$HERMES_HOME/$sub"
    fi
done
'''

LOOP_REPLACEMENT = LOOP_ANCHOR + '''_ownership_end_ns="$(date +%s%N 2>/dev/null || true)"
_ownership_duration_ok=0
if [ -n "$_ownership_start_ns" ] && [ -n "$_ownership_end_ns" ]; then
    _ownership_duration_ok=1
    case "$_ownership_start_ns" in *[!0-9]*) _ownership_duration_ok=0 ;; esac
    case "$_ownership_end_ns" in *[!0-9]*) _ownership_duration_ok=0 ;; esac
fi
if [ "$_ownership_duration_ok" = 1 ]; then
    _ownership_ms=$(( (_ownership_end_ns - _ownership_start_ns) / 1000000 ))
    case "$_ownership_ms" in -*) _ownership_ms=0 ;; esac
    echo "[stage2] Ownership check took ${_ownership_ms}ms"
else
    echo "[stage2] Ownership check finished (duration unavailable)"
fi
unset _ownership_start_ns _ownership_end_ns _ownership_duration_ok _ownership_ms
'''

REPLACEMENTS = [
    (FUNC_ANCHOR, FUNC_REPLACEMENT),
    (NEEDS_ANCHOR, NEEDS_REPLACEMENT),
    (LOOP_ANCHOR, LOOP_REPLACEMENT),
]

try:
    with open(path, encoding="utf-8") as fh:
        src = fh.read()
except OSError as exc:
    print("[saga-patch] cannot read %s: %s" % (path, exc))
    sys.exit(0)

for anchor, _ in REPLACEMENTS:
    count = src.count(anchor)
    if count != 1:
        print(
            "[saga-patch] anchor %r found %d times in %s (need exactly 1 — upstream changed?) "
            "— skipping" % (anchor.strip().splitlines()[0][:70], count, path)
        )
        sys.exit(0)

patched = src
for anchor, replacement in REPLACEMENTS:
    patched = patched.replace(anchor, replacement, 1)

for required in (
    mark,
    "Ownership check took",
    'cache/scratch"',
    'cache/wt-*"',
    'sandboxes"',
):
    if required not in patched:
        print("[saga-patch] post-edit check failed (%r missing) — skipping" % required[:60])
        sys.exit(0)

tmp = path + ".saga-patch.tmp"
try:
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(patched)
    result = subprocess.run(["/bin/sh", "-n", tmp], capture_output=True, text=True)
    if result.returncode != 0:
        print("[saga-patch] patched copy failed sh -n — skipping\n%s" % result.stderr.strip())
        os.unlink(tmp)
        sys.exit(0)
except Exception as exc:
    print("[saga-patch] could not stage patched copy (%s) — skipping" % exc)
    try:
        os.unlink(tmp)
    except OSError:
        pass
    sys.exit(0)

try:
    mode = os.stat(path).st_mode & 0o7777
    os.replace(tmp, path)
    os.chmod(path, mode)
except OSError as exc:
    print("[saga-patch] could not replace %s: %s — skipping" % (path, exc))
    try:
        os.unlink(tmp)
    except OSError:
        pass
    sys.exit(0)

final = subprocess.run(["/bin/sh", "-n", path], capture_output=True, text=True)
if final.returncode != 0:
    print("[saga-patch] live file failed sh -n after replace — restoring original\n%s"
          % final.stderr.strip())
    try:
        restore_tmp = path + ".saga-restore.tmp"
        with open(restore_tmp, "w", encoding="utf-8") as fh:
            fh.write(src)
        os.chmod(restore_tmp, os.stat(path).st_mode & 0o7777)
        os.replace(restore_tmp, path)
    except OSError as exc:
        print("[saga-patch] RESTORE FAILED (%s) — restore %s by hand" % (exc, path))
    sys.exit(0)

print("[saga-patch] patched %s — ownership check skips profile repo copies and logs its duration" % path)
PY

exit 0
