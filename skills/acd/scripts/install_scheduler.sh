#!/bin/bash
# install_scheduler.sh — the lig t1 DETACHED deferred-install helper (consumes install_intent.json).
# Spawned detached by `campaign_controller.sh <served> set --after-idle`; holds NO controller lock
# and inherits NO gate fds (fd 42 + stdio are closed by the spawner). Per attempt it invokes
# `campaign_controller.sh <served> set --idle-gated <instr> <interval>` — a fresh short-lived
# process that re-enters the normal r7–r10 gate; the idle decision table + pre-send gate run
# INSIDE that gated child, never here (single-flight is per-attempt only, r7–r10 evidence).
#
# Usage: install_scheduler.sh <served-dir>
# Env knobs: INSTALL_ATTEMPTS (default 3), INSTALL_BUDGET_SECS (default 1800; the INTENT's
#   budget_secs wins only for production-scale budgets — a caller-provided INSTALL_BUDGET_SECS
#   lower than the intent's budget is honored, which is the harness's short-budget knob),
#   INSTALL_POLL_SECS (default 30; the tests' zero-sleep knob),
#   INSTALL_MAX_ATTEMPT_RECORDS (default 200; receipt attempts cap — lets a test drive the
#   cap deterministically instead of relying on wall-clock hold accumulation).
# Receipt (ATOMIC tmp+rename, 0600): <served>/install_receipt.json
#   {status: installed|refused-agent-running|budget-exhausted|env-error|interrupted, started_at, ended_at,
#    attempts: [{at, attempt_id, exit_code, verdict_line, holds: [...]}], session_id, prompt_sha256,
#    instruction_path, interval, test_mode, attempt_id}
#   attempt_id (aro t3, W2/directive 12): uuid generated at scheduler startup — the FINAL
#   receipt carries it top-level (THE id the bounded waiter receipt_waiter.sh polls for);
#   every attempt-log record carries it too. Additive field: legacy consumers unaffected.
#   holds (operator-paused / campaign-state-pin / window / unknown-S2) are recorded PER ATTEMPT
#   in the attempt records — NEVER a terminal status. Holds do NOT consume attempts: the
#   scheduler keeps polling without invoking the gated child until the gate clears or the
#   budget ends (manual-pause holds are NEVER self-released — only the coordinator un-pauses).
# A6/OCR LOW: set -e WITH set -u — an unwatched failure must abort, never cascade into a
# wedge or a silent receipt gap. The EXIT-trap body runs under BOTH: SCHED_T0 is initialized
# EARLY and the trap reads the attempts carrier via ${ATTEMPTS_FILE:-} (no unset-variable
# window when a trap fires before the main loop — the A5-era set -u-only gap).
set -eu
SERVED="${1:?usage: install_scheduler.sh <served-dir>}"
INTENT="$SERVED/install_intent.json"; RECEIPT="$SERVED/install_receipt.json"
CC="$(cd "$(dirname "$0")" && pwd)/campaign_controller.sh"
SCHED_T0="$(python3 -c 'import time;print(time.time())' 2>/dev/null | tail -n 1)"   # trap-reachable before the main loop init; tail -n 1 = polluted-host stdout noise cannot ride the capture (A9)

# --- knobs (validated before any use; bad knobs = env-error receipt, never a wild loop) ---
ATTEMPTS="${INSTALL_ATTEMPTS:-3}"; BUDGET="${INSTALL_BUDGET_SECS:-1800}"; POLL="${INSTALL_POLL_SECS:-30}"
TEST_MODE="${INSTALL_TEST_MODE:-0}"
for KNOB in ATTEMPTS BUDGET; do
  V="${!KNOB}"
  case "$V" in ""|*[!0-9]*|0) echo "FATAL: $KNOB must be a bare positive integer, got '$V'" >&2; exit 2;; esac
done
# A5/OCR fix 9 (+ LOW): the raw CALLER knobs are validated raw-string-safe BEFORE any use —
# INSTALL_ATTEMPTS/INSTALL_BUDGET_SECS junk (e.g. '5\60') must FATAL, never wild-loop or
# corrupt the budget cap comparison. INSTALL_BUDGET_SECS may be unset (intent budget wins);
# a present-but-junk value is refused, never silently ignored.
if [ -n "${INSTALL_ATTEMPTS:-}" ]; then
  case "$INSTALL_ATTEMPTS" in *[!0-9]*) echo "FATAL: INSTALL_ATTEMPTS must be a bare positive integer, got '$INSTALL_ATTEMPTS'" >&2; exit 2;; esac
fi
if [ -n "${INSTALL_BUDGET_SECS:-}" ]; then
  case "$INSTALL_BUDGET_SECS" in *[!0-9]*) echo "FATAL: INSTALL_BUDGET_SECS must be a bare positive integer, got '$INSTALL_BUDGET_SECS'" >&2; exit 2;; esac
fi
case "$POLL" in ""|*[!0-9.]|*.*.*|.*|*.) echo "FATAL: INSTALL_POLL_SECS must be a bare non-negative decimal, got '$POLL'" >&2; exit 2;; esac
if [ -n "${INSTALL_MAX_ATTEMPT_RECORDS:-}" ]; then
  case "$INSTALL_MAX_ATTEMPT_RECORDS" in *[!0-9]*) echo "FATAL: INSTALL_MAX_ATTEMPT_RECORDS must be a bare positive integer, got '$INSTALL_MAX_ATTEMPT_RECORDS'" >&2; exit 2;; esac
  # A8 LOW: floor at 2 — the cap keeps FIRST + LAST halves; 0/1 would make arr[-0:] keep the
  # FULL array while the receipt still claims attempts_capped=true (dishonest bounds).
  [ "$INSTALL_MAX_ATTEMPT_RECORDS" -ge 2 ] || { echo "FATAL: INSTALL_MAX_ATTEMPT_RECORDS must be >= 2, got '$INSTALL_MAX_ATTEMPT_RECORDS'" >&2; exit 2; }
