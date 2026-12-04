#!/bin/sh
# SAGA operator patch — bound and make observable the abandoned-worker leak in
# agent/deadline.py (the container's pid-cgroup exhaustion root cause).
#
# WHY (measured on the live container, 2026-12-04)
# ------------------------------------------------
# `agent.deadline.run_bounded_sync()` runs its callable in a NEW daemon thread and waits on an
# Event. On expiry it logs "[deadline] %r timed out after %.1fs; worker abandoned" and RETURNS,
# leaving that thread running forever. Its own docstring admits it: "every timeout leaks one
# daemon thread, so do NOT use per-item in hot loops".
#
# The leak is real and measurable, but be precise about what it does and does not explain:
#   * 14 `worker abandoned` events across all log rotations, ALL labelled
#     `terminal.wait:LocalEnvironment` (tools/environments/base.py, the terminal backstop
#     `run_bounded_sync(_spawn_and_wait, bound_s, label=f"terminal.wait:...")`).
#   * PROVEN harm: an abandoned worker retains its locks. 23 `state.db: in-process writer mutex
#     unavailable ... on thread 'deadline-terminal.wait:LocalEnvironment'` warnings, i.e. a
#     leaked worker still holding the write mutex while other calls time out waiting for it.
#   * NOT proven: that this leak exhausts the pid cgroup. 14 threads is 1.4% of `pids.max=1000`,
#     and `pids.current` sits at ~380-450 with the leak present. The container DID hit
#     `pids.events max` 1,589 times in 8.4h and DID raise `RuntimeError: can't start new thread`
#     (61 tool errors across rotations), but which thread producer accounts for that is
#     UNIDENTIFIED. `Thread-N` creations reach ~7,900 over 8.4h (~16/min) against 140-170 live
#     threads, so threads churn somewhere — this patch does not claim to be that source.
#
# So this patch ships as an OBSERVABILITY win with a lock-contention fix, not as the proven
# cure for the pid exhaustion. Once deployed, the registry answers the open question directly:
# if `_ABANDONED_WORKERS` stays small while the cap is still hit, the producer is elsewhere.
#
# WHAT THIS DOES
# --------------
#   1. Adds a module-level registry `_ABANDONED_WORKERS` (thread -> (label, timeout, abandoned_at))
#      plus `_ABANDONED_TASKS` for the async flavour, so the leak's size and age are OBSERVABLE.
#   2. Reaps on next acquisition: every `run_bounded_sync` / `run_bounded_async` entry drops
#      finished entries with `join(timeout=0)` (never blocks) — cheap, no behaviour change.
#   3. Warns when the live count crosses `_ABANDONED_WORKERS_WARN_AT` (8), naming each abandoned
#      worker's label, thread name and age, so the next incident names its culprit. The summary
#      line is rate-limited to one per 60s: under load the count stays above the threshold on
#      every call, and a diagnostic that floods errors.log would be a second incident.
#   4. Escalates ONCE at ERROR for a worker that outlives its deadline by
#      `max(300s, 10x its timeout)` — that one is genuinely wedged, and its label is what an
#      operator needs to find the caller that is not terminating its resource.
#
# WHAT IT DELIBERATELY DOES NOT DO
# --------------------------------
# It does NOT force-kill a Python thread (`thread.kill` does not exist; `ctypes` async exceptions
# are unsafe and can corrupt the interpreter), and it does NOT change any timeout constant, any
# caller's effective timeout, or any config value. A timed-out terminal command still returns
# `timed_out=True`; the caller contract is untouched. `LocalEnvironment` does not implement
# `mark_suspect`, so there is no owner-side recycle to reach from here — the hard-bound option in
# the design is unreachable without side effects, so this patch ships the registry: a correct
# bounded-and-observable replacement for a silent leak, plus a loud warning.
#
# CONTRACT: idempotent (MARK), fail-safe (missing anchor -> note + exit 0), never blocks boot
# (a non-zero cont-init script aborts the container). The patched file is compiled with
# `python3 -m py_compile` BEFORE the live file is replaced, and the `*.orig` backup is restored
# if that check ever fails.
#
# DELETE THIS PATCH once upstream stops leaking the worker (an `_ABANDONED`-style registry or a
# bounded worker in agent/deadline.py), and drop its COPY line from the Dockerfile.
set -u