fi
[ -f "$INTENT" ] || { echo "FATAL: install intent missing: $INTENT" >&2; exit 2; }
[ -f "$CC" ] || { echo "FATAL: controller missing: $CC" >&2; exit 2; }

# --- intent: ONE python pass — validate the fields AND emit the assignments (shlex-quoted,
# no eval of file data beyond these fixed lines); on any validation failure the emission is
# `IVAL=fail:<reason>` and the case below exits 2.
# A6/OCR fix 9 (MEDIUM): the second parse had NO try/except or field checks and fed eval
# directly — a changed/shrunk intent file (partial JSON, missing keys) yielded empty/partial
# assignments under set -u. The A5-era two-pass shape is folded into this single validated
# parse (same protocol, one reader).
# A9 fix-1 completion: the intent-parse eval is fed by a python subprocess — on a polluted
# host (stray stdout e.g. sitecustomize/pth prints) the noise RIDES THE EMISSION and eval
# aborts the scheduler with a syntax error BEFORE any gate logic (probe: `eval: syntax
# error near unexpected token '('`). The parser writes assignments DIRECTLY to a tmp file
# via an os.open fd (python stdout stays the noise floor — a stdout redirect would still
# capture the noise into the file); eval reads ONLY the file.
IVAL_TMP="$SERVED/.lig-ival.$$"
rm -f "$IVAL_TMP" 2>/dev/null
IVAL_TMP="$IVAL_TMP" python3 - "$INTENT" <<'PY'
import json, os, sys, shlex
out = os.environ["IVAL_TMP"]
def emit(line):
    fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        os.write(fd, (line + "\n").encode())
    finally:
        os.close(fd)
try:
    d = json.load(open(sys.argv[1]))
except Exception as e:
    emit("IVAL=fail:unparsable"); raise SystemExit
req = ("budget_secs", "interval_secs", "interval_token", "instruction_b64", "instruction_path",
       "prompt", "prompt_sha256", "session_id")
try:
    for k in req:
        if not isinstance(d.get(k), (str, int, float)):
            emit(f"IVAL=fail:missing:{k}"); raise SystemExit
    try:
        d["budget_secs"] = str(int(d["budget_secs"]))  # non-numeric intent budget -> ValueError -> env-error
    except (TypeError, ValueError):
        emit("IVAL=fail:bad:budget_secs"); raise SystemExit
    for k in ("interval_secs", "interval_token", "instruction_b64", "prompt_sha256", "session_id"):
        s = str(d[k])
        if "\n" in s or "'" in s:
            emit(f"IVAL=fail:badchar:{k}"); raise SystemExit
    # A5/OCR fix 2: instruction_path and prompt are json.dumps-escaped by the builder, so ANY
    # printable value (quotes, backslashes) round-trips; only NEWLINES stay forbidden (the
    # scheduler passes them as ONE argv element each).
    for k in ("instruction_path", "prompt"):
        if "\n" in str(d[k]):
            emit(f"IVAL=fail:badchar:{k}"); raise SystemExit
    import base64
    base64.b64decode(str(d["instruction_b64"]), validate=True)
except SystemExit:
    raise SystemExit
except Exception:
    emit("IVAL=fail:unparsable"); raise SystemExit
for var, key in (("IBUDGET", "budget_secs"), ("INTERVAL_SECS", "interval_secs"),
                 ("INTERVAL_TOKEN", "interval_token"), ("INSTR_B64", "instruction_b64"),
                 ("INSTR_PATH", "instruction_path"), ("PROMPT", "prompt"),
                 ("PROMPT_SHA", "prompt_sha256"), ("SESSION_ID", "session_id")):
    emit(f"{var}=" + shlex.quote(str(d[key])))
emit("IVAL=" + shlex.quote("ok"))
PY
PARSER_PY_RC=$?
if [ "$PARSER_PY_RC" -ne 0 ] || [ ! -s "$IVAL_TMP" ]; then echo "FATAL: install intent parse failed (python error)" >&2; rm -f "$IVAL_TMP" 2>/dev/null; exit 2; fi
eval "$(cat "$IVAL_TMP")"; PARSER_RC=$?
rm -f "$IVAL_TMP" 2>/dev/null
[ "$PARSER_RC" -eq 0 ] || { echo "FATAL: install intent unusable (parse emission not evaluable)" >&2; exit 2; }
IVAL="${IVAL:-}"   # A8 LOW: a dead parser emitted NOTHING — the ${IVAL:-} default reaches the intended FATAL below, never a set -u abort
case "$IVAL" in
  ok) ;;
  fail:*) echo "FATAL: install intent unusable (${IVAL#fail:})" >&2; exit 2;;
  *) echo "FATAL: install intent unusable (no verdict from the parser)" >&2; exit 2;;  # shrunk/partial file: parser emitted nothing
esac
# --- aro t3 attempt binding (W2/directive 12): THE attempt id must be learnable by the
# coordinator BEFORE the receipt exists (the bounded waiter is ARMED from it) — the carrier
# is the intent file itself. A scheduler (re)started on an intent that already carries a
# valid attempt_id REUSES it (one intent record = one attempt = one id); otherwise a fresh
# uuid is minted and written back into the intent (ATOMIC tmp+rename, 0600 — the intent
# stays the arm-time record). No attempt may run undiscoverable: a failed intent write is
# a FATAL startup fault (the coordinator could never arm the waiter). python+tail emission
# = polluted-host stdout noise cannot ride the capture (same discipline as SCHED_T0).
# A2/OCR MED-3: the whole read (probe) -> uuid mint -> write-back is ONE single-flight
# critical section under an flock'd side-car (<served>/.lig-intent-aid.lock; python
# open+flock LOCK_EX|LOCK_NB, held -> exit 3; flock is released by close/exit — a
# SIGKILLed holder cannot wedge the next scheduler). WHY: the controller's overlapping-arm
# refusal is a TOCTOU PRE-CHECK only — direct scheduler invocations bypass it, and two
# racers could both observe attempt_id-less intent, mint DIFFERENT uuids, and let the last
# rename-back win: the loser's waiter was armed from an id the intent no longer carries and
# (with the intent's budget burnt) can never wake — a silent identity fork. One-file
# side-car persists after the section (probe-d asserts only WAITER-made artifacts, which
# this is not; r7-r10's controller.lock side-car is precedent).
AID_LOCK="$SERVED/.lig-intent-aid.lock"
# single-line emission + tail -n 1 + shape-validation = the A1 capture discipline: rc is
# unusable through the pipe (tail's rc wins), so the ERROR CHANNEL is the emitted STRING —
# a uuid = success, "held" = lost the race, anything else (incl. empty) = intent-write fault.
AID_LOCK_OUT="$(AID_LOCK="$AID_LOCK" INTENT_IN="$INTENT" python3 - 2>/dev/null <<'PY' | tail -n 1
import errno, fcntl, json, os, uuid
lock_path = os.environ["AID_LOCK"]; intent_path = os.environ["INTENT_IN"]
# A3/MED-2 (1): os.open of the side-car sits INSIDE its own handler — EACCES/EROFS-class
# faults there used to escape as a raw traceback (suppressed by 2>/dev/null) and surfaced
# as the generic "cannot write attempt_id" FATAL: fail-closed but misdiagnosed.
try:
    fd = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o600)
except OSError as e:
    print("lockopen:%d" % e.errno); raise SystemExit(4)
# A3/MED-2 (2): errno classes — ONLY real flock contention (EWOULDBLOCK/EAGAIN) means
# another holder; every other OSError (ENOLCK/EOPNOTSUPP-class on filesystems without
# real flock) is an environment fault and must take the explicit-FATAL path, never
# 'held' (a healthy fresh process on such an FS must not refuse as 'held').
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError as e:
    if e.errno in (errno.EWOULDBLOCK, errno.EAGAIN):
        print("held"); raise SystemExit(3)
    print("lockflock:%d" % e.errno); raise SystemExit(4)
try:
    try:
        cur = str(json.load(open(intent_path)).get("attempt_id", ""))
    except Exception:
        cur = ""
    valid = len(cur) == 36 and cur[8] == cur[13] == cur[18] == cur[23] == "-" and \
            all(c in "0123456789abcdef" for c in (cur[:8] + cur[9:13] + cur[14:18] + cur[19:23] + cur[24:]))
    if valid:
        print(cur); raise SystemExit(0)
    aid = str(uuid.uuid4())
    d = json.load(open(intent_path))
    d["attempt_id"] = aid
    fd_tmp = intent_path + ".aid"
    with open(fd_tmp, "w") as f:
        json.dump(d, f, indent=1)
    os.chmod(fd_tmp, 0o600)
    os.replace(fd_tmp, intent_path)
    print(aid); raise SystemExit(0)
except SystemExit:
    raise
except Exception:
    print(""); raise SystemExit(1)
finally:
    try: os.close(fd)   # releases the flock; side-car file persists (stable lock path)
    except OSError: pass
PY
)"
case "$AID_LOCK_OUT" in
  ????????-????-????-????-????????????) ATTEMPT_ID="$AID_LOCK_OUT" ;;
  "held") echo "FATAL: another scheduler holds the intent attempt-id section ($AID_LOCK) — concurrent arm, refusing to fork the identity" >&2; exit 2;;
  lockopen:*|lockflock:*) echo "FATAL: intent attempt-id lock fault on $AID_LOCK (errno ${AID_LOCK_OUT#*:}) — environment cannot support the single-flight section, fail-closed" >&2; exit 2;;
  *) echo "FATAL: cannot write attempt_id into the install intent ($INTENT) — the waiter could never discover THE attempt id (emission: '$AID_LOCK_OUT')" >&2; exit 2;;
esac
# budget = the intent's budget_secs EXCEPT that an explicitly provided INSTALL_BUDGET_SECS
# may SHRINK it (harness knob for short-budget runs; it can never EXTEND the intent budget).
# A5/OCR fix 9: the documented default (1800) must actually hold for standalone runs, and a
# caller-provided INSTALL_BUDGET_SECS may SHRINK (never extend) the intent budget — explicit
# if/else (the A&&B||C shape mis-fired when the cap test itself failed), plus raw-string
# validation on the CALLER knob (the startup validator checks BUDGET, not INSTALL_BUDGET_SECS;
# a backslash/suffix would break the -lt comparison — same discipline as the watchdog knobs).
case "${INSTALL_BUDGET_SECS:-}" in
  ""|*[!0-9]*) : ;;   # unset => intent budget; junk => intent budget (the startup validator's BUDGET check covers the operative value)
  *) if [ "$INSTALL_BUDGET_SECS" -lt "$IBUDGET" ]; then BUDGET="$INSTALL_BUDGET_SECS"; else BUDGET="$IBUDGET"; fi ;;
esac

# --- receipt state (A5/OCR fix 7): captured ONCE at startup from the STARTUP-VALIDATED intent —
# the receipt NEVER re-reads install_intent.json (the intent may be corrupted/deleted mid-run;
# the receipt must describe the run we STARTED, not whatever the file says later).
R_SESSION_ID="$SESSION_ID"; R_PROMPT_SHA="$PROMPT_SHA"; R_INSTR_PATH="$INSTR_PATH"; R_INTERVAL="$INTERVAL_TOKEN"
# ATTEMPT_ID was minted/reused from the intent ABOVE (aro t3 attempt binding, W2/directive
# 12) — every attempt-log record and the receipt record carry it; the intent carries it for
# pre-receipt discovery by the coordinator's waiter arm.