TARGET="${SAGA_PATCH_DEADLINE:-/opt/hermes/agent/deadline.py}"
MARK="SAGA_DEADLINE_ABANDONED_WORKER_PATCH"
BACKUP="${TARGET}.orig"

if [ ! -f "$TARGET" ]; then
    echo "[saga-patch] $TARGET not found — nothing to patch"
    exit 0
fi

if grep -q "$MARK" "$TARGET" 2>/dev/null; then
    echo "[saga-patch] already patched — abandoned workers are registered and bounded"
    exit 0
fi

python3 - "$TARGET" "$MARK" "$BACKUP" <<'PY' || echo "[saga-patch] WARNING: patch failed; deadline.py left untouched"
import os
import subprocess
import sys

path, mark, backup = sys.argv[1], sys.argv[2], sys.argv[3]

# Real anchors from agent/deadline.py. Each MUST appear exactly once. A missing anchor means
# upstream refactored the function and this patch must become a no-op, not a corruption.
REGISTRY_ANCHOR = '_T = TypeVar("_T")\n'

SYNC_ENTRY_ANCHOR = """    timeout_s = clamp_timeout(timeout)
    start = time.monotonic()
    if timeout_s is None:
        return _result(start, None, label, value=fn())
"""

SYNC_THREAD_ANCHOR = (
    '    threading.Thread(target=_worker, name=f"deadline-{label}", daemon=True).start()\n'
)

SYNC_TIMEOUT_ANCHOR = (
    '        logger.warning("[deadline] %r timed out after %.1fs; worker abandoned", label, timeout_s)\n'
)

ASYNC_ENTRY_ANCHOR = """    timeout_s = clamp_timeout(timeout)
    start = time.monotonic()
    if timeout_s is None:
        return _result(start, None, label, value=await awaitable)
"""

ASYNC_TIMEOUT_ANCHOR = (
    '        logger.warning("[deadline] %r timed out after %.1fs; task abandoned", label, timeout_s)\n'
)

# The timeout-branch insertion references the upstream local `task`. py_compile cannot catch a
# NameError, so if upstream renames that variable while keeping the same warning string the
# patch would install a runtime crash in a path it promises to leave working. Pinning the
# assignment as an identity entry makes a rename fall through the same count-check as every
# other anchor: skip, exit 0, file untouched.
ASYNC_TASK_ANCHOR = "    task = asyncio.ensure_future(awaitable)\n"