# --- receipt writer: ATOMIC (tmp + rename in the SAME 0700 served dir), always 0600 ---
# A5/OCR fix 6: bounded record growth — the attempts array is CAPPED (holds during a hold loop
# with POLL=0 would otherwise grow unbounded until E2BIG kills the writer silently). A capped
# receipt records the cap + counts honestly. A5/OCR fix 7: a write_receipt FAILURE is LOUD —
# the caller exits non-zero (and the trap fallback below still tries a minimal receipt).
MAX_ATTEMPT_RECORDS="${INSTALL_MAX_ATTEMPT_RECORDS:-200}"   # A7 knob (validated above)
cap_attempts() {  # cap_attempts <out-path> <json> — bounded json (FIRST+LAST halves + cap marker)
  # A9: the old $() capture rides polluted-host stdout noise (noise+json => json.loads
  # "Expecting value: char 0" inside write_receipt); emit via a REAL fd python owns — same
  # discipline as the intent-parse emission and attempts_now. 1 = failure (caller keeps $2).
  local OUT="$1" IN="$2"
  rm -f "$OUT" 2>/dev/null
  LIG_ATTEMPTS="$IN" MAXR="$MAX_ATTEMPT_RECORDS" CAP_OUT="$OUT" python3 -c '
import json, os
arr = json.loads(os.environ["LIG_ATTEMPTS"])
maxr = int(os.environ["MAXR"])
out = json.dumps(arr) if len(arr) <= maxr else json.dumps({"__capped__": len(arr), "records": arr[:maxr // 2] + arr[-(maxr - maxr // 2):]})
fd = os.open(os.environ["CAP_OUT"], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
try:
    os.write(fd, out.encode())
finally:
    os.close(fd)
' 2>/dev/null
}
write_receipt() {  # write_receipt <status> <attempts-file> <test_mode> -> 0 ok, 1 FAILED
  # A9: the attempts payload arrives as a FILE (fd-written, noise-free — never a $()
  # capture); the capped materialization lands in another fd-owned file that the writer's
  # python reads by path. json.loads failure on a torn file = write failure (loud).
  CAP_OUT="$SERVED/.lig-cap.$$"
  rm -f "$CAP_OUT" 2>/dev/null
  LIG_ATTEMPTS_FILE="$2" MAXR="$MAX_ATTEMPT_RECORDS" CAP_OUT="$CAP_OUT" python3 -c '
import json, os
arr = json.load(open(os.environ["LIG_ATTEMPTS_FILE"]))
maxr = int(os.environ["MAXR"])
out = json.dumps(arr) if len(arr) <= maxr else json.dumps({"__capped__": len(arr), "records": arr[:maxr // 2] + arr[-(maxr - maxr // 2):]})
fd = os.open(os.environ["CAP_OUT"], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
try:
    os.write(fd, out.encode())
finally:
    os.close(fd)
' || { rm -f "$CAP_OUT" 2>/dev/null; return 1; }
  STARTED_AT="$SCHED_T0" RECEIPT_PATH="$RECEIPT" RSTATUS="$1" ATTEMPTS_FILE="$CAP_OUT" TEST_MODE_ARG="$3" \
  R_SID="$R_SESSION_ID" R_SHA="$R_PROMPT_SHA" R_IPATH="$R_INSTR_PATH" R_INT="$R_INTERVAL" R_AID="$ATTEMPT_ID" \
  python3 <<'PY'
import json, os, sys, tempfile, time
receipt_path = os.environ["RECEIPT_PATH"]
attempts = json.load(open(os.environ["ATTEMPTS_FILE"]))
out = {
    "status": os.environ["RSTATUS"], "started_at": float(os.environ["STARTED_AT"]), "ended_at": time.time(),
    "attempts": attempts, "session_id": os.environ["R_SID"],
    "prompt_sha256": os.environ["R_SHA"], "instruction_path": os.environ["R_IPATH"],
    "interval": os.environ["R_INT"], "test_mode": os.environ["TEST_MODE_ARG"] == "1",
    # aro t3 attempt binding (W2/directive 12): the FINAL receipt carries the id of THE
    # attempt that produced it — exactly once per run, LAST id wins (the generation happens
    # once at startup). Field is additive: legacy consumers that ignore unknown keys are
    # unaffected (schema backward-compatible).
    "attempt_id": os.environ["R_AID"],
}
if isinstance(attempts, dict) and attempts.get("__capped__"):
    out["attempts_capped"] = True
    out["attempts_total"] = attempts["__capped__"]
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(receipt_path), prefix=".install_receipt.")
try:
    with os.fdopen(fd, "w") as f:
        json.dump(out, f, indent=1, ensure_ascii=False)
        f.flush(); os.fsync(f.fileno())
    os.chmod(tmp, 0o600)
    os.replace(tmp, receipt_path)
    # A6/OCR LOW: fsync the SERVED DIR after the rename — the rename itself is only durable
    # once the directory entry is (a crash right after rename could otherwise lose the
    # receipt the coordinator keys the arm conclusion on).
    dfd = os.open(os.path.dirname(receipt_path) or ".", os.O_RDONLY)
    try: os.fsync(dfd)
    finally: os.close(dfd)
    raise SystemExit(0)
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)
PY
}

# A5/OCR fix 7: abnormal-exit receipt. TERM/HUP/INT write an interrupted receipt (best-effort;
# KILL cannot be trapped — the tmp+rename discipline still guarantees no partial JSON), then
# re-raise. EXIT writes the final receipt ONLY when the normal path somehow didn't (the normal
# path clears this trap-armed flag by exiting 0 AFTER write_receipt).
RECEIPT_WRITTEN=0
RECEIPT_FALLBACK_STATUS="interrupted"
CHILD_PID=""   # A8 M2: pid of the in-flight gated child (a backgrounded exec), killed by the handlers
attempts_now() {  # attempts_now <out-path> — materialize the JSONL carrier (trap-safe, noise-free)
  # A9: fd emission (a $() capture would ride polluted-host stdout noise); a PARTIAL line
  # (signal raced mid-append) is SKIPPED — honest prefix, never a raise inside a trap.
  local OUT="$1"
  rm -f "$OUT" 2>/dev/null
  ATTEMPTS_OUT="$OUT" python3 - "${ATTEMPTS_FILE:-}" <<'PY'
import json, os, sys
records = []
with open(sys.argv[1]) as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        try:                      # A9 fix 2: a PARTIAL line (signal raced mid-append) must
            records.append(json.loads(line))
        except ValueError:       # never raise inside a trap handler's substitution —
            pass                 # skip the torn tail, keep the honest prefix
fd = os.open(os.environ["ATTEMPTS_OUT"], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
try:
    os.write(fd, json.dumps(records, ensure_ascii=False).encode())
finally:
    os.close(fd)
PY
}
on_signal_receipt() {
  trap - TERM HUP INT EXIT
  # A8 M2: kill the in-flight gated child FIRST (best-effort, then reap briefly) — a surviving
  # child could still SEND after the scheduler finalized its interrupted receipt. The child is
  # a backgrounded EXEC, so CHILD_PID IS the controller. ORDER MATTERS: its send-stub and the
  # two-stage send WATCHDOG are bash forks with the controller's cmdline — kill the
  # DESCENDANTS first (pkill -P), THEN the controller; killing the parent first lets the
  # forks re-parent to init and escape both -P sweeps (run-5 flake: watchdog subshell orphaned,
  # survived 60s with sleep 60 under an identical cmdline). Every fallible command is
  # ||-guarded: this handler runs under set -e, and kill (no-such-process rc 1) or wait
  # (signal-death rc 143) would otherwise errexit BEFORE the receipt is written.
  if [ -n "${CHILD_PID:-}" ] && kill -0 "$CHILD_PID" 2>/dev/null; then
    pkill -TERM -P "$CHILD_PID" 2>/dev/null || true
    kill -TERM "$CHILD_PID" 2>/dev/null || true
    i=0
    while kill -0 "$CHILD_PID" 2>/dev/null && [ "$i" -lt 20 ]; do sleep 0.05; i=$((i+1)); done
    pkill -KILL -P "$CHILD_PID" 2>/dev/null || true
    kill -KILL "$CHILD_PID" 2>/dev/null || true
    wait "$CHILD_PID" 2>/dev/null || true
  fi
  # A9 fix 2: the receipt call is errexit-proof — attempts_now emits via a REAL fd (noise
  # cannot ride the capture), skips PARTIAL JSONL lines (honest prefix kept), never raises;
  # write_receipt carries || true — receipt-or-nothing, then cleanup + re-raise ALWAYS run.
  ATTEMPTS_SNAP="$SERVED/.lig-attemptsnap.$$"
  attempts_now "$ATTEMPTS_SNAP" 2>/dev/null || true
  [ -s "$ATTEMPTS_SNAP" ] || printf '[]' > "$ATTEMPTS_SNAP" 2>/dev/null || true
  write_receipt "$RECEIPT_FALLBACK_STATUS" "$ATTEMPTS_SNAP" "$TEST_MODE" >/dev/null 2>&1 || true
  rm -f "$ATTEMPTS_SNAP" 2>/dev/null || true
  # the signal path exits 143 with the EXIT trap reset — the EXIT trap's carrier cleanup
  # would never run, so the JSONL/child-out carriers are removed here (best-effort).
  if [ -n "${CHILD_OUT_FILE:-}" ]; then rm -f "$CHILD_OUT_FILE" 2>/dev/null || true; fi
  if [ -n "${ATTEMPTS_FILE:-}" ]; then rm -f "$ATTEMPTS_FILE" 2>/dev/null || true; fi
  trap - TERM HUP INT EXIT
  case "$1" in TERM) kill -TERM "$$" 2>/dev/null;; HUP) kill -HUP "$$" 2>/dev/null;; INT) kill -INT "$$" 2>/dev/null;; esac
  exit 143
}
trap 'on_signal_receipt TERM' TERM
trap 'on_signal_receipt HUP' HUP
trap 'on_signal_receipt INT' INT
trap '[ "$RECEIPT_WRITTEN" = "0" ] && { ATTEMPTS_SNAP="${ATTEMPTS_FILE:-$SERVED/.lig-attemptsnap.$$}.exit"; attempts_now "$ATTEMPTS_SNAP" 2>/dev/null; [ -s "$ATTEMPTS_SNAP" ] || printf "[]" > "$ATTEMPTS_SNAP" 2>/dev/null; write_receipt "interrupted" "$ATTEMPTS_SNAP" "${TEST_MODE:-0}" >/dev/null 2>&1; rm -f "$ATTEMPTS_SNAP" 2>/dev/null; }; [ -n "${PENDING_TMP_INSTR:-}" ] && rm -f "$PENDING_TMP_INSTR" 2>/dev/null; [ -n "${ATTEMPTS_FILE:-}" ] && rm -f "$ATTEMPTS_FILE" 2>/dev/null; [ -n "${CHILD_OUT_FILE:-}" ] && rm -f "$CHILD_OUT_FILE" 2>/dev/null; true' EXIT   # OCR r5 fix 2: CHILD_OUT_FILE is created unconditionally at main-loop setup but removed only post-child/in the signal handler — HOLD-only runs (out of window, operator-paused, budget-exhausted) leak .lig-child-out.$$ into the served dir; the EXIT trap removes it too (same guarded style as ATTEMPTS_FILE)

# --- campaign STATE pin (operator directive 6): mandatory in production, skip ONLY in test mode ---
# A5/OCR fix 10: the pin is parsed with the CONTROLLER'S sourcing semantics (a subshell sources
# campaign-chat.env after unsetting the ambient var — double-quoted, unquoted and export forms
# all resolve; a value that fails to source = MISSING = production hold, never a wedge).
read_state_pin() {  # read_state_pin -> sets STATE_PIN ("" = missing/unreadable)
  STATE_PIN=""
  [ -f "$SERVED/campaign-chat.env" ] || return 0
  STATE_PIN=$(
    unset CAMPAIGN_STATE_PATH 2>/dev/null || true
    # shellcheck disable=SC1090
    . "$SERVED/campaign-chat.env" >/dev/null 2>&1 || { echo "__UNSOURCEABLE__"; return 0; }
    printf '%s' "${CAMPAIGN_STATE_PATH:-}"
  )
  [ "$STATE_PIN" = "__UNSOURCEABLE__" ] && STATE_PIN=""
}

# --- window gate (operator directive 4): Europe/Warsaw weekday 07:00–11:01, ALWAYS on ---
window_hold() {  # sets HOLD_REASON; 0 = hold (inside the window OR checker fault), 1 = clear
  # A5/OCR fix 5: the SCHED_TZ seam exists ONLY in the explicitly designated isolated test mode
  # (INSTALL_TEST_MODE=1). In production the window is ALWAYS Europe/Warsaw — a pinned SCHED_TZ
  # can never relocate it.
  if [ "$TEST_MODE" = "1" ]; then SEAM_TZ="${SCHED_TZ:-}"; else SEAM_TZ=""; fi
  # A8 M1 FAIL-CLOSED: the window is ALWAYS-ON and the idle-gated child has NO window logic of
  # its own — a checker fault (ZoneInfoNotFound, any exception, any non-zero exit) is an
  # equivocal answer that used to exit non-zero = same as "no hold", silently bypassing the
  # window. Now: only a clean zero exit with __INWINDOW__ holds; a clean zero exit outside
  # clears the gate; ANY fault/other output HOLDS with the reason recorded.
  WINDOW_OUT=$(SEAM_TZ="$SEAM_TZ" python3 - <<'PY'
import datetime, zoneinfo, sys, os
try:
    tz = os.environ.get("SEAM_TZ") or "Europe/Warsaw"
    now = datetime.datetime.now(zoneinfo.ZoneInfo(tz))
except Exception as e:
    print("held: window (checker fault: %s: %s)" % (e.__class__.__name__, e)); raise SystemExit
start = now.replace(hour=7, minute=0, second=0, microsecond=0)
end = now.replace(hour=11, minute=1, second=0, microsecond=0)
if now.weekday() < 5 and start <= now < end:
    print("__INWINDOW__")
PY
) || { HOLD_REASON="held: window (checker fault — fail-closed)"; return 0; }
  # A9 (re-opened A8): the old `*)` wildcard CLEARED the gate on any clean zero-exit
  # unrecognized output (stray stdout e.g. sitecustomize/pth prints, a polluted
  # __INWINDOW__) — fail-OPEN against the contract above, and asymmetric with state_hold's
  # wildcard (which HOLDS). Now only the EXACT recognized outputs are special-cased; a clean
  # zero-exit with EMPTY output is the ONLY gate-clear (out of window); anything else HOLDS.
  case "$WINDOW_OUT" in
    "__INWINDOW__") HOLD_REASON="held: window (Europe/Warsaw weekday 07:00-11:01)"; return 0 ;;
    "held: window (checker fault"*) HOLD_REASON="$WINDOW_OUT"; return 0 ;;
    "") return 1 ;;
    *) HOLD_REASON="held: window (unrecognized checker output — fail-closed)"; return 0 ;;
  esac
}

# --- state gate (operator directives 4+6): operator pause / terminal lifecycle / missing pin ---
# A5/OCR fix 4 FAIL-CLOSED: the checker's failure, empty verdict or a python3 fault all HOLD —
# this gate is the ONLY operator-pause/pin enforcement; an equivocal answer never sends.
state_hold() {  # sets HOLD_REASON; 0 = hold (never send), 1 = clear
  HOLD_REASON=""
  read_state_pin
  if [ "$TEST_MODE" != "1" ]; then
    if [ -z "$STATE_PIN" ] || [ ! -f "$STATE_PIN" ]; then
      HOLD_REASON="held: campaign-state-pin (missing CAMPAIGN_STATE_PATH pin)"; return 0
    fi
  fi
  if [ -n "$STATE_PIN" ] && [ -f "$STATE_PIN" ]; then
    VERDICT=$(python3 - "$STATE_PIN" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("held: campaign-state-pin (malformed/unreadable STATE)"); raise SystemExit
pause = d.get("pause") or {}
if pause.get("active") is True and pause.get("actor") == "operator":
    print("held: operator-paused"); raise SystemExit
lc = d.get("lifecycle")
if lc in ("paused", "needs_operator", "completed"):
    # A8 LOW: preserve the ACTUAL lifecycle value in the hold label — completed/needs_operator
    # are not operator pauses and must not be mislabeled "operator-paused".
    print("held: lifecycle=%s (paused/terminal lifecycle — never self-released)" % lc); raise SystemExit
print("__CLEAR__")
PY
) || VERDICT=""
    case "$VERDICT" in
      "__CLEAR__") return 1 ;;
      "") HOLD_REASON="held: campaign-state-pin (STATE check failed — fail-closed)"; return 0 ;;
      *) HOLD_REASON="$VERDICT"; return 0 ;;
    esac
  fi
  return 1
}