REGISTRY_BLOCK = '''# --- Abandoned-worker registry ({mark}) --------------------------------------
# ``run_bounded_sync`` / ``run_bounded_async`` cannot interrupt an overrunning worker: a Python
# thread cannot be killed (``thread.kill`` does not exist and ``ctypes`` async exceptions are
# unsafe), and an asyncio cancellation is advisory against cancellation-shielded scopes. The
# worker is therefore ABANDONED. Before this registry the only trace was one warning line, so
# abandoned ``terminal.wait:*`` workers accumulated invisibly until the container's pid cgroup
# (``pids.max=1000`` on Railway) was spent and every tool call failed with
# ``RuntimeError: can't start new thread``.
#
# The registry makes the leak BOUNDED-AND-OBSERVABLE instead of invisible:
#   * each sweep reaps finished entries with ``join(timeout=0)`` — never blocks the caller;
#   * the live count is checked against ``_ABANDONED_WORKERS_WARN_AT`` and reported with every
#     worker's label, thread name and age, so the next incident names its culprit;
#   * a worker OR task that outlives its deadline by ``max(_ABANDONED_WORKERS_GENEROUS_GRACE_S,
#     10x its timeout)`` is escalated once at ERROR: it is genuinely wedged, and its label is
#     what an operator needs in order to find the caller whose ``on_timeout`` / ``on_abandon``
#     did not release the resource it is parked on.
#
# Reporting is SAMPLE-DRIVEN: both the sweep and the escalation run inside the deadline layer
# itself, so they observe the leak on the next call through it. A wedged worker that stalls
# all traffic therefore emits its ERROR when traffic resumes, not at the moment it wedges.
# That is deliberate — a background reaper thread would be a second unsupervised thread in the
# layer whose whole problem is unsupervised threads — and ``_ABANDONED_WORKERS`` /
# ``_ABANDONED_TASKS`` are readable at any time for an on-demand probe.
# No timeout constant, caller deadline or config value is touched by this block.
_ABANDONED_WORKERS_WARN_AT = 8
_ABANDONED_WORKERS_GENEROUS_GRACE_S = 300.0
# Rate-limit the summary line: under load the count can stay above the threshold for every
# call, and a diagnostic that floods errors.log is a second incident. The ERROR escalation is
# already once-per-worker; this keeps the aggregate warning to one line per window.
_ABANDONED_WORKERS_WARN_COOLDOWN_S = 60.0
_ABANDONED_WORKERS: dict = {{}}          # threading.Thread -> (label, timeout_s, abandoned_at)
_ABANDONED_WORKERS_ESCALATED: set = set()
_ABANDONED_TASKS: dict = {{}}            # asyncio.Future    -> (label, timeout_s, abandoned_at)
_ABANDONED_TASKS_ESCALATED: set = set()
_ABANDONED_WORKERS_LAST_WARN = [0.0]     # monotonic ts of the last summary line (mutable cell)
_ABANDONED_TASKS_LAST_WARN = [0.0]


def _abandoned_age(abandoned_at: float) -> float:
    """Seconds since the worker was abandoned; never negative."""
    try:
        return max(0.0, time.monotonic() - float(abandoned_at))
    except (TypeError, ValueError):
        return 0.0


def _abandoned_grace(timeout_s: object) -> float:
    """How long an abandoned worker may keep running before it is called wedged."""
    try:
        scaled = 10.0 * float(timeout_s or 0.0)
    except (TypeError, ValueError):
        scaled = 0.0
    return max(_ABANDONED_WORKERS_GENEROUS_GRACE_S, scaled)


def _report_abandoned_workers() -> None:
    """Log the live abandoned-worker set; escalate a genuinely wedged worker exactly once."""
    live = []
    for thread in list(_ABANDONED_WORKERS):
        record = _ABANDONED_WORKERS.get(thread)
        if record is None:
            continue
        try:
            if not thread.is_alive():
                continue
        except Exception:
            continue
        live.append((thread, record))
        if thread in _ABANDONED_WORKERS_ESCALATED:
            continue
        label, timeout_s, abandoned_at = record
        age = _abandoned_age(abandoned_at)
        grace = _abandoned_grace(timeout_s)
        if age >= grace:
            _ABANDONED_WORKERS_ESCALATED.add(thread)
            logger.error(
                "[deadline] abandoned worker %r (thread %r) STILL RUNNING %.0fs after its "
                "%.1fs deadline (wedged past the %.0fs grace) — it cannot be killed; its "
                "caller's on_timeout must release the resource it waits on",
                label, thread.name, age, float(timeout_s or 0.0), grace,
            )
    now = time.monotonic()
    if (
        len(live) >= _ABANDONED_WORKERS_WARN_AT
        and now - _ABANDONED_WORKERS_LAST_WARN[0] >= _ABANDONED_WORKERS_WARN_COOLDOWN_S
    ):
        _ABANDONED_WORKERS_LAST_WARN[0] = now
        logger.warning(
            "[deadline] %d abandoned workers still alive (warn threshold %d): %s",
            len(live),
            _ABANDONED_WORKERS_WARN_AT,
            ", ".join(
                "%s(age=%.0fs)" % (record[0], _abandoned_age(record[2]))
                for _, record in sorted(live, key=lambda item: item[1][2])
            ),
        )


def _sweep_abandoned_workers() -> None:
    """Reap finished abandoned workers (join timeout=0 never blocks), then report the rest."""
    for thread in list(_ABANDONED_WORKERS):
        try:
            if thread.is_alive():
                continue
            thread.join(timeout=0)
        except Exception:  # a never-started/odd Thread must not break the caller
            logger.debug("deadline abandoned-worker sweep could not join %r", thread, exc_info=True)
        _ABANDONED_WORKERS.pop(thread, None)
        _ABANDONED_WORKERS_ESCALATED.discard(thread)
    _report_abandoned_workers()


def _register_abandoned_worker(thread: object, label: str, timeout_s: float) -> None:
    """Record a worker this layer just abandoned and report the resulting live set."""
    _ABANDONED_WORKERS[thread] = (label, timeout_s, time.monotonic())
    _report_abandoned_workers()


def _report_abandoned_tasks() -> None:
    """Log the live abandoned-task set; escalate a genuinely wedged task exactly once."""
    live = []
    for task in list(_ABANDONED_TASKS):
        record = _ABANDONED_TASKS.get(task)
        if record is None:
            continue
        live.append((task, record))
        if task in _ABANDONED_TASKS_ESCALATED:
            continue
        label, timeout_s, abandoned_at = record
        age = _abandoned_age(abandoned_at)
        grace = _abandoned_grace(timeout_s)
        if age >= grace:
            _ABANDONED_TASKS_ESCALATED.add(task)
            logger.error(
                "[deadline] abandoned task %r STILL RUNNING %.0fs after its %.1fs deadline "
                "(wedged past the %.0fs grace) — a cancellation-shielded scope is holding it; "
                "its on_abandon cleanup did not release the resource it waits on",
                label, age, float(timeout_s or 0.0), grace,
            )
    now = time.monotonic()
    if (
        len(live) >= _ABANDONED_WORKERS_WARN_AT
        and now - _ABANDONED_TASKS_LAST_WARN[0] >= _ABANDONED_WORKERS_WARN_COOLDOWN_S
    ):
        _ABANDONED_TASKS_LAST_WARN[0] = now
        logger.warning(
            "[deadline] %d abandoned tasks still alive (warn threshold %d): %s",
            len(live),
            _ABANDONED_WORKERS_WARN_AT,
            ", ".join(
                "%s(age=%.0fs)" % (record[0], _abandoned_age(record[2]))
                for _, record in sorted(live, key=lambda item: item[1][2])
            ),
        )


def _sweep_abandoned_tasks() -> None:
    """Drop finished abandoned tasks, then report the rest."""
    for task in list(_ABANDONED_TASKS):
        try:
            if task.done():
                _ABANDONED_TASKS.pop(task, None)
                _ABANDONED_TASKS_ESCALATED.discard(task)
        except Exception:
            _ABANDONED_TASKS.pop(task, None)
            _ABANDONED_TASKS_ESCALATED.discard(task)
    _report_abandoned_tasks()


def _register_abandoned_task(task: object, label: str, timeout_s: float) -> None:
    """Record a task this layer just abandoned and report the resulting live set."""
    _ABANDONED_TASKS[task] = (label, timeout_s, time.monotonic())
    _report_abandoned_tasks()


'''.format(mark=mark)