# --- main loop ---
SCHED_T0="$(python3 -c 'import time;print(time.time())' 2>/dev/null | tail -n 1)"   # A9: tail -n 1 — polluted-host stdout noise cannot ride the capture
DEADLINE=$(( SECONDS + BUDGET ))   # A8 LOW: SECONDS (bash builtin) for the CLOCK math — no per-check python fork; SCHED_T0 stays epoch time.time for the receipt
ATTEMPT_N=0; STATUS="budget-exhausted"
CHILD_OUT_FILE="$SERVED/.lig-child-out.$$"   # A8 M2: gated-child stdout/stderr carrier (backgrounded-exec capture)

slice_sleep() {  # sleep $1 in <=0.5s slices, aborting early once the budget deadline passes —
  # a poll cadence larger than the remaining budget must never delay the final receipt
  # past deadline+slice (A3 bugfix: poll 30 vs budget 4 wedged receipts outside every wait window).
  # A5/OCR fix 6: a 0.2s MINIMUM floor between iterations — POLL=0 must never busy-cycle the
  # hold/attempt loop (CPU burn + unbounded record growth); the floor bounds both.
  local left="$1"
  [ "$(awk -v l="$left" 'BEGIN { print (l+0 < 0.2) }')" = "1" ] && left="0.2"
  while :; do
    [ "$SECONDS" -lt "$DEADLINE" ] || return 0   # A8 LOW: SECONDS clock, no per-slice python fork
    if awk -v l="$left" 'BEGIN { exit !(l <= 0.5) }'; then sleep "$left"; return 0; fi
    sleep 0.5 42>&-
    left=$(awk -v l="$left" 'BEGIN { print l - 0.5 }')
  done
}

# --- attempts carrier: an append-only JSONL FILE inside the served dir (B6/OCR fix 3) ---
# The attempts array never travels through env/argv (a ~128KiB array breaks execve with
# E2BIG and the $() silently yields EMPTY — every record lost, no error; an unguarded
# `VAR=$(child); rc=$?` is also lethal under set -e). Holds/attempts APPEND one JSON line
# each (O(1) per poll — the A6/OCR fix-10 O(n^2) re-serialization is gone); the array is
# materialized ONCE at receipt time from the file.
ATTEMPTS_FILE="$SERVED/.lig-attempts.$$"
: > "$ATTEMPTS_FILE"
append_hold() {  # append_hold <hold-line> — records the hold; the caller manages ATTEMPT_N
  HOLD_LINE="$1" LIG_AID="$ATTEMPT_ID" python3 - "$ATTEMPTS_FILE" <<'PY'
import json, os, sys, time
rec = {"at": time.time(), "attempt_id": os.environ["LIG_AID"], "exit_code": None, "verdict_line": os.environ["HOLD_LINE"], "holds": [os.environ["HOLD_LINE"]]}
with open(sys.argv[1], "a") as f:
    f.write(json.dumps(rec, ensure_ascii=False) + "\n")
PY
}
append_attempt() {  # append_attempt <rc> <verdict-line> — records a CONSUMED attempt
  LIG_RC="$1" LIG_VERDICT="$2" LIG_AID="$ATTEMPT_ID" python3 - "$ATTEMPTS_FILE" <<'PY'
import json, os, sys, time
rec = {"at": time.time(), "attempt_id": os.environ["LIG_AID"], "exit_code": int(os.environ["LIG_RC"]), "verdict_line": os.environ["LIG_VERDICT"], "holds": []}
with open(sys.argv[1], "a") as f:
    f.write(json.dumps(rec, ensure_ascii=False) + "\n")
PY
}

while :; do
  [ "$SECONDS" -lt "$DEADLINE" ] || break   # A8 LOW: SECONDS clock, no per-iteration python fork

  HOLD_REASON=""
  if state_hold || window_hold; then
    if [ -z "$HOLD_REASON" ]; then HOLD_REASON="held: window (Europe/Warsaw weekday 07:00-11:01)"; fi
    append_hold "$HOLD_REASON"
    slice_sleep "$POLL"
    continue
  fi

  ATTEMPT_N=$((ATTEMPT_N + 1))
  if [ "$ATTEMPT_N" -gt "$ATTEMPTS" ]; then break; fi   # bounded attempts; STATUS keeps the LAST attempt verdict (refusal/budget) — never overwritten by the cap trip

  # A5 (scheduler re-arm coherence): the gated child must send the SAME instruction PATH every
  # arm — the durable row is written AT SEND TIME with the sent path, so a materialized
  # per-scheduler tmp path (.lig-instr.$$) makes every RE-ARM see the previous arm's row as
  # FOREIGN (prompt differs by tmp name) and never ALREADY. Prefer the intent's ORIGINAL
  # instruction_path whenever it is still readable (the normal production case — the armed
  # instruction file outlives the arm); materialize the b64 payload ONLY as a fallback.
  if [ -n "$INSTR_PATH" ] && [ -f "$INSTR_PATH" ]; then
    INSTR_FILE="$INSTR_PATH"
    PENDING_TMP_INSTR=""
  else
    # A8 M4: the fallback materialization is a STABLE per-served path (.lig-instr-fallback.md),
    # not per-scheduler-PID — the gated child must send the SAME instruction PATH every arm,
    # else the durable row (written at send time with the sent path) is foreign to the next
    # arm and can never ALREADY-match.
    INSTR_FILE=$(INSTR_B64="$INSTR_B64" python3 -c 'import base64,os,sys;sys.stdout.buffer.write(base64.b64decode(os.environ["INSTR_B64"]))' > "$SERVED/.lig-instr-fallback.md" && echo "$SERVED/.lig-instr-fallback.md") || { STATUS="env-error"; break; }
    PENDING_TMP_INSTR="$INSTR_FILE"   # A5 LOW: the EXIT trap removes it even on a mid-attempt death
  fi
  # A8 M2: run the gated child as a backgrounded EXEC — CHILD_PID IS the controller process
  # (directly killable by the handlers), and `wait` IS trap-interruptible (a command
  # substitution defers traps until the child exits, which is exactly the orphan hole).
  CHILD_RC=0
  CHILD_PID=""
  ( exec 42>&-; \
    INSTALL_TEST_MODE="$TEST_MODE" INSTALL_POLL_SECS="$POLL" \
    SET_CONFIRM_POLL_N="${SET_CONFIRM_POLL_N:-}" SET_CONFIRM_POLL_SECS="${SET_CONFIRM_POLL_SECS:-}" \
    exec "$CC" "$SERVED" set --idle-gated "$INSTR_FILE" "$INTERVAL_TOKEN" ) \
    > "$CHILD_OUT_FILE" 2>&1 &
  CHILD_PID=$!
  wait "$CHILD_PID" || CHILD_RC=$?
  CHILD_PID=""
  CHILD_OUT=$(cat "$CHILD_OUT_FILE"); rm -f "$CHILD_OUT_FILE" 2>/dev/null
  rm -f "$SERVED/.lig-instr-fallback.md" 2>/dev/null
  PENDING_TMP_INSTR=""
  # A5/OCR fix 8: record a MEANINGFUL verdict line (SET ok / ALREADY / REFUSED / FATAL), falling
  # back to the final line (the machine token) when no semantic line is present.
  VERDICT_LINE=$(printf '%s' "$CHILD_OUT" | grep -E '^(SET ok:|ALREADY:|REFUSED:|FATAL:)' | tail -n 1)
  [ -n "$VERDICT_LINE" ] || VERDICT_LINE=$(printf '%s' "$CHILD_OUT" | tail -n 1)
  # A5/OCR fix 8: the child prints a machine-readable token `VERDICT: <token>` as its FINAL
  # line (armed/busy-refused/unknown-s2/already/env/refused/no-confirmation) — the scheduler
  # keys on the TOKEN, with the legacy line-matching kept as a fallback for an older child.
  VERDICT_TOKEN=$(printf '%s' "$CHILD_OUT" | sed -n 's/^VERDICT: //p' | tail -n 1)
  # unknown-S2 HOLD (operator directive 2, простой не подтверждён): a non-busy refusal —
  # S1 idle but S2 unknown/probe-failure — is an unknown leg, NOT an agent-running refusal:
  # recorded as a hold, never consumed as an attempt (the loop retries; the receipt stays
  # honest per the decision table). The child prints `S1: <busy|idle>` before the verdict.
  HOLD_REASON=""
  if [ "$CHILD_RC" -eq 3 ] && { [ "$VERDICT_TOKEN" = "unknown-s2" ] \
     || { [ -z "$VERDICT_TOKEN" ] && printf '%s' "$CHILD_OUT" | grep -q '^S1: idle$' \
          && printf '%s' "$CHILD_OUT" | grep -q 'REFUSED: Agent is running'; }; }; then
    HOLD_REASON="held: unknown-S2 (простой не подтверждён)"
    append_hold "$HOLD_REASON"
    ATTEMPT_N=$((ATTEMPT_N - 1))
    slice_sleep "$POLL"
    continue
  fi

  if [ "$CHILD_RC" -eq 0 ]; then
    # A5/OCR fix 3: exit 0 = goal achieved BY CONTRACT (0 ok/ALREADY): SET ok, or ALREADY
    # (a suitable timer already exists — the scheduler must treat it as installed, never
    # env-error). Without ANY recognized success line it stays env-error (contract violation).
    if [ "$VERDICT_TOKEN" = "installed" ] || [ "$VERDICT_TOKEN" = "already" ] \
       || printf '%s' "$CHILD_OUT" | grep -q 'SET ok: durable loop:' \
       || printf '%s' "$CHILD_OUT" | grep -q '^ALREADY:'; then
      STATUS="installed"    # ALREADY is goal achieved too — the attempt verdict_line says WHICH
    else
      STATUS="env-error"      # exit 0 without any success line = controller contract violation
    fi
  elif [ "$CHILD_RC" -eq 3 ]; then
    STATUS="refused-agent-running"
    if printf '%s' "$CHILD_OUT" | grep -q '^ALREADY:'; then STATUS="installed"; fi
  elif [ "$CHILD_RC" -eq 1 ]; then
    # A8 M3: token-keyed — the genuine confirm-budget path exits 1 WITH "VERDICT:
    # no-confirmation"; exit 1 WITHOUT a token is a send fault (exit 1 is unclassified in the
    # controller contract) = env-error, RETRYABLE (the old shape fail-fast broke on it).
    if [ "$VERDICT_TOKEN" = "no-confirmation" ]; then
      STATUS="budget-exhausted"   # child's own confirm budget burnt without a durable row
    else
      STATUS="env-error"
    fi
  else
    STATUS="env-error"
  fi

  append_attempt "$CHILD_RC" "$VERDICT_LINE"

  case "$STATUS" in
    installed) break;;
    refused-agent-running) slice_sleep "$POLL";;   # retry after a NEW idle confirmation (WHAT item 2)
    env-error) slice_sleep "$POLL";;               # A8 M3: RETRYABLE — env faults recover; attempts bound the loop
    *) break;;                                # budget-exhausted: fail-fast, receipt is the verdict
  esac