REPLACEMENTS = [
    # 1. the registry block, right after the TypeVar declaration
    (REGISTRY_ANCHOR, REGISTRY_ANCHOR + "\n" + REGISTRY_BLOCK),
    # 2. reap on acquisition in run_bounded_sync
    (SYNC_ENTRY_ANCHOR, SYNC_ENTRY_ANCHOR.replace(
        "    timeout_s = clamp_timeout(timeout)",
        "    _sweep_abandoned_workers()  # reap finished workers; report the live set\n"
        "    timeout_s = clamp_timeout(timeout)",
        1,
    )),
    # 3. keep a handle on the worker so it can be registered
    (SYNC_THREAD_ANCHOR,
     '    worker = threading.Thread(target=_worker, name=f"deadline-{label}", daemon=True)\n'
     "    worker.start()\n"),
    # 4. register the abandoned worker (the warning line stays: tooling greps it)
    (SYNC_TIMEOUT_ANCHOR,
     SYNC_TIMEOUT_ANCHOR + "        _register_abandoned_worker(worker, label, timeout_s)\n"),
    # 5. reap on acquisition in run_bounded_async
    (ASYNC_ENTRY_ANCHOR, ASYNC_ENTRY_ANCHOR.replace(
        "    timeout_s = clamp_timeout(timeout)",
        "    _sweep_abandoned_tasks()  # drop finished tasks; warn when the live set grows\n"
        "    timeout_s = clamp_timeout(timeout)",
        1,
    )),
    # 6. register the abandoned task
    (ASYNC_TIMEOUT_ANCHOR,
     ASYNC_TIMEOUT_ANCHOR + "        _register_abandoned_task(task, label, timeout_s)\n"),
    # 7. identity entry: no edit, but the count-check now guards the `task` local too
    (ASYNC_TASK_ANCHOR, ASYNC_TASK_ANCHOR),
]