done

# A6/OCR fix 6: a FAILED final receipt is LOUD — non-zero exit + a line on stderr; the EXIT
# trap fallback then still tries once more (same content). Receipt-written flag disarms the
# EXIT fallback on the success path. The attempts array is materialized ONCE here from the
# JSONL carrier file (B6/OCR fix 3); the file is removed after the receipt lands.
# OCR r5 fix: ATTEMPTS_MAT must STAY ON DISK until a write_receipt attempt SUCCEEDS —
# write_receipt reads the attempts payload BY PATH (json.load(open(...))), so the old
# rm-before-retry fed the EXIT-fallback retry a deleted file (FileNotFoundError => rc 1)
# and the "same content" retry could never succeed. Both rm sites are success-only now;
# a persistently failing writer leaves the tiny mat file behind (receipt dir is broken
# anyway — the LOUD stderr line is the contract there).
# A5/OCR fix 7: abnormal-exit receipt. TERM/HUP/INT write an interrupted receipt (best-effort;
# KILL cannot be trapped — the tmp+rename discipline still guarantees no partial JSON), then
# re-raise. EXIT writes the final receipt ONLY when the normal path somehow didn't (the normal
# path clears this trap-armed flag by exiting 0 AFTER write_receipt).
# A9: the final materialization is fd-written (attempts_now) — a $() capture would ride
# polluted-host stdout noise into write_receipt (json.loads "Expecting value: char 0").
ATTEMPTS_MAT="$SERVED/.lig-attemptsmat.$$"
attempts_now "$ATTEMPTS_MAT" 2>/dev/null || true
[ -s "$ATTEMPTS_MAT" ] || printf '[]' > "$ATTEMPTS_MAT" 2>/dev/null || true
rm -f "$ATTEMPTS_FILE" 2>/dev/null
if write_receipt "$STATUS" "$ATTEMPTS_MAT" "$TEST_MODE"; then
  RECEIPT_WRITTEN=1
  rm -f "$ATTEMPTS_MAT" 2>/dev/null   # OCR r5: rm only on SUCCESS — the fallback retry reads the payload by path
  exit 0
else
  echo "FATAL: cannot write install receipt ($RECEIPT) — scheduler result NOT durable" >&2
  RECEIPT_WRITTEN=1   # the EXIT fallback must not loop on the same failure
  if write_receipt "$STATUS" "$ATTEMPTS_MAT" "$TEST_MODE" >/dev/null 2>&1; then   # OCR r6: errexit-safe shape — a bare failing simple command aborts at this line under set -e
    rm -f "$ATTEMPTS_MAT" 2>/dev/null
  fi
  [ -f "$RECEIPT" ] && exit 0
  exit 1
fi