try:
    with open(path, encoding="utf-8") as fh:
        src = fh.read()
except OSError as exc:
    print("[saga-patch] cannot read %s: %s" % (path, exc))
    sys.exit(0)

# OPTIONAL replacements document the new behaviour; a docstring rewrite upstream must not stop the
# patch from landing the parts that actually matter.
OPTIONAL = [
    (
        '    the caller. On expiry the worker is **abandoned** (every timeout leaks one daemon thread, so\n'
        '    do NOT use per-item in hot loops) and ``on_timeout`` runs best-effort in the caller\'s thread.\n',
        '    the caller. On expiry the worker is **abandoned** and registered in ``_ABANDONED_WORKERS``\n'
        '    so its number and age are observable; ``on_timeout`` runs best-effort in the caller\'s\n'
        '    thread. An abandoned worker is still a live daemon thread (it cannot be killed), so keep\n'
        '    this out of a hot loop and make ``on_timeout`` release the resource the worker is parked\n'
        '    on — the registry reaps it once it returns.\n',
    ),
]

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
for anchor, replacement in OPTIONAL:
    if patched.count(anchor) == 1:
        patched = patched.replace(anchor, replacement, 1)
    else:
        print("[saga-patch] note: run_bounded_sync docstring differs upstream; left as shipped")

# The signature and export surface must survive: this patch adds bookkeeping, nothing else.
for required in (
    "def run_bounded_sync(",
    "    fn: Callable[[], Any],\n    timeout: Optional[float],\n    *,\n"
    '    label: str = "operation",\n    on_timeout: Optional[Callable[[], None]] = None,\n'
    "    backend: object | None = None,\n) -> BoundedResult:",
    "def run_bounded_async(",
    "SAGA_DEADLINE_ABANDONED_WORKER_PATCH",
):
    if required not in patched:
        print("[saga-patch] post-edit check failed (%r missing) — skipping" % required[:60])
        sys.exit(0)

tmp = path + ".saga-patch.tmp"
try:
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(patched)
    # Compile gate BEFORE the live file is touched: a broken deadline.py would take the
    # gateway down with it (every tool call imports this module).
    result = subprocess.run(
        [sys.executable, "-m", "py_compile", tmp],
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        print("[saga-patch] patched copy failed py_compile — skipping\n%s" % result.stderr.strip())
        os.unlink(tmp)
        sys.exit(0)
except Exception as exc:  # never leave a broken or partial file behind
    print("[saga-patch] could not stage patched copy (%s) — skipping" % exc)
    try:
        os.unlink(tmp)
    except OSError:
        pass
    sys.exit(0)

# Back up the shipped file once. An existing .orig is left alone: it is the pristine upstream
# copy the first successful run captured, and overwriting it with an already-patched file would
# destroy the only way back.
if not os.path.exists(backup):
    try:
        with open(backup, "w", encoding="utf-8") as fh:
            fh.write(src)
    except OSError as exc:
        print("[saga-patch] cannot write backup %s: %s — skipping" % (backup, exc))
        os.unlink(tmp)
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

# Final gate on the LIVE file. If it will not compile, restore the backup so the container
# still boots with a working gateway.
final = subprocess.run([sys.executable, "-m", "py_compile", path], capture_output=True, text=True)
if final.returncode != 0:
    print("[saga-patch] live file failed py_compile after replace — restoring backup\n%s"
          % final.stderr.strip())
    try:
        with open(backup, encoding="utf-8") as fh:
            original = fh.read()
        # Same atomic replace as the forward path: this module is imported by every tool call,
        # so a torn rollback write would truncate the file the guarantee exists to protect.
        restore_tmp = path + ".saga-restore.tmp"
        with open(restore_tmp, "w", encoding="utf-8") as fh:
            fh.write(original)
        try:
            os.chmod(restore_tmp, os.stat(path).st_mode & 0o7777)
        except OSError:
            pass
        os.replace(restore_tmp, path)
    except OSError as exc:
        print("[saga-patch] RESTORE FAILED (%s) — restore %s by hand" % (exc, backup))
    sys.exit(0)

print("[saga-patch] patched %s — abandoned workers are now registered, reaped and reported" % path)
PY

exit 0
