#!/bin/bash
# campaign_controller.sh — the ONLY wakeup-timer sender for a campaign chat-kind session; the LIVE /loop surface exclusively
# (/heartbeat and /hb are RETIRED on Hermes 0.23.6, commands.py:382-410). Pins live in <served-dir>/campaign-chat.env: CAMPAIGN_CHAT_ID,
# ORCA_ASAR_DIR, CHAT_SEND_JS, ORCA_USER_DATA_PATH, ORCA_CLI_PATH, ORCA_RUNTIME_ID, HERMES_STATE_DB (+ optional HERMES_CHAT_ID).
# ONE verified profile for EVERYTHING (agent show, send, read): ORCA_USER_DATA_PATH;
# runtime file $ORCA_USER_DATA_PATH/orca-runtime.json. Before ANY send: target == CAMPAIGN_CHAT_ID (chat-send double-checks);
# runtime binding (pinned runtimeId == ORCA_RUNTIME_ID, live pid; `orca agent show` _meta.runtimeId == pinned); sqlite3 +
# python3 present; HERMES_STATE_DB pinned/existing/openable; ALL durable reads READ-ONLY (`file:...?mode=ro`).
# Usage: campaign_controller.sh <served-dir> set <instruction-path> [interval]|status|pause|resume|stop — interval default 30m (tests may pass 1m); non-set -> the literal /loop <cmd>. fd r7: `identity-check` — read-only machine identity verdict (no send, no hermes call).
# Return contract: 0 ok (confirmed; stop confirmed or ALREADY); 3 REFUSED (pin violation, foreign timer, low interval, unusable pin); 1 NO CONFIRMATION (budget burnt); 2 ENVIRONMENT (missing CLI, unusable pins, failed durable read, malformed row, unparsable runtime json).
# set runs as ONE tracked process: pre-checks -> baseline tail -> send -> poll (native candidate + MANDATORY durable all-field verify) until confirmation
# or budget; interval compared NUMERICALLY (loop rows float "1800.0", legacy heartbeat rows int "1800"), status active. FAILED DURABLE READS AND
# MALFORMED PRESENT ROWS ARE ENVIRONMENT (exit 2) EVERYWHERE — never fail-open as absent (that would skip the foreign-timer guard / fake stop ALREADY).
# status settles NATIVE against the pre-send baseline before printing (r5); ROWS come only from durable DB facts (with --forever a loop renders exactly
# like a legacy row, loops.py:422 vs 695); pause/resume tiebreak on loop:<sid> when present, else heartbeat:<sid>, re-checked inline every round (r6:
# exit 2 on read fault). stop is a NO-OP unless a loop row was PRESENT pre-send (r6: ALREADY exits BEFORE the send — the native /loop stop would CLEAR a
# paused legacy heartbeat); with a row: tail is CANDIDATE only, durable absence the MANDATORY tiebreak (re-checked inline, exit 2 on fault): STOP ok.
# r7-r10: single-flight lock + raw-string knob validation + flock-proof ambient-fd auth + lockfile-replacement detection.
set -euo pipefail
SERVED="${1:?usage: campaign_controller.sh <served-dir> set|status|pause|resume|stop [args]}"; CMD="${2:?usage: campaign_controller.sh <served-dir> set|status|pause|resume|stop [args]}"
POLL_N="${SET_CONFIRM_POLL_N:-12}"; POLL_SECS="${SET_CONFIRM_POLL_SECS:-5}"; MIN_INTERVAL_SECS="${LOOPS_MIN_INTERVAL_SECONDS:-30}"

# --- environment pins (exit 2) ------------------------------------------------
command -v sqlite3 >/dev/null 2>&1 || { echo "FATAL: sqlite3 CLI not found"; exit 2; }; command -v python3 >/dev/null 2>&1 || { echo "FATAL: python3 CLI not found"; exit 2; }
# every required pin checked EXPLICITLY (exit 2), never a set -u abort (exit 1); ambient env IRRELEVANT (a leaked pin must not satisfy a deleted pin): unset BEFORE sourcing, re-check after.
ENV_FILE="$SERVED/campaign-chat.env"
# M4 (ocr r4): the trust anchors HERMES_BIN / CAMPAIGN_HERMES_BIN / CAMPAIGN_STATE_PATH /
# INSTALL_TEST_MODE / ARO_RECONCILE_SKIP_CRON / SCHED_TZ must also be unset BEFORE sourcing —
# ambient values must never satisfy or steer a pin (the header invariant); only the served
# env file may set them.
[ -f "$ENV_FILE" ] || { echo "FATAL: campaign-chat.env missing: $ENV_FILE" >&2; exit 2; }; unset CAMPAIGN_CHAT_ID ORCA_ASAR_DIR CHAT_SEND_JS ORCA_USER_DATA_PATH ORCA_CLI_PATH ORCA_RUNTIME_ID HERMES_STATE_DB HERMES_CHAT_ID CAMPAIGN_AUTO_PAUSE_TOKEN CAMPAIGN_HERMES_BIN CAMPAIGN_STATE_PATH INSTALL_TEST_MODE ARO_RECONCILE_SKIP_CRON SCHED_TZ ARO_CAMPAIGN_ID ORCA_SESSION_DB 2>/dev/null || true   # canon-fix: ARO_CAMPAIGN_ID is no longer read anywhere — ambient must never steer the canonical id (campaign_env/CRON_NAME_PREFIX/cron-create resolve from the SERVED CAMPAIGN_ID pin, else CAMPAIGN_CHAT_ID)
# M4 (ocr r4): HERMES_BIN is the sibling ambient leak of CAMPAIGN_HERMES_BIN (the resolution
# below falls back to it) — unset so a stale ambient binary can never be executed.
unset HERMES_BIN 2>/dev/null || true
. "$ENV_FILE" || { echo "FATAL: cannot source $ENV_FILE (missing/malformed/bad quoting — ENVIRONMENT, not a fall-through to empty pins)"; exit 2; }
for pin in CAMPAIGN_CHAT_ID ORCA_ASAR_DIR CHAT_SEND_JS ORCA_USER_DATA_PATH ORCA_CLI_PATH ORCA_RUNTIME_ID HERMES_STATE_DB; do [ -n "${!pin:-}" ] || { echo "FATAL: required pin $pin is unset/empty"; exit 2; }; done
# canon-fix: ONE canonical campaign id, resolved ONCE here, consumed EVERYWHERE (identity gate,
# CRON_NAME_PREFIX, cron prompt text, ownership-stamp comparison, cron cleanup): 1) the served
# CAMPAIGN_ID pin (the templates' canonical case) when present and non-empty; 2) else the served
# CAMPAIGN_CHAT_ID pin (stable, unique, itself mandatory). NO literal 'aro' fallback: a literal
# made EVERY non-aro campaign refuse on reconcile, share the `aro-aro-` cron prefix (create/
# delete collisions across campaigns) and carry a cron prompt id that the tick's cron-surface
# identity check identity-refuses (dead cron wake). ARO_CAMPAIGN_ID is NOT read at all (it is
# unset with the other ambient trust anchors above and never consumed).
case "${CAMPAIGN_ID:-}" in "") CANON_ID="$CAMPAIGN_CHAT_ID";; *) CANON_ID="$CAMPAIGN_ID";; esac
case "$CANON_ID" in *[!A-Za-z0-9_-]*) echo "REFUSED: canonical campaign id outside [A-Za-z0-9_-]+: $CANON_ID"; exit 3;; esac
[ -f "$HERMES_STATE_DB" ] || { echo "FATAL: HERMES_STATE_DB not pinned or missing"; exit 2; }
sqlite3 "file:${HERMES_STATE_DB}?mode=ro" "SELECT count(*) FROM sqlite_master;" >/dev/null 2>&1 || { echo "FATAL: HERMES_STATE_DB is not an openable sqlite database"; exit 2; }

# r7 M1 SINGLE-FLIGHT (r8/r9 redesign, NO wrapper process): python opens+flocks <served>/controller.lock LOCK_EX|LOCK_NB (held -> FATAL
# "another controller invocation holds" exit 2), writes ITS PID as the lock claim, hardlinks side-car <lock>.claim (same inode), dup2's the fd
# to FIXED 42, sets CONTROLLER_LOCK_FD=42 and os.execv's the controller back — the fd survives exec (inheritable BEFORE flock, verified), so ONE
# process holds the lock its whole life: TERM to the controller pid kills the lock holder itself (RB1+RB2 root cause gone); send child + watchdog
# get 42 closed. r9/r10 RH1: the inner pass AUTHENTICATES the ambient fd — fresh-open flock PROBE must BLOCK (a live held lock exists), then
# flock(fdn) must SUCCEED (the inherited fd ITSELF holds via the gate OFD — idempotent; a seeded claim+inode fake conflicts), claim pid == $$, fstat
# dev/ino match — else FATAL exit 2. r9 RL48 (+r10 T2: EPERM means the claim pid is ALIVE): a fresh lockfile whose .claim side-car names a LIVE pid
# on a DIFFERENT inode means the old holder still flocks a replaced file -> FATAL exit 2. WHY: two overlapping stops could both see loop=active and
# both send — the loser falls through to the heartbeat handler and CLEARS a paused legacy heartbeat (R6-1 loss). BEFORE any state read.
# r7fix2 (ocr MEDIUM): identity-check is EXEMPT — it performs NO sends, NO durable writes, NO
# cron/pause mutations, so a single-flight claim ON its behalf would itself be the served-dir
# write its "READ-ONLY … NO writes" contract forbids (O_RDWR|O_CREAT + pid claim + .claim
# side-car exit 2 on a read-only served dir). A verdict command observes in-flight state fine
# (fail-closed verdicts unchanged) and cannot race a mutating command's row decision, so the
# exemption is sound; the claim still serializes EVERY mutating command byte-identically and
# the inner pass still authenticates the ambient fd for every class that took the claim. If
# identity-check ever grows a send or a mutation, this exemption MUST be re-evaluated.
if [ "$CMD" != "identity-check" ] && [ -z "${CONTROLLER_LOCK_FD:-}" ]; then  # r7fix2: the verdict skips the claim entirely (see above); every mutating command takes it unchanged
  exec python3 -c 'import fcntl, os, signal, sys
lp, argv = sys.argv[1], sys.argv[2:]
try:
    fd = os.open(lp, os.O_RDWR | os.O_CREAT, 0o600); os.set_inheritable(fd, True)
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except (BlockingIOError, FileNotFoundError) as e:
    print(f"FATAL: {e.strerror}: {lp} — another controller invocation holds it" if isinstance(e, BlockingIOError) else f"FATAL: cannot lock {lp} (served dir missing?)", file=sys.stderr); sys.exit(2)
st = os.fstat(fd)
try: oldi = (lambda o: (o.st_dev, o.st_ino))(os.stat(lp + ".claim"))
except OSError: oldi = None
if oldi and oldi != (st.st_dev, st.st_ino):  # r9 RL48: replaced while the old holder still flocks the dead inode
    claim = open(lp + ".claim").read().strip()
    # r9 T2: EPERM means the claim pid EXISTS (live foreign holder) — only ESRCH proves it dead
    try:
        os.kill(int(claim), 0); alive = True
    except ProcessLookupError: alive = False
    except PermissionError: alive = True
    except (ValueError, OSError): alive = False
    if alive:
        print(f"FATAL: lockfile at {lp} was replaced while live holder pid {claim} still holds the old inode", file=sys.stderr); sys.exit(2)
os.truncate(fd, 0); os.write(fd, str(os.getpid()).encode())  # claim for the next acquirer / inner-pass check
with __import__("contextlib").suppress(FileNotFoundError): os.unlink(lp + ".claim")
os.link(lp, lp + ".claim")  # side-car: the claim survives a mid-run delete+recreate of the lockfile
os.dup2(fd, 42); os.close(fd)  # FIXED fd 42: the send child + watchdog get it CLOSED (fd 42 must not hold the lock past the run)
os.environ["CONTROLLER_LOCK_FD"] = "42"
# aro t1 (a8m2 orphan class): the scheduler launches the gated child through an async-subshell
# exec chain, so the payload INHERITS SIG_IGN for SIGTERM (bash sets TERM to ignore in
# job-control-less async subshells; execv preserves it; POSIX forbids a non-interactive shell
# from resetting an inherited ignore). Result: a kill -TERM CHILD from the scheduler is a
# permanent no-op against the gated controller and its descendants — the orphaned in-flight
# child class that a8m2 guards. Fix at the ONE reset-capable point in the chain: this python
# (its signal() call overrides an inherited ignore); SIG_DFL survives the execv, so the pass-2
# bash — and every subsequent send child — is TERM-able again.
# M1 (ocr r3): job-control-less async children get SIGINT AND SIGQUIT set to SIG_IGN too —
# without the same reset the H1 INT trap is a silent no-op on exactly the scheduler
# path (ignores inherited on shell entry cannot be trapped or reset). HUP is NOT set to _IGN
# by async bash (default TERM-able), so it needs no reset.
for s in (signal.SIGTERM, signal.SIGINT, signal.SIGQUIT):
    signal.signal(s, signal.SIG_DFL)
os.execv(argv[0], argv)' "$SERVED/controller.lock" "$0" "$@"
fi
trap 'rm -f "$SERVED/controller.lock.claim" 2>/dev/null' EXIT  # holder cleanup (stale side-car after SIGKILL: pid-liveness check handles it)
# aro t1 (a8m2 orphan class): the scheduler's best-effort `pkill -TERM/-KILL -P CHILD_PID` sweep
# cannot reach this controller's children reliably (the handler's CHILD_PID can reference a
# re-parented/entangled pid on macOS, and by its -KILL sweep the descendants are already
# re-parented to the tool reaper). OWN the cleanup: on TERM/INT/HUP the controller kills its own
# send child + watchdog BEFORE dying — the scheduler's kill -TERM CHILD then collapses the whole
# subtree deterministically. (SIGKILL of the controller leaves the watchdog's own budget + PPID
# checks as the backstop.)
# H1 (ocr r2): bash RESUMES after a trapped handler — the old shared handler only killed the
# children and the controller CONTINUED (it could still send/ledger/verdict after a TERM, and
# INT/HUP never terminated at all). Per-signal traps end with an explicit exit $((128+N)).
# M5 (ocr r4): a signal mid-send must leave a TERMINAL ledger verdict, not a dangling
# 'attempted' (dir 24 audit trail) — LEDGER is set only after the ledger-append point, hence
# the -n guard; patch_ledger failures never mask the signal's own exit code.
trap 'kill -TERM "${SEND_PID:-}" "${WATCHDOG_PID:-}" 2>/dev/null || true; [ -n "${LEDGER:-}" ] && patch_ledger "signal-terminated" 2>/dev/null || true; rm -f "$SERVED/controller.lock.claim" 2>/dev/null || true; exit 143' TERM
trap 'kill -TERM "${SEND_PID:-}" "${WATCHDOG_PID:-}" 2>/dev/null || true; [ -n "${LEDGER:-}" ] && patch_ledger "signal-terminated" 2>/dev/null || true; rm -f "$SERVED/controller.lock.claim" 2>/dev/null || true; exit 130' INT
trap 'kill -TERM "${SEND_PID:-}" "${WATCHDOG_PID:-}" 2>/dev/null || true; [ -n "${LEDGER:-}" ] && patch_ledger "signal-terminated" 2>/dev/null || true; rm -f "$SERVED/controller.lock.claim" 2>/dev/null || true; exit 129' HUP
# inner pass: the ambient fd must prove it IS this run's held lock (r9 RH1)
# r7fix2: the ambient-fd auth authenticates the single-flight claim's exec-passed fd — a path
# identity-check never takes (no claim, no exec), so the verdict command skips this block too;
# every mutating command authenticates exactly as before.
if [ "$CMD" != "identity-check" ]; then
python3 -c 'import os, sys, fcntl
lp, fdn, mypid = sys.argv[1], int(os.environ.get("CONTROLLER_LOCK_FD", "")), sys.argv[2]
fresh = os.open(lp, os.O_RDONLY)
try: fcntl.flock(fresh, fcntl.LOCK_EX | fcntl.LOCK_NB); sys.exit(4)  # nobody holds the lock -> the ambient fd proves nothing (open-but-unlocked fake, dead holder)
except BlockingIOError: os.close(fresh)  # a live lock exists — now prove MY fd holds it
try: fcntl.flock(fdn, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError: sys.exit(4)  # inherited-fd flock CONFLICTS -> it does not hold (r10 T1: seeded claim+inode fake; only the gate OFD flock is idempotent)
try: st = os.fstat(fdn); want = os.stat(lp)
except OSError: sys.exit(3)
if (st.st_dev, st.st_ino) != (want.st_dev, want.st_ino) or open(lp).read().strip() != mypid: sys.exit(4)' "$SERVED/controller.lock" "$$" || AUTHRC=$?
AUTHRC=${AUTHRC:-0}
case "$AUTHRC" in
  0) ;;
  3) echo "FATAL: CONTROLLER_LOCK_FD=$CONTROLLER_LOCK_FD does not authenticate as $SERVED/controller.lock" >&2; exit 2;;
  4) echo "FATAL: CONTROLLER_LOCK_FD=$CONTROLLER_LOCK_FD does not hold the lock (ambient fake fd)" >&2; exit 2;;
  *) echo "FATAL: lock fd authentication failed (rc $AUTHRC)" >&2; exit 2;;
esac; unset CONTROLLER_LOCK_FD  # single process from here (fd var would leak into children)
fi  # r7fix2: end of the non-verdict-only lock machinery (claim gate at the top, auth gate here — mutating commands take both unchanged)

# --- chat-id + runtime binding verification (every invocation, ONE profile) ---
LIVE_RT="$ORCA_USER_DATA_PATH/orca-runtime.json"
[ -f "$LIVE_RT" ] || { echo "FATAL: runtime file missing: $LIVE_RT"; exit 2; }
# path rides argv (sys.argv[1]) — profile dir may contain metacharacters; unparsable runtime json is ENVIRONMENT (exit 2), never fall-through REFUSED (exit 3). kill -0 conflates EPERM with dead: decide via the ps rule (ps Orca-ish = alive-foreign EPERM).
if ! LRID=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["runtimeId"])' "$LIVE_RT") \
  || ! LRPID=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["pid"])' "$LIVE_RT"); then echo "FATAL: unparsable runtime file $LIVE_RT (missing/invalid runtimeId/pid)"; exit 2; fi
if ! kill -0 "$LRPID" 2>/dev/null; then
  ps -ww -p "$LRPID" -o command= 2>/dev/null | grep -q 'Orca\.app' && { echo "FATAL: pinned-profile runtime pid $LRPID not signalable (EPERM, foreign owner)" >&2; exit 2; }
  echo "REFUSED: pinned-profile runtime pid $LRPID is dead"; exit 3
fi
[ "$LRID" = "$ORCA_RUNTIME_ID" ] || { echo "REFUSED: pinned runtime $ORCA_RUNTIME_ID != live $LRID"; exit 3; }
# t1-fix (defect: runtimeid_pipefail_refusal_20261217.md): the REAL `orca agent show` answers
# a provider-id addressing error with rc=1 and an ok:false ERROR envelope that STILL carries
# _meta.runtimeId (the pinned runtime answered). The IDENTITY EVIDENCE is the PARSED
# _meta.runtimeId == $ORCA_RUNTIME_ID from a valid JSON body — the CLI's exit code and the
# envelope's ok flag must NOT veto it (the former `ok:false -> REFUSED` classification
# reproduced the live refusal: SHOW=[] MISMATCH rc 3 on every reconcile tick). Two-stage
# capture (mirror s2_idle): stdout is captured regardless of rc, then parsed; the decision
# uses ONLY the parsed value. Gate NOT weakened, fail-closed preserved: empty/absent/NULL
# runtimeId, unparsable output, or a runtimeId != pin -> REFUSED 3 exactly as before.
SHOW_RAW=$( ( exec 42>&-; ORCA_USER_DATA_PATH="$ORCA_USER_DATA_PATH" "$ORCA_CLI_PATH" agent show "$CAMPAIGN_CHAT_ID" --json 2>/dev/null ) ) || SHOW=""
SHOW=$(printf '%s' "$SHOW_RAW" | python3 -c '
import sys, json
try: d = json.load(sys.stdin)
except Exception: raise SystemExit(2)   # unparsable/empty = unconfirmed (fail-closed)
meta = d.get("_meta") or (d.get("result") or {}).get("_meta") or {}
rid = meta.get("runtimeId", "")
print("" if rid is None else str(rid))  # null = no evidence = unconfirmed (fail-closed)
') || SHOW=""
case "$SHOW" in
  "")
    # Non-gating diagnostic: surface the envelope's own error fields on STDERR so an
    # incident sees the provider's reason (e.g. agent_provider_id + the "address as
    # orca_session_id:<uuid>" hint) — the gate still decides ONLY on the parsed runtimeId
    # (refusal unchanged), and stdout stays clean for the command substitution.
    printf '%s' "$SHOW_RAW" | python3 -c '
import sys, json
try: d = json.load(sys.stdin)
except Exception: sys.exit(0)           # unparsable/empty: nothing more to say
err = d.get("error") if isinstance(d.get("error"), dict) else {}
code, msg = err.get("code"), err.get("message")
if code or msg: print("DIAG (non-gating) envelope error: %s %s" % (code, msg))' >&2 || true
    echo "REFUSED: chat $CAMPAIGN_CHAT_ID identity UNREADABLE (orca agent show gave no parsable runtimeId)"; exit 3;;
  *)
    [ "$SHOW" = "$ORCA_RUNTIME_ID" ] || { echo "REFUSED: chat $CAMPAIGN_CHAT_ID runtimeId ($SHOW) != pinned $ORCA_RUNTIME_ID"; exit 3; } ;;
esac

# --- durable helpers (READ-ONLY state db; sessions resolve by BOUND sqlite3 .param lookup, charset-guarded first) ---
# RESOLUTION_PIN: lookups key on sessions.chat_id — CAMPAIGN_CHAT_ID on gateway-routed chats; ACP-bridged chats use the gateway's OWN local-… id (HERMES_CHAT_ID).
RESOLUTION_CHAT_ID="${HERMES_CHAT_ID:-$CAMPAIGN_CHAT_ID}"
case "$RESOLUTION_CHAT_ID" in *[!A-Za-z0-9_-]*|"") echo "REFUSED: resolution chat id outside [A-Za-z0-9_-]+"; exit 3;; esac
# fd r6 NO-BYPASS (operator rule): a BRIDGE SHAPE — the resolution pin differs from the
# campaign pin (HERMES_CHAT_ID pinned to a different id) — is legitimate ONLY with a
# provisioned_pair.json (its G1-G3 gate runs below, right after the durable resolution).
# The legacy fallback stays EXACTLY the single-id gateway-routed shape (resolution ==
# CAMPAIGN_CHAT_ID): those dirs keep today's behavior byte-identical, no new refusals.
if [ -n "${HERMES_CHAT_ID:-}" ] && [ "$RESOLUTION_CHAT_ID" != "$CAMPAIGN_CHAT_ID" ] && [ ! -f "$SERVED/provisioned_pair.json" ]; then
  echo "REFUSED: bridge shape (resolution $RESOLUTION_CHAT_ID != campaign pin $CAMPAIGN_CHAT_ID) without provisioned_pair.json — no send, no write"; exit 3
fi
resolve_session_id() {  # assignment SPLIT from local (local out=$(...) masks the sqlite3 exit — same trap as meta_value)
  local out
  out=$(printf ".param init\n.param set :chat '%s'\nSELECT id FROM sessions WHERE chat_id = :chat ORDER BY started_at DESC LIMIT 1;\n" "$RESOLUTION_CHAT_ID" \
    | sqlite3 "file:${HERMES_STATE_DB}?mode=ro" 2>/dev/null) \
    || { echo "FATAL: session lookup failed (state db busy/locked/corrupt)" >&2; exit 2; }
  printf '%s' "$out" | tail -n 1
}
SESSION_ID=$(resolve_session_id)
# a DB-supplied id outside [A-Za-z0-9_-]+ is second-order injection — refuse (it keys every durable WHERE); the refusal names the id ACTUALLY searched.
case "$SESSION_ID" in *[!A-Za-z0-9_-]*) echo "REFUSED: resolved session id outside [A-Za-z0-9_-]+"; exit 3;; esac
[ -n "$SESSION_ID" ] || { echo "REFUSED: no session row resolves chat_id $RESOLUTION_CHAT_ID"; exit 3; }

# --- fd r6 same-chat provisioned-pair gate (G1/G2/G3) ----------------------------
# When <served>/provisioned_pair.json exists, BOTH ids are re-verified against LIVE
# independent state BEFORE any mutation/send (F_D_samechat_ADDENDUM; authoritative chain
# verified live 2026-12-19: orca agent_session_records.adopted_native_id (generated,
# read here read-only) == gateway sessions.chat_id == route_chat_id). A cross-chat forgery
# route(A)+send(B) fails structurally: B's orca record carries B's OWN gateway chat, never
# A. Fail-closed (REFUSED exit 2/3, ZERO writes) on absence/mismatch/ambiguity — fail-soft
# (L2) is NOT permitted here: a missing record ends availability, not correctness.
# Legacy dirs WITHOUT the pair file never reach this block (backward compat, base contract).
ORCA_SESSION_DB="${ORCA_SESSION_DB:-$HOME/Library/Application Support/orca/agent-session-domain.db}"   # served-pin optional (ORCA_SESSION_DB in campaign-chat.env, M4 hygiene: ambient unset before source); default = the live orca store
pair_gate() {  # pair_gate <pair_json_path> -> sets PAIR_ROUTE_ID; 0 = verified, else FATAL(exit 2)/REFUSED(exit 3)
  local pf="$1" route="" send="" pair_json="" n probe obs_sid obs_row rrow grow prow
  PAIR_ROUTE_ID=""
  printf -v pair_json '%s' "$(cat "$pf" 2>/dev/null)" || { echo "FATAL: pair file unreadable: $pf" >&2; return 2; }
  [ -n "$pair_json" ] || { echo "FATAL: pair file empty: $pf" >&2; return 2; }
  route=$(printf '%s' "$pair_json" | python3 -c 'import sys,json
try: print(str(json.load(sys.stdin).get("route_chat_id") or ""))
except Exception: raise SystemExit(1)') || { echo "REFUSED: provisioned_pair.json malformed (route_chat_id unreadable)"; return 3; }
  send=$(printf '%s' "$pair_json" | python3 -c 'import sys,json
try: print(str(json.load(sys.stdin).get("send_chat_id") or ""))
except Exception: raise SystemExit(1)') || { echo "REFUSED: provisioned_pair.json malformed (send_chat_id unreadable)"; return 3; }
  case "$route" in *[!A-Za-z0-9_-]*|"") echo "REFUSED: pair route_chat_id outside [A-Za-z0-9_-]+"; return 3;; esac
  case "$send"  in *[!A-Za-z0-9_-]*|"") echo "REFUSED: pair send_chat_id outside [A-Za-z0-9_-]+"; return 3;; esac
  # consistency: the pair must agree with the pins it claims to describe (T4).
  [ "$route" = "$RESOLUTION_CHAT_ID" ] || { echo "REFUSED: pair route_chat_id $route != resolution pin $RESOLUTION_CHAT_ID"; return 3; }
  [ "$send" = "$CAMPAIGN_CHAT_ID" ] || { echo "REFUSED: pair send_chat_id $send != campaign pin $CAMPAIGN_CHAT_ID"; return 3; }
  # G2 route: the gateway sessions row for the route id MUST exist (read-only).
  local grow n
  grow=$(printf ".param init\n.param set :chat '%s'\nSELECT id FROM sessions WHERE chat_id = :chat ORDER BY started_at DESC LIMIT 1;\n" "$route" \
    | sqlite3 "file:${HERMES_STATE_DB}?mode=ro" 2>/dev/null) \
    || { echo "FATAL: pair gate: gateway sessions read failed" >&2; return 2; }
  case "$grow" in *[!A-Za-z0-9_-]*|"") echo "REFUSED: pair gate: no gateway sessions row resolves route_chat_id $route (T2: the pair cannot outlive its state)"; return 3;; esac
  # G1 send: the SEND side of the chain is the observed orca record ADOPTING the route
  # (generated adopted_native_id == route; the record's session_id is the wrapper session
  # bound to the addressed send target). Single-id pair (send == route, L1): the chain
  # degenerates to the gateway-row equality G2 already verified — no orca record involved,
  # nothing to forge there.
  local probe=""
  probe=$(printf '%s' "$pair_json" | python3 -c 'import sys,json
try:
    o=json.load(sys.stdin).get("provenance",{}).get("send_probe",{}) or {}
    print(str(o.get("session_id") or ""))
except Exception: raise SystemExit(1)') || { echo "REFUSED: provisioned_pair.json malformed (provenance.send_probe unreadable)"; return 3; }
  case "$probe" in *[!0-9A-Za-z_-]*|"") echo "REFUSED: pair gate: provenance.send_probe.session_id malformed/absent — provisioning did not observe the send session"; return 3;; esac
  if [ "$send" != "$route" ]; then
    [ -f "$ORCA_SESSION_DB" ] || { echo "FATAL: pair gate: orca session db missing: $ORCA_SESSION_DB" >&2; return 2; }
    n=$(printf ".param init\n.param set :sid '%s'\n.param set :route '%s'\nSELECT count(*) FROM agent_session_records WHERE session_id = :sid AND adopted_native_id = :route;\n" "$probe" "$route" \
      | sqlite3 "file:${ORCA_SESSION_DB}?mode=ro" 2>/dev/null) \
      || { echo "FATAL: pair gate: orca agent_session_records read failed" >&2; return 2; }
    case "$n" in 1) ;; 0) echo "REFUSED: pair gate: orca session $probe does not adopt route $route — the same-chat chain does not close (route(A)+send(B) forgery fails here; L2 fail-closed)"; return 3;; *) echo "REFUSED: pair gate: ambiguous same-chat chain for route $route ($n records adopt it)"; return 3;; esac
  fi
  # G3 provenance: the pair's recorded observations must still match live state. The
  # closure fact (probe record adopts route) was re-verified DIRECTLY above; what remains
  # is the recorded SURFACE of the gateway observation: its row id, still bound to the
  # route chat. A mismatch/absence is a lie between provisioning time and now -> REFUSED.
  local obs_sid obs_row prow
  prow=$(printf '%s' "$pair_json" | python3 -c 'import sys,json
try:
    o=json.load(sys.stdin).get("provenance",{}).get("gateway_row_seen",{}) or {}
    print(str(o.get("chat_id") or "")); print(str(o.get("session_id") or ""))
except Exception: raise SystemExit(1)') || { echo "REFUSED: provisioned_pair.json malformed (provenance.gateway_row_seen unreadable)"; return 3; }
  obs_sid=$(printf '%s\n' "$prow" | sed -n 1p); obs_row=$(printf '%s\n' "$prow" | sed -n 2p)
  case "$obs_sid" in "$route") ;; *) echo "REFUSED: pair gate: provenance gateway row chat_id '$obs_sid' != route_chat_id $route"; return 3;; esac
  case "$obs_row" in *[!A-Za-z0-9_-]*|"") echo "REFUSED: pair gate: provenance gateway session_id malformed"; return 3;; esac
  local rrow
  rrow=$(printf ".param init\n.param set :sid '%s'\n.param set :chat '%s'\nSELECT count(*) FROM sessions WHERE id = :sid AND chat_id = :chat;\n" "$obs_row" "$route" \
    | sqlite3 "file:${HERMES_STATE_DB}?mode=ro" 2>/dev/null) \
    || { echo "FATAL: pair gate: gateway sessions row re-verify failed" >&2; return 2; }
  [ "$rrow" = "1" ] || { echo "REFUSED: pair gate: provenance gateway row (session $obs_row) no longer matches live state"; return 3; }
  PAIR_ROUTE_ID="$route"
  return 0
}
if [ -f "$SERVED/provisioned_pair.json" ]; then
  PAIR_ROUTE_ID=""
  PGRC=0; pair_gate "$SERVED/provisioned_pair.json" || PGRC=$?
  [ "$PGRC" = 2 ] && { echo "FATAL: provisioned_pair verification fault — fail-closed, no send, no write" >&2; exit 2; }
  [ "$PGRC" = 0 ] || { echo "VERDICT: pair_refused"; exit 3; }
  echo "PAIR: verified (route $PAIR_ROUTE_ID = send $CAMPAIGN_CHAT_ID, same-chat closure ok)"
fi

# --- fd r7 FD-BRIDGE-IDENTITY: pair-bound row ownership ---------------------------
# After PAIR verified (G1-G3 green above), the route-keyed loop/heartbeat row is the
# campaign's OWN for EVERY consumer that classifies or keys rows by session id
# (reconcile foreign check, set foreign-row refusal, pause, status ROWS, restore, stop).
# The sessions lookups run against RESOLUTION_CHAT_ID (= the verified pair route on a
# bridge), so row state_meta keys resolve under loop:<route-session>; a row stamped with
# route.chat_id == the verified route is the same-chat pair-bound row — OWN, not foreign.
# WITHOUT a verified pair, ownership stays the legacy single-pin rule, byte-identical:
# F4 refusals remain for genuinely foreign rows, bridge-without-pair keeps refusing at
# identity, single-id gateway-routed chats never consult any of this.
row_ownership_chat_id() {  # -> the chat id a route.chat_id-bearing row is OWN for ("" = none)
  if [ -n "${PAIR_ROUTE_ID:-}" ]; then printf '%s' "$PAIR_ROUTE_ID"
  else printf '%s' "$OWN_CHAT_ID"; fi
}
row_is_pair_bound_own() {  # row_is_pair_bound_own <row_route_chat_id> -> 0 iff pair-bound OWN
  [ -n "${PAIR_ROUTE_ID:-}" ] || return 1
  [ -n "$1" ] || return 1
  [ "$1" = "$PAIR_ROUTE_ID" ] || return 1   # the row must be stamped with THE verified route itself
  return 0
}

# `identity-check` (fd r7): READ-ONLY machine verdict on the surface identity binding —
# the SAME gate code set/reconcile run (runtime pins + orca show + bridge/pair gates
# above; ZERO duplicated logic), NO writes, NO send, NO hermes/node invocation. Verdicts:
#   IDENTITY: ok (pair-bound surface route <route> = send <send>)  exit 0 — a VERIFIED
#     pair binds the surface (this bridge shape's route id == the send pin);
#   IDENTITY: none                                                 exit 0 — the
#     single-id gateway-routed shape (resolution == campaign pin; no pair needed);
#   IDENTITY: refused …                                            exit 3 — bridge
#     shape without/bad pair: the exact verdicts set/reconcile produce at identity
#     (VERDICT pair_refused + the gate's own refusal reason).
if [ "$CMD" = "identity-check" ]; then
  if [ -z "${HERMES_CHAT_ID:-}" ] || [ "$RESOLUTION_CHAT_ID" = "$CAMPAIGN_CHAT_ID" ]; then
    echo "IDENTITY: none"; exit 0
  fi
  if [ -n "${PAIR_ROUTE_ID:-}" ]; then
    echo "IDENTITY: ok (pair-bound surface route $PAIR_ROUTE_ID = send $CAMPAIGN_CHAT_ID)"; exit 0
  fi
  echo "VERDICT: pair_refused"
  echo "IDENTITY: refused: bridge shape resolution $RESOLUTION_CHAT_ID != campaign pin $CAMPAIGN_CHAT_ID without a verified provisioned_pair.json — the set/reconcile identity verdict"; exit 3
fi

# meta_value: sqlite3 FAILURE (SQLITE_BUSY on concurrent gateway commits, lock, corruption) exits 2 — a failed read NEVER fails open as "absent" (would skip the foreign-timer guard / fake stop ALREADY); key bound via .param.
meta_value() {  # meta_value <key> -> raw value or ""
  local out  # NOTE: assignment stays split from local (local out=$(...) masks the pipeline exit)
  out=$(printf ".param init\n.param set :k '%s'\nSELECT value FROM state_meta WHERE key = :k;\n" "$1" \
    | sqlite3 "file:${HERMES_STATE_DB}?mode=ro" 2>/dev/null) \
    || { echo "FATAL: durable read failed (state db busy/locked/corrupt) while reading $1" >&2; exit 2; }
  printf '%s' "$out"
}

json_field() {  # json_field <json> <field> -> value; rc 1 = parse FAILURE (malformed row — ENVIRONMENT exit 2 at every caller, never absent)
  printf '%s' "$1" | python3 -c 'import sys,json
try: d=json.loads(sys.stdin.read()); v=d.get(sys.argv[1]); print("" if v is None else v)
except Exception: raise SystemExit(1)' "$2"
}

# row_state <prefix> -> "active"|"paused"|"absent". meta_value's exit-2 dies only its $() subshell — re-check the capture; malformed PRESENT row is exit 2, never absent.
row_state() {
  local raw st; raw=$(meta_value "$1:$SESSION_ID") || exit 2
  [ -n "$raw" ] || { echo "absent"; return; }
  st=$(json_field "$raw" status) || { echo "FATAL: malformed durable row for $1:$SESSION_ID (json unparsable)" >&2; exit 2; }
  case "$st" in active|paused) echo "$st";; *) echo "absent";; esac
}

numeric_eq() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a+0 == b+0) }'; }  # equal as numbers (float "1800.0" vs int "1800")
# ocr r2 low: ONE interval parser — the ~15-line python block existed verbatim in three places
# (cmd_reconcile, the set dispatch, the post-dispatch guard); a drift between them would make the
# classifier and the confirmation poll disagree on what interval a send carries.
parse_interval_secs() {  # parse_interval_secs <token> -> seconds (stdout); "BAD" when unusable
  INTERVAL="$1" python3 -c '
import os, re
tok = os.environ["INTERVAL"].strip()
m = re.fullmatch(r"(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?", tok)
h, mnt, s = (int(g) if g else 0 for g in m.groups()) if m and any(m.groups()) else (None, None, None)
if h is None:
    u = {"s": 1, "m": 60, "h": 3600}.get(tok[-1:].lower())
    try: secs = int(float(tok[:-1]) * u) if u and float(tok[:-1]) > 0 else None
    except (ValueError, TypeError): secs = None
else: secs = h * 3600 + mnt * 60 + s
print(secs if secs else "BAD")'
}

# check_loop_row <prompt-exact> <interval> <status> -> 0 iff the loop:<sid> row carries ALL fields: prompt EQUALITY (a strict prefix must not own-match), numeric interval, status. Failed read / malformed row -> 2.
check_loop_row() {
  local raw prompt interval st
  raw=$(meta_value "loop:$SESSION_ID") || exit 2
  [ -n "$raw" ] || return 1
  if ! prompt=$(json_field "$raw" prompt) || ! interval=$(json_field "$raw" interval_seconds) || ! st=$(json_field "$raw" status); then echo "FATAL: malformed durable loop row for $SESSION_ID (json unparsable)" >&2; exit 2; fi
  [ -n "$prompt" ] && [ -n "$interval" ] && [ -n "$st" ] && [ "$prompt" = "$1" ] && numeric_eq "$interval" "$2" && [ "$st" = "$3" ]
}

read_tail() {  # last entry text of the pinned chat ("" on failure); subshell closes fd 42 (a read orphan must never hold the lock past the run)
  ( exec 42>&-; ORCA_USER_DATA_PATH="$ORCA_USER_DATA_PATH" "$ORCA_CLI_PATH" agent read "$CAMPAIGN_CHAT_ID" --json 2>/dev/null \
    | python3 -c 'import sys,json;d=json.load(sys.stdin);e=d.get("result",d).get("entries",[]);print(e[-1].get("text","") if e else "")' \
    || true )
}
# --- lig t1 idle decision table (BINDING, operator directive 2) -----------------
# S1 = session_turn_leases row (mode=ro) keyed by the resolved SESSION_ID; S2 = Orca
# cross-check. Unexpired S1 ⇒ BUSY; S1 idle + S2 activity ⇒ BUSY; S1 idle + S2
# unknown/probe-failure ⇒ NOT idle — hold, no send (простой не подтверждён); S1 read
# failure ⇒ exit 2. IDLE needs POSITIVE confirmation from BOTH legs: lease absent/
# expired AND (places[].state == done AND no unsettled journal items AND latest
# kind='turn' row completed/interrupted). Anything else on S2 = unknown = hold.
lease_state() {  # lease_state <session_id> -> "busy"|"idle" (S1); 2 = read failure/malformed shape
  local out
  out=$(printf ".param init\n.param set :sid '%s'\nSELECT expires_at FROM session_turn_leases WHERE conversation_id = :sid;\n" "$1" \
    | sqlite3 "file:${HERMES_STATE_DB}?mode=ro" 2>/dev/null) \
    || { echo "FATAL: lease read failed (state db busy/locked/corrupt or table missing)" >&2; return 2; }
  # A6/OCR LOW: a NULL expires_at or MULTIPLE lease rows are malformed shapes — fail-closed
  # exit 2 (never an awk crash misread as idle, never an arbitrary row winning).
  [ -z "$out" ] && { echo "idle"; return; }                        # no row = released at turn end
  case "$out" in
    *$'\n'*) echo "FATAL: malformed lease shape (multiple rows for $1)" >&2; return 2;;
    ""|*[!0-9.eE+-]*) echo "FATAL: malformed lease shape (expires_at not numeric/NULL: '$out')" >&2; return 2;;
  esac
  if awk -v e="$out" -v n="$(python3 -c 'import time;print(time.time())')" 'BEGIN { exit !(e+0 > n+0) }'; then
    echo "busy"
  else
    echo "idle"                                                    # expired row = stale until reclaimed
  fi
}
# s2_idle -> 0 only on POSITIVE idle confirmation; 1 = busy/unknown/probe failure (hold).
# lig t1 A12 (live-shape fix): the REAL `orca agent show` on this host is the ENVELOPE shape —
# _meta sits at the TOP level (d["_meta"]), places carry NO runtimeId at all, and there is NO
# journal key (no unsettled_items, no latest_turn_lifecycle). The parser must not require
# result._meta (exit 2 hold on an idle chat). Binding semantics unchanged: IDLE = POSITIVE
# confirmation from BOTH legs = all places done AND no unsettled turn work; anything unreadable
# = NOT idle = hold (fail-closed preserved — never weakened).
s2_idle() {
  local raw st
  raw=$( ( exec 42>&-; ORCA_USER_DATA_PATH="$ORCA_USER_DATA_PATH" "$ORCA_CLI_PATH" agent show "$CAMPAIGN_CHAT_ID" --json 2>/dev/null ) ) || return 1
  st=$(printf '%s' "$raw" | ORCA_RUNTIME_ID="$ORCA_RUNTIME_ID" python3 -c '
import sys, json, os
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(2)
# runtimeId pin: the ENVELOPE _meta (live shape). Older shapes kept result._meta as fallback.
# Missing envelope runtimeId (either location) = exit 2 = unknown = hold.
meta = d.get("_meta") or (d.get("result") or {}).get("_meta") or {}
if not meta.get("runtimeId"):
    raise SystemExit(2)
d = d.get("result", d)
# A5/OCR fix 11: aggregate over ALL places (places[0] alone misses a second busy place) and
# require the probe answer from the PINNED runtime (a foreign-runtime probe must not pass).
# B6/OCR fix 4 narrowed by A12 (live shape): the frozen contract does NOT require a per-place
# runtimeId — on this host places carry none — so a MISSING place runtimeId is acceptable
# ONLY because the envelope runtimeId already matched the pin (the probe came from the
# pinned runtime above). A place runtimeId PRESENT but != pin stays exit 2: a foreign place
# must never pass.
places = d.get("places") or []
if not places:
    raise SystemExit(2)   # no places = no positive confirmation = unknown = hold
states = []
for p in places:
    if not isinstance(p, dict):
        raise SystemExit(2)
    rid = p.get("runtimeId")
    if rid is not None and rid != os.environ["ORCA_RUNTIME_ID"]:
        raise SystemExit(2)   # PRESENT-but-foreign place runtimeId = unknown = hold (B6/OCR fix 4)
    states.append((p.get("state") or "", p))
sess = d.get("journal")
if any(s != "done" for s, _ in states):
    raise SystemExit(1)
if sess is None:
    # Live shape: NO journal key at all. Fall back to the hermes state.db (mode=ro) for the
    # same two facts — the state.db legs read via FK env so the harness can exercise them.
    raise SystemExit(os.environ.get("FK_JOURNAL_FALLBACK_RC", "1"))
if sess.get("unsettled_items"):
    raise SystemExit(1)
turnlast = sess.get("latest_turn_lifecycle") or ""
if turnlast not in ("completed", "interrupted"):
    raise SystemExit(1)
') || st=$?
  st=${st:-0}                     # empty stdout + exit 0 = the success path (python never prints)
  [ "$st" = "0" ] && return 0
  [ "$st" = "1" ] || return 1     # probe failure/unknown shape (2) = hold, never a fallback
  s2_fallback_idle || return 1    # journal-less live shape: the state.db legs must POSITIVELY confirm idle
  return 0
}

# lig t1 A12 journal fallback — the SAME two facts s2 evaluates from the show journal, read
# durably from the hermes state.db (mode=ro) when the show output carries NO journal at all:
#   leg 1: no active turn  — gateway_routing entry_json.active_turn_started_at IS NULL for the
#          session_key containing the hermes session id;
#   leg 2: no unsettled background work — zero non-terminal worker_executions rows for the
#          session (empty for the session = no unsettled work).
# READ FAILURE / MISSING TABLE / MALFORMED JSON / EMPTY OR MISSING ROUTING ROW = exit 2 =
# unknown-S2 hold (FAIL-CLOSED — never fail open). Every value is parameter-bound or
# charset-guarded before it touches sqlite (the controller's injection discipline).
s2_fallback_idle() {
  local sid active nonterm
  sid="${HERMES_CHAT_ID:-$SESSION_ID}"
  case "$sid" in *[!A-Za-z0-9_-]*|"") echo "FATAL: s2 fallback: unusable hermes session id" >&2; return 2;; esac
  # The hermes charset allows '_' — a LIKE WILDCARD — so :sid binds a pre-ESCAPED needle
  # (both % and _ literalised, ESCAPE '/') and both queries match ONLY the session's row.
  local esc; esc=${sid//%//%}; esc=${esc//_//_}
  active=$(printf ".param init\n.param set :sid '%%%s%%'\nSELECT count(*) FROM gateway_routing WHERE session_key LIKE :sid ESCAPE '/' AND CAST(json_extract(entry_json, '\$.active_turn_started_at') AS TEXT) IS NOT NULL;\n" "$esc" \
    | sqlite3 "file:${HERMES_STATE_DB}?mode=ro" 2>/dev/null) \
    || { echo "FATAL: s2 fallback: gateway_routing read failed" >&2; return 2; }
  case "$active" in *[!0-9]*) echo "FATAL: s2 fallback: malformed gateway_routing count '$active'" >&2; return 2;; esac
  if [ "$active" = "0" ]; then
    # no routing row at all is an UNREADABLE turn state (the row is the only durable turn fact
    # on journal-less hosts) — fail-closed exit 2, never read as "no active turn".
    local rows
    rows=$(printf ".param init\n.param set :sid '%%%s%%'\nSELECT count(*) FROM gateway_routing WHERE session_key LIKE :sid ESCAPE '/';\n" "$esc" \
      | sqlite3 "file:${HERMES_STATE_DB}?mode=ro" 2>/dev/null) \
      || { echo "FATAL: s2 fallback: gateway_routing row-count read failed" >&2; return 2; }
    case "$rows" in *[!0-9]*) echo "FATAL: s2 fallback: malformed gateway_routing row count '$rows'" >&2; return 2;; esac
    [ "$rows" -gt 0 ] || { echo "FATAL: s2 fallback: no gateway_routing row for $sid (turn state unreadable)" >&2; return 2; }
  fi
  nonterm=$(printf ".param init\n.param set :sid '%s'\nSELECT count(*) FROM worker_executions WHERE session_id = :sid AND status <> 'terminal';\n" "$sid" \
    | sqlite3 "file:${HERMES_STATE_DB}?mode=ro" 2>/dev/null) \
    || { echo "FATAL: s2 fallback: worker_executions read failed" >&2; return 2; }
  case "$nonterm" in *[!0-9]*) echo "FATAL: s2 fallback: malformed worker_executions count '$nonterm'" >&2; return 2;; esac
  [ "$active" = "0" ] && [ "$nonterm" = "0" ]
}

# --- aro t1: monitoring-reconcile contract executor (W3, PLAN dir 8/9/13/19/20/21/23/24) ---
# `reconcile` at every lifecycle seam: identity gate per surface -> watcher check -> loop row
# decision table on the RAW status -> each restore verified from durable state before success
# is reported. Safe to run from tick turns, cron wakes and watchdog wakes; one quiet one-line
# verdict per action; unknown/unreadable = fail-closed hold + report; a refused reconcile
# NEVER writes (exit 2 with verdict, zero sends, zero durable mutations).
#
# Row schema (state_meta loop:<sid>): status active|paused|cleared|done + paused_reason +
# interval_seconds + ticks_fired + max_ticks + route.chat_id + prompt. The RAW status is
# READ here — row_state() collapses done/cleared into "absent", which is exactly what
# reconcile must NOT do (critic r2 #10).
#
# Exit codes: 0 ok (no-op / restored / held / armed), 2 environment or identity refusal,
# 3 refused (decision-table refusal: STATE disagreement, second cleared re-arm, foreign-row
# replacement attempt). Existing subcommand exit codes are UNCHANGED (non-goal).
#
# Pause-origin marker (dir 8): the controller writes the pause ORIGIN at every pause it
# performs — window pause / auto-stop / operator pause — to the SINGLE carrier
# <served>/pause_origin.json (actor auto|manual, cause, timestamp, lifecycle-at-pause).
# A manual actor is NEVER auto-resumed and the marker is never rewritten or removed for a
# manual pause; a new controller pause OVERWRITES the file (the latest pause's origin wins).
# Writer seams: `pause` -> actor=manual (operator intent); `pause --auto` -> actor=auto,
# cause=window-auto-stop — the seam the window/auto-stop paths use so the auto-resume arm
# (auto marker + STATE executing) is reachable in production, not only via hand-seeded
# fixtures (ocr r2 M5).
#
# Budget restore (dir 9): `resume` does NOT reset ticks_fired (loops.py:481-489 vs
# 602-607), so budget-exhausted restore = re-set with `--forever` (max_ticks=0, loops.py:463)
# IN THE SAME STEP — never a bare resume.
#
# Identity (dir 13/20, F2 per surface): session = caller-env HERMES_SESSION_CHAT_ID/ID ↔
# served CAMPAIGN_CHAT_ID ↔ STATE campaign id ↔ row route.chat_id; cron = served ownership
# stamp + campaign id in job prompt/args ↔ STATE (cron wakes carry NO HERMES_SESSION_* —
# cron/scheduler.py _CronRunScope clears them); detached = live inheritance probe, fallback
# served/invoker_identity.json snapshot; fail-closed on absence.
row_raw_status() {  # row_raw_status <prefix> -> active|paused|cleared|done|absent (malformed PRESENT row = exit 2)
  local raw st; raw=$(meta_value "$1:$SESSION_ID") || exit 2
  [ -n "$raw" ] || { echo "absent"; return; }
  st=$(json_field "$raw" status) || { echo "FATAL: malformed durable row for $1:$SESSION_ID (json unparsable)" >&2; exit 2; }
  case "$st" in active|paused|cleared|done) echo "$st";; *) echo "FATAL: malformed durable row for $1:$SESSION_ID (raw status '$st' outside the contract set)" >&2; exit 2;; esac
}
ROUTE_CHAT_ID=""; ROW_TICKS=""; ROW_MAX_TICKS=""; ROW_PAUSED_REASON=""; ROW_INTERVAL_SECS=""
read_own_row() {  # read_own_row <prefix> -> sets ROUTE_CHAT_ID/ROW_TICKS/ROW_MAX_TICKS/ROW_PAUSED_REASON/ROW_INTERVAL_SECS; 2 = malformed
  local raw; raw=$(meta_value "$1:$SESSION_ID") || return 2
  [ -n "$raw" ] || return 1  # absent
  ROUTE_CHAT_ID=$(printf '%s' "$raw" | python3 -c 'import sys,json
try: d=json.loads(sys.stdin.read())
except Exception: raise SystemExit(3)
r=d.get("route")
print(r.get("chat_id","") if isinstance(r,dict) else ("" if r is None else str(r)))') || { echo "FATAL: malformed durable row for $1:$SESSION_ID (route unparsable)" >&2; return 2; }
  ROW_TICKS=$(json_field "$raw" ticks_fired) || { echo "FATAL: malformed durable row for $1:$SESSION_ID (ticks unparsable)" >&2; return 2; }
  ROW_MAX_TICKS=$(json_field "$raw" max_ticks) || { echo "FATAL: malformed durable row for $1:$SESSION_ID (max_ticks unparsable)" >&2; return 2; }
  ROW_PAUSED_REASON=$(json_field "$raw" paused_reason) || { echo "FATAL: malformed durable row for $1:$SESSION_ID (paused_reason unparsable)" >&2; return 2; }
  # M2 (ocr r1): the restore classes must re-arm with the DURABLE interval, not the caller's
  # default — capture it here; restore send text carries the captured token, not $secs_arg.
  ROW_INTERVAL_SECS=$(json_field "$raw" interval_seconds) || { echo "FATAL: malformed durable row for $1:$SESSION_ID (interval unparsable)" >&2; return 2; }
  return 0
}
write_pause_origin() {  # write_pause_origin <sid> <cause> <actor> — controller-performed pauses carry an ORIGIN (dir 8)
  # Carrier: <served>/pause_origin.json ONLY — {prefix}_STATE.json is coordinator-owned (sole
  # writer: the coordinator); the controller never writes it, and the read-only-DB invariant
  # forbids a state_meta carrier. The marker is written AFTER the durable pause is verified;
  # its fsync+rename makes it crash-atomic. <actor> is "manual" for the operator-facing pause
  # subcommand, "auto" for window/auto-stop paths — a manual marker must NEVER be auto-resumed
  # by reconcile (F3), so the writer MUST receive the true actor from the caller.
  local sid="$1" cause="$2" actor="$3" lifecycle now EXISTING_ACTOR   # L11 (ocr r4): EXISTING_ACTOR stays local
  case "$actor" in manual|auto) ;; *) echo "FATAL: write_pause_origin actor must be manual|auto, got '$actor'" >&2; exit 2;; esac
  # M3 (ocr r3) F3: a MANUAL marker must never be rewritten (contract: never rewritten/removed
  # for a manual pause) — an auto write arriving after an operator pause must NOT downgrade it.
  # The write is refused (kept manual); the CALLER decides whether to send at all.
  if [ "$actor" = "auto" ] && [ -f "$SERVED/pause_origin.json" ]; then
    EXISTING_ACTOR=$(json_field "$(cat "$SERVED/pause_origin.json" 2>/dev/null)" actor 2>/dev/null) || EXISTING_ACTOR=""
    # L11 (ocr r4): KEPT is its own outcome — one consistent line (no contradictory later
    # "recorded" print) and a distinct rc 3 the caller must consume as kept, never as written.
    [ "$EXISTING_ACTOR" = "manual" ] && { echo "PAUSE-ORIGIN: kept (manual marker stands — auto pause must not overwrite a manual pause)"; return 3; }
  fi
  lifecycle=$(STATE_LIFECYCLE)
  now=$(python3 -c 'import time;print("%.6f" % time.time())')
  python3 - "$SERVED/pause_origin.json" "$sid" "$cause" "$actor" "$lifecycle" "$now" <<'PY'
import json, os, sys
path, sid, cause, actor, lifecycle, now = sys.argv[1:]
rec = {"loop_row": f"loop:{sid}", "actor": actor, "cause": cause,
       "timestamp": float(now), "lifecycle_at_pause": lifecycle}
tmp = path + ".tmp.%d" % os.getpid()
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(rec, f, indent=1); f.flush(); os.fsync(f.fileno())
os.replace(tmp, path)
dfd = os.open(os.path.dirname(path) or ".", os.O_RDONLY)
try: os.fsync(dfd)
finally: os.close(dfd)   # A8 low (ocr r5): the rename itself is only durable after a dir fsync
PY
}
STATE_LIFECYCLE() {  # campaign STATE lifecycle read (STATE path pinned via campaign-chat.env)
  local sp="${CAMPAIGN_STATE_PATH:-}"
  [ -n "$sp" ] && [ -f "$sp" ] || { echo "unknown"; return; }
  python3 -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get("lifecycle") or "unknown")
except Exception: print("unknown")' "$sp" 2>/dev/null
}
# identity gate: identity_gate <surface> -> 0 = verified (OWN_CHAT_ID set), else exit 2/3 with verdict; ZERO writes on any failure.
identity_gate() {
  local surface="$1" env_chat="" env_id="" state_id="" campaign_env=""
  local stamp_campaign="" cron_cid="" snap="" STAMP_OK=""   # ocr r2 low: these were leaking as globals; r5 low: STAMP_OK joins the list
  campaign_env="$CANON_ID"   # canon-fix: the canonical id (CAMPAIGN_ID pin, else CAMPAIGN_CHAT_ID) — never the ambient ARO_CAMPAIGN_ID, never a literal
  OWN_PLATFORM=""; OWN_ORIGIN_OK="0"   # REPAIR-3 defaults: no platform evidence, origin NOT resolvable (each surface branch overrides on verified evidence)
  case "$surface" in
    session)
      env_chat="${HERMES_SESSION_CHAT_ID:-}"; env_id="${HERMES_SESSION_ID:-}"
      [ -n "$env_chat" ] || { echo "REFUSED: session surface identity missing (HERMES_SESSION_CHAT_ID unset) — no send, no write"; exit 2; }
      # r7fix3 (FD-BRIDGE-IDENTITY residual, live finding aro-t4-ac5test 2026-12-20): on the
      # real gateway bridge surface the caller session env chat IS the pair's ROUTE leg
      # (provisioned_pair.json binds route local-… = send pin; identity-check already accepts
      # that shape) — but this gate refused it on pin equality alone, BEFORE any pair
      # consideration, so reconcile refused a caller the pair gate had verified. Pair-bound
      # bridge exception: when <served>/provisioned_pair.json exists AND the pair gate
      # verified with its route leg == the caller env chat, the caller is the PAIR-BOUND
      # BRIDGE surface — proceed. The gate itself is the SAME main-shell G1-G3 code above
      # (ZERO duplicated logic): it fail-closes absent/failed/forged pairs BEFORE any
      # command dispatch, so a nonempty PAIR_ROUTE_ID here IS a verified gate; route !=
      # env chat falls through to the refusal below. The route-keyed row is OWN pair-bound
      # (row_is_pair_bound_own); every remaining check keeps its order and byte-identical
      # text (env id four-way binding, STATE campaign id, ownership stamp). No pair file or
      # single-id surfaces: the pin-equality refusal exactly as before.
      if [ "$env_chat" = "$CAMPAIGN_CHAT_ID" ]; then :
      elif [ -f "$SERVED/provisioned_pair.json" ] && [ -n "${PAIR_ROUTE_ID:-}" ] && [ "$env_chat" = "$PAIR_ROUTE_ID" ]; then :
      else
        echo "REFUSED: session env chat $env_chat != served pin $CAMPAIGN_CHAT_ID — no send, no write"; exit 2
      fi
      # ocr r2 low: enforce the FOUR-WAY binding on the session id too (dir 13/20) — a present
      # env HERMES_SESSION_ID must equal the DB-resolved SESSION_ID (chat_id lookup); a stale
      # env id from ANOTHER session would otherwise pass the chat check alone.
      [ -z "$env_id" ] || [ "$env_id" = "$SESSION_ID" ] || { echo "REFUSED: session env id $env_id != resolved session $SESSION_ID — no send, no write"; exit 2; }
      state_id=$(STATE_CAMPAIGN_ID)
      if [ -n "$state_id" ] && [ "$state_id" != "$campaign_env" ]; then
        echo "REFUSED: STATE campaign id $state_id != served campaign id $campaign_env — no send, no write"; exit 2
      fi
      OWN_CHAT_ID="$CAMPAIGN_CHAT_ID"
      # FIX-ROUND-2 r2 MEDIUM (own-channel deliver classification): the campaign's OWN channel
      # class is resolved ONCE at the session identity gate — platform:<HERMES_SESSION_PLATFORM>
      # (the caller/gateway session context). Consumed by the cron-present classifiers
      # (cron_arm_confirm, reconcile_cron_state) as the only non-absent deliver token that
      # counts as applicable. Absent platform -> "" -> only empty/"-" delivers are applicable
      # (the pre-f2 shape; a strict no-fallback here would dormant every host-table row).
      # REPAIR-3 HIGH-2/MEDIUM: the identity basis is recorded EXPLICITLY instead of being
      # collapsed into a fictitious token:
      #   OWN_PLATFORM     the sanitized session platform; "" = UNKNOWN on this surface
      #                    (never the match-nothing "platform:" token — an absent platform is
      #                    missing EVIDENCE, and the classifiers treat it as such honestly).
      #   OWN_ORIGIN_OK    1 when THIS surface's verified session identity IS the create-time
      #                    origin chat of the arm's `deliver=origin` jobs (the session/detached
      #                    env chat the gate just verified against the served pin / pair
      #                    route). The cron surface (env absent BY DESIGN) never sets it —
      #                    `origin` alone cannot confirm an addressee from the cron wake.
      # The platform token is sanitized: any whitespace/metacharacter makes it UNKNOWN
      # (fail-closed), never a half-comparable token.
      OWN_PLATFORM="${HERMES_SESSION_PLATFORM:-}"
      case "$OWN_PLATFORM" in *[[:space:]]*|*[!A-Za-z0-9._-]*) OWN_PLATFORM="";; esac
      case "${HERMES_SESSION_CHAT_ID:-}" in "") OWN_ORIGIN_OK="0";; *) OWN_ORIGIN_OK="1";; esac;;
    cron)
      # cron wakes carry NO HERMES_SESSION_* (cron/scheduler.py _CronRunScope) — the carrier is
      # the served ownership stamp + campaign id baked into the job prompt/args; env MUST be absent.
      [ -z "${HERMES_SESSION_CHAT_ID:-}${HERMES_SESSION_ID:-}" ] || { echo "REFUSED: cron surface must NOT carry session env (foreign session leaked in) — no send, no write"; exit 2; }
      [ -f "$SERVED/ownership_stamp.json" ] || { echo "REFUSED: cron surface: served ownership stamp missing — no send, no write"; exit 2; }
      STAMP_OK=$(python3 -c 'import json,sys
try:
    d=json.load(open(sys.argv[1])); print("ok" if d.get("campaign_id") else "bad")
except Exception:
    print("bad")' "$SERVED/ownership_stamp.json" 2>/dev/null) || STAMP_OK="bad"
      [ "$STAMP_OK" = "ok" ] || { echo "REFUSED: cron surface: ownership stamp malformed — no send, no write"; exit 2; }
      stamp_campaign=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("campaign_id",""))' "$SERVED/ownership_stamp.json" 2>/dev/null || echo "")
      # canon-fix M-3 (r2): LEGACY STAMP rule — an in-place upgrade carries a stamp written
      # under the old regime. Accept `campaign_id: "aro"` EXACTLY when this served dir has NO
      # CAMPAIGN_ID pin (the old fallback regime: "aro" was the ambient id for it too) — the
      # same legacy rule that scopes the cron-prefix migration. CAMPAIGN_ID-bearing dirs are
      # new-regime: NO legacy tolerance, any "aro" stamp is a foreign identity (REFUSED).
      if [ "$stamp_campaign" = "aro" ] && [ -z "${CAMPAIGN_ID:-}" ] && [ "$campaign_env" != "aro" ]; then
        echo "IDENTITY: legacy stamp 'aro' accepted (no CAMPAIGN_ID pin — pre-canon regime, M-3 migration)"
      else
        [ "$stamp_campaign" = "$campaign_env" ] || { echo "REFUSED: cron stamp campaign id $stamp_campaign != $campaign_env — no send, no write"; exit 2; }
      fi
      # the cron job identity also rides the SERVED CRON_IDENTITY marker (written at arm time);
      # its campaign id must match STATE's (when STATE carries one).
      state_id=$(STATE_CAMPAIGN_ID)
      if [ -n "$state_id" ] && [ -f "$SERVED/cron_identity.json" ]; then
        cron_cid=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("campaign_id",""))' "$SERVED/cron_identity.json" 2>/dev/null || echo "")
        [ "$cron_cid" = "$state_id" ] || { echo "REFUSED: cron identity campaign $cron_cid != STATE $state_id — no send, no write"; exit 2; }
      fi
      OWN_CHAT_ID="$CAMPAIGN_CHAT_ID";;
    detached)
      env_chat="${HERMES_SESSION_CHAT_ID:-}"
      if [ -n "$env_chat" ]; then
        [ "$env_chat" = "$CAMPAIGN_CHAT_ID" ] || { echo "REFUSED: detached env chat $env_chat != served pin — no send, no write"; exit 2; }
      else
        # no inherited env: the invoker-identity snapshot is MANDATORY (fail-closed on absence)
        [ -f "$SERVED/invoker_identity.json" ] || { echo "REFUSED: detached surface: no inherited HERMES_SESSION_CHAT_ID and no invoker_identity.json snapshot — no send, no write"; exit 2; }
        snap=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("chat_id",""))' "$SERVED/invoker_identity.json" 2>/dev/null || echo "")
        [ "$snap" = "$CAMPAIGN_CHAT_ID" ] || { echo "REFUSED: detached snapshot chat $snap != served pin — no send, no write"; exit 2; }
      fi
      # REPAIR-3: detached mirrors the session basis — a verified inherited env chat IS the
      # create-time origin chat (origin resolvable); a snapshot-verified surface has no live
      # session platform evidence (UNKNOWN), so only origin-with-env-chat counts there.
      case "${HERMES_SESSION_CHAT_ID:-}" in "") OWN_ORIGIN_OK="0";; *) OWN_ORIGIN_OK="1";; esac
      OWN_PLATFORM="${HERMES_SESSION_PLATFORM:-}"
      case "$OWN_PLATFORM" in *[[:space:]]*|*[!A-Za-z0-9._-]*) OWN_PLATFORM="";; esac
      OWN_CHAT_ID="$CAMPAIGN_CHAT_ID";;
    *) echo "REFUSED: unknown identity surface '$surface'"; exit 2;;
  esac
}
STATE_CAMPAIGN_ID() {
  local sp="${CAMPAIGN_STATE_PATH:-}"
  [ -n "$sp" ] && [ -f "$sp" ] || { echo ""; return; }
  python3 -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get("campaign",{}).get("name") or "")
except Exception: print("")' "$sp" 2>/dev/null
}
# hermes cron helpers (F4: operate ONLY on own jobs — name prefix `aro-<campaign>-`; foreign
# jobs are read-only facts, never listed for mutation). M-3 (canon-fix r2): a NO-CAMPAIGN_ID
# dir additionally recognises the old ambient-fallback name `aro-aro-return-1101` as its own
# LEGACY one-shot (fired/expired removal + one-time MIGRATION note; see reconcile_cron_state
# and the cron-surface stamp rule) — CAMPAIGN_ID-bearing dirs get no such tolerance.
CRON_NAME_PREFIX="aro-${CANON_ID}-"
# cron-host-fix (aro t4 live finding, coordinator reconcile 2026-12-17 22:52 CET): the HOST
# hermes `cron list` has NO --json flag — `cron list --json` exits rc 2 with a usage error —
# so the old json-only survey FAULTed on the real host ("list parse: FAULT") and the 11:01
# return arm stayed UNCONFIRMED (honest dir-19 advance warning). The survey now
# feature-detects ONCE per controller invocation (HERMES_JSON_MODE cached in the MAIN shell —
# listing helpers run inside $( ) subshells, where an in-function cache would be lost) and
# falls back to the HOST table surface, converting it to the SAME JSON shape downstream
# consumers already parse ({"result":{"jobs":[{id,name,schedule},...]}}): survey,
# fired/expired classifier and legacy migration are unchanged. Table grammar verified on the
# real host (`hermes cron list`, 2026-12-17): records open with a 2-space-indented
# `<12-hex-id> [active|paused|completed]` line followed by 4-space-indented `Name:` /
# `Schedule:` / `Next run:` (ISO or None) lines; the Schedule text is carried VERBATIM (a
# one-shot renders as a cron expression like `1 11 18 12 *`) — consumers already classify
# unparsable schedules fail-safe as PRESENT, and plain `cron list` hides [completed] jobs
# (a fired one-shot surfaces as ABSENT → re-arm). A future hermes that re-adds --json keeps
# the fast path automatically (prefer --json when supported).
HERMES_JSON_MODE=""   # ""=undecided | "json"=host `cron list --json` works | "table"=host table only
PARSE_RC=0   # cron-host-fix r3 H-1/M-2: rc of the LAST listing fetch — 0=ok | 1=format drift (listing content unparsable) | 2=surface failure (the listing COMMAND itself failed; e.g. hermes outage). Class carried OUT of listing $( ) subshells via ONE per-process record file ($CHF_RC_DIR/chf-list-rc.$$): a pipeline stage's variable assignments die with the subshell (r2 H-1 dead-code repro), but bash keeps $$ = the PARENT's pid inside every $() / pipeline subshell, so writers and readers converge on the same file per controller invocation — last fetch wins (the controller lists strictly sequentially). Consumed by reconcile_cron_state (arm-skip on FAULT, class named in the verdict).
CHF_RC_DIR="${TMPDIR:-/tmp}"   # scratch for the per-process class record (r3 H-1); never a served-dir write
CHF_RC_DIR="$(cd "$CHF_RC_DIR" 2>/dev/null && pwd -P)" || CHF_RC_DIR="${TMPDIR:-/tmp}"   # r3b M: PHYSICAL path — /tmp is a symlink (/private/tmp) and find does not traverse it at depth 1; mktemp/cat/ln follow links, find must be handed the real dir
CHF_RC_BASE="chf-list-rc.$$"   # r3b M: record NAME BASE for this invocation ($$ = controller pid in every subshell)
CHF_RC_START="$(date +%Y-%m-%dT%H:%M:%S 2>/dev/null)" || CHF_RC_START=""   # r3b M: wall-clock start of THIS process (ISO-T, ONE word) — the stale-record cutoff (records older than this are LEAKS from dead runs); BSD find -newermt accepts the string directly
chf_stat_uid() {  # r3c M: chf_stat_uid <path> -> owning uid, or "?" on any failure — PORTABLE ownership probe. The r3b check used `stat -f %u` (BSD/macOS-only; GNU coreutils stat has no -f), which broke the gate on the Linux half of the controller's declared support surface (pick_hasher: "sha256sum on Linux"). python3 os.stat is already a hard dependency (line-8 contract) and the test suite standardized this exact pattern for the same portability reason (test_campaign_controller.sh INTENT_PERM leg).
  python3 -c 'import os,sys
try: print(os.stat(sys.argv[1]).st_uid)
except OSError: print("?")' "$1" 2>/dev/null || echo '?'
}
parse_rc_class() {  # parse_rc_class -> set PARSE_RC from the last fetch record WITHOUT re-fetching
  local rc
  rc=$(cat "$CHF_RC_DIR/chf-list-rc.$$" 2>/dev/null) || rc=""   # || capture: absent record must not abort a set -e caller
  # r3b M: a record in a world-writable dir is read only when owned by THIS uid — a foreign/planted
  # file must never steer the fault class (we wrote this file this invocation; anything else is hostile).
  if [ -n "$rc" ] && [ "$(chf_stat_uid "$CHF_RC_DIR/chf-list-rc.$$")" != "$(id -u)" ]; then rc=""; fi
  case "$rc" in 1|2) PARSE_RC="$rc";; *) PARSE_RC=0;; esac
}
parse_rc_clear() { rm -f "$CHF_RC_DIR/chf-list-rc.$$" 2>/dev/null; PARSE_RC=0; }
chf_rc_write() {  # r3b M: chf_rc_write <class> — persist the fetch class via mktemp INSIDE CHF_RC_DIR (advisory, ALL failure modes || true)
  # mktemp names the file safely (no predictable pid path, no symlink following, no clobber);
  # a FAILED record write must never alter the data path (the listing itself is already
  # emitted/served at every write site — the class record is pure telemetry).
  local cls="$1" f=""
  f=$(mktemp "$CHF_RC_DIR/chf-list-rc.XXXXXXXX" 2>/dev/null) || { return 0; }
  if [ -f "$f" ] && [ "$(chf_stat_uid "$f")" = "$(id -u)" ]; then
    printf '%s\n' "$cls" > "$f" 2>/dev/null || true
    rm -f "$CHF_RC_DIR/$CHF_RC_BASE" 2>/dev/null || true
    ln "$f" "$CHF_RC_DIR/$CHF_RC_BASE" 2>/dev/null || true   # atomically publish under the $$-keyed name readers use
    rm -f "$f" 2>/dev/null || true
  else
    rm -f "$f" 2>/dev/null || true   # hostile/failed create: drop it, never use it
  fi
  return 0
}
hermes_cron_surface() {  # feature-detect ONCE per invocation; sets HERMES_JSON_MODE globally
  # LIVE FACT A (18.12 11:06 CET repro): this host's hermes has NO --json flag on `cron list`
  # (nor `doctor`) — the probe exits rc 2 with a usage error. Both channels are swallowed here
  # (the probe NEVER spams stderr), so on the real host the ONE silent probe arms the table
  # surface, which is then the PRIMARY path for every poll of this run; a future hermes that
  # re-adds --json keeps the json fast path automatically.
  [ -n "$HERMES_JSON_MODE" ] && return 0
  if "$HERMES_BIN" cron list --json >/dev/null 2>&1; then HERMES_JSON_MODE="json"; else HERMES_JSON_MODE="table"; fi
}
cron_list_normalized() {  # -> the cron listing as {"result":{"jobs":[...]}} from EITHER surface; classifies the fetch (0 ok, 1 parse FAULT, 2 surface failure) into the per-process record file ($$-keyed — see PARSE_RC comment above)
  if [ -z "$HERMES_JSON_MODE" ]; then
    hermes_cron_surface   # lazy fallback for callers outside reconcile_cron_state (subshell-safe no-op when already detected)
  fi
  local rcfile="$CHF_RC_DIR/$CHF_RC_BASE"
  if [ "$HERMES_JSON_MODE" = "json" ]; then
    local jsontext rc=0
    jsontext=$("$HERMES_BIN" cron list --json 2>/dev/null) || rc=$?   # r3: || capture — under set -e a plain assignment ABORTS on a failed substitution before rc=$? can read it
    if [ "$rc" -ne 0 ]; then
      chf_rc_write 2   # json surface itself failed: caller must see the FAULT, never a silent empty survey
      PARSE_RC=2; return 1
    fi
    printf '%s\n' "$jsontext"
    chf_rc_write 0; PARSE_RC=0; return 0
  fi
  # r3 H-1: the python table parser runs WITHOUT the upstream pipe (a pipeline stage is a
  # subshell — the r2 PARSE_RC assignments never reached the calling shell, so the class
  # case in own_cron_jobs was dead code). r3 M-2: the table fetch's own rc is captured
  # SEPARATELY from the parser's — under `set -euo pipefail` a rightmost-nonzero pipe rc
  # made a failed listing fetch (host outage, rc 7) masquerade as class 1 "format drift"
  # instead of class 2 "surface failure". FIRST failing stage names the class now.
  local tbl rc=0
  tbl=$("$HERMES_BIN" cron list 2>/dev/null) || rc=$?   # r3: || capture — see json branch above
  if [ $rc -ne 0 ]; then
    chf_rc_write 2   # surface failure FIRST: the listing command itself failed (outage/usage) — never reclassified as drift by a downstream rc
    PARSE_RC=2; return 1
  fi
  rc=0
  tbl=$(printf '%s\n' "$tbl" | python3 -c '
import sys, json, re
lines = sys.stdin.read().splitlines()
recs = []
cur = None
strict = 0
# r2 H-1: LENIENT candidate census, counted separately from the strict parses — a line that
# LOOKS like a record opener in any plausible dialect (2+ leading spaces, hex id upper or
# lower, any bracketed status token). The strict opener below stays the ONLY accept path:
# lenient-only listings (uppercase hex, re-indentation, new status token = format drift)
# hit the drift FAULT instead of masquerading as an empty survey. Banner/frame lines
# (box-drawing corners, the "| Scheduled Jobs" header) and blank lines never count.
lenient = 0
for ln in lines:
    if re.match(r"^\s{2,}[0-9a-fA-F]+ \[", ln):
        lenient += 1
        m = re.match(r"^  ([0-9a-f]+) \[([^\]]*)\]", ln)
        if m:
            strict += 1
            if cur is not None: recs.append(cur)
            cur = {"id": m.group(1), "name": "", "schedule": "", "status": m.group(2).strip().lower()}
            continue
    if cur is None: continue
    m = re.match(r"^    Name:\s+(.*)$", ln)
    if m: cur["name"] = m.group(1).strip(); continue
    m = re.match(r"^    Schedule:\s+(.*)$", ln)
    if m: cur["schedule"] = m.group(1).strip(); continue
    m = re.match(r"^    Deliver:\s+(.*)$", ln)
    if m: cur["deliver"] = m.group(1).strip(); continue
if cur is not None: recs.append(cur)
# r2 H-1: BOTH drift classes are reachable now — (a) lenient candidate records but zero
# strict parses (opener dialect drifted), (b) strict records whose Name/Schedule fields
# never matched (field grammar drifted; each rec carries id-only empties). A REAL record
# always produces an indented Name: line, so a record with NO name is a parse failure,
# never data.
if lenient and not strict: raise SystemExit(1)        # opener drift: nothing parsed at all
if any((not r["name"]) for r in recs): raise SystemExit(1)   # field drift: strict record missing its Name line
print(json.dumps({"result": {"jobs": recs}}))') || rc=$?
  if [ "$rc" -ne 0 ]; then
    chf_rc_write 1   # format drift: loud FAULT — never the empty-JSON masquerade
    PARSE_RC=1; return 1
  fi
  printf '%s\n' "$tbl"
  chf_rc_write 0; PARSE_RC=0; return 0
}
parse_fault_class() {  # parse_fault_class -> 1 (format drift) or 2 (surface failure) for the LAST listing fetch, WITHOUT re-fetching (r3 H-1/M-3: the class survives the listing $( ) subshells via chf-list-rc files; the default mirrors the historical drain-consistent classification: a fault with NO fresh class record = drift)
  parse_rc_class
  case "$PARSE_RC" in 2) echo 2;; *) echo 1;; esac
}
own_cron_jobs() {  # own_cron_jobs -> lines "<id> <name> <enabled> <status> <deliver> <schedule...>" for OWN jobs only (A8 H1, ocr r5: the schedule token feeds cron_arm_confirm/reconcile_cron_state fired-one-shot classification; names never contain spaces). FIX-ROUND-2 DEFECT 2: three sanitized state fields — enabled (0|1, "1" when absent/unset = pre-fix shape), status (active|paused|completed|other — sanitized single-word, never verbatim listing text), deliver ("" when unset) — inserted BEFORE the schedule token, so $3/$4/$5 are state and the SCHEDULE REMAINS THE LAST FIELDS (positional readers keep working). r3 H-1/M-3: the fault CLASS is announced on STDERR from the persisted fetch record ("PARSE-FAULT"/"PARSE-SURFACE-FAULT") so callers distinguish an EMPTY survey (legitimately no own jobs) from a FAULTED one AND name the class correctly — stdout stays the data channel.
  local rows rc=0
  rows=$(cron_list_normalized | python3 -c '
import sys, json
try: d = json.load(sys.stdin)
except Exception: raise SystemExit(1)
jobs = d.get("result", {}).get("jobs") if isinstance(d.get("result"), dict) else d.get("jobs")
if jobs is None: raise SystemExit(1)
for j in jobs:
    name = j.get("name") or ""
    if not name.startswith(sys.argv[1]): continue
    # FIX-ROUND-2 r2 MEDIUM (enabled-parse hole): enabled is "1" ONLY when the value is a
    # boolean true or a STRING in (true/yes/1/enabled, case-insensitive); EVERYTHING else —
    # string "false"/"no"/"0"/"disabled"/unknown/other types — is NOT enabled (0). Absent/
    # unset keeps the pre-fix "1" shape (host-table rows carry no enabled field — fc1-frozen).
    en = j.get("enabled")
    if en is None: en = "1"
    elif isinstance(en, bool): en = "1" if en else "0"
    elif str(en).strip().lower() in ("true", "yes", "1", "enabled"): en = "1"
    else: en = "0"
    # FIX-ROUND-2 r2 MEDIUM (fail-open status): ONLY the EXACT active match is present-eligible
    # (case-insensitive: sanitized to lowercase here, so the equality compare in the bash
    # classifier is case-proof by construction); paused/completed pass through, EVERYTHING else — unknown
    # statuses (error/cancelled/skipped), whitespace-bearing, unsafe — collapses to "other"
    # (NOT present -> dormant direction at the classifier). Absent keeps the pre-fix active
    # shape — fc1-frozen (a JSON record with NO status key; a TABLE record now carries the
    # REAL bracket status parsed by cron_list_normalized — REPAIR-3: the bracket is evidence,
    # an absent KEY stays the pre-fix shape).
    st = j.get("status")
    st = "active" if st is None else str(st).strip().lower()
    if st not in ("active", "paused", "completed") or any(c in st for c in "|&;`$<>\\"): st = "other"
    # FIX-ROUND-2 r2 MEDIUM (fail-open deliver): a PRESENT deliver must reach the classifier as
    # an exact-comparable token — empty, whitespace-bearing or unsafe values are INAPPLICABLE
    # ("dead-target"; the exact own-channel compare happens at the classifier). Absent (host-
    # table rows carry no deliver field) keeps the "-" placeholder — fc1-frozen: the classifier
    # treats "-" as the pre-fix applicable shape, so "-" is RESERVED for absent (never emitted
    # for a present-but-empty deliver).
    dl = j.get("deliver")
    if dl is None: dl = "-"
    else:
        dl = str(dl)
        if dl == "" or any(c.isspace() for c in dl) or any(c in dl for c in "|&;`$<>\\"): dl = "dead-target"
    sched = str(j.get("schedule") or "")
    print("%s %s %s %s %s %s" % (j.get("id", ""), name, en, st, dl, sched))
' "$CRON_NAME_PREFIX") || rc=$?   # r3: || capture — the class announcement below must run even under set -e callers
  if [ -n "$rows" ]; then printf '%s\n' "$rows"; fi
  if [ "$rc" -ne 0 ]; then
    case "$(parse_fault_class)" in
      1) echo "PARSE-FAULT: cron listing format drift (or unparsable records) — no own jobs reported" >&2;;
      *) echo "PARSE-SURFACE-FAULT: cron listing fetch failed — no own jobs reported" >&2;;
    esac
    return "$rc"
  fi
  return 0
}
# REPAIR-3 HIGH-2/MEDIUM — the ONE own-deliver applicability classifier, consumed by BOTH
# surfaces (cron_arm_confirm's post-create confirmation AND reconcile_cron_state's survey).
# classify_own_deliver <deliver-token> -> stdout: ok | unknown ; the CALLER maps the class:
#   ok      the deliver target is verifiably THIS campaign's own channel:
#             "" / "-"        the absent-field pre-fix shape (fc1-frozen: host-table rows
#                             carry no deliver field — never downgraded, never upgraded);
#             platform:<X>    with OWN_PLATFORM non-empty and X == OWN_PLATFORM (the campaign's
#                             own channel class from the verified session identity);
#             origin          ONLY when OWN_ORIGIN_OK=1 — THIS surface's verified session
#                             identity IS the create-time origin chat of the arm's
#                             `--deliver origin` jobs (identityGate: env chat == served pin /
#                             verified pair route). "origin" resolved BY the host at fire time
#                             to whatever chat created the job: without the verified
#                             create-origin continuity on THIS surface it confirms NOTHING.
#   unknown the addressee CANNOT be verified with the evidence available:
#             platform:<X>    while OWN_PLATFORM is empty (absent HERMES_SESSION_PLATFORM —
#                             the row may well be our own; absent evidence is not absence);
#             origin          with no resolvable own target (cron wake / snapshot-only
#                             detached: the surface itself cannot witness the origin).
#           The caller emits the honest diagnostic verdict — NEVER a silent "present" and
#           NEVER the dormant wording (an unverifiable addressee is not a paused job).
# EVERYTHING else (dead-target, whitespace junk, platform:<foreign>, unknown tokens) is
# INAPPLICABLE -> the caller keeps the dormant direction (fail-closed unchanged).
classify_own_deliver() {  # classify_own_deliver <deliver-token> -> ok | unknown ("" = never: "-" reserved for absent)
  local dl="$1"
  case "$dl" in
    ""|-) echo ok; return 0;;
    origin)
      [ "${OWN_ORIGIN_OK:-0}" = "1" ] && { echo ok; return 0; }
      echo unknown; return 0;;
    platform:*)
      local p="${dl#platform:}"
      if [ -n "${OWN_PLATFORM:-}" ] && [ "$p" = "$OWN_PLATFORM" ]; then echo ok; return 0; fi
      # a SPECIFIC platform token with no own-platform evidence (or a mismatching one when
      # evidence EXISTS) — mismatch with evidence is INAPPLICABLE (foreign channel), the
      # pre-existing fail-closed rule; absence of evidence is UNKNOWN (honest diagnostic).
      if [ -n "${OWN_PLATFORM:-}" ]; then return 1; fi
      echo unknown; return 0;;
    *) return 1;;   # dead-target / junk / foreign channel: inapplicable (dormant direction)
  esac
}
cron_arm_confirm() {  # cron_arm_confirm <expected-name> -> 0 iff a cron list parse finds it ACTIVE-AND-ENABLED
  # ocr r3 low: EXACT name-field match — a substring match would let a sibling job whose name
  # embeds the token (…-return-1101-2 / …-return-1101-late) satisfy presence/confirmation.
  # r4 M8 (dir 19): a FIRED one-shot (its schedule is already in the past, hermes retains
  # completed one-shots) counts as ABSENT — exact-name presence alone never re-arms the daily
  # operator return. The date check is best-effort: an unparsable schedule keeps the job
  # "present" (fail-safe; leg stays fail-soft).
  # FIX-ROUND-2 DEFECT 2: the matched row is classified by (a) ownership (own_cron_jobs
  # prefix filter), (b) enabled state ($3, 0=disabled), (c) job status ($4 paused/completed),
  # (d) deliver target applicability ($5 deliver == "dead-target" = inapplicable), (e)
  # schedule parse (cron_when_class — recurring/expr = present; past = fired/absent;
  # unparseable = present fail-safe). ACTIVE-AND-ENABLED -> rc 0 "present". A matched row
  # that is DISABLED or PAUSED (a paused job never fires — the old name-match called that
  # "present", which was illusory protection) -> rc 7 DORMANT and CRON_MATCH_CLASS=dormant.
  # Completed/past -> rc 3 fired (the M8 re-arm path). Never a bare-name presence again.
  local want="$1" found f_en f_st f_dl
  found=$(own_cron_jobs | awk -v w="$want" '$2 == w { print; exit }')
  [ -n "$found" ] || return 1
  # FIX-ROUND-2 r2 MEDIUM (fail-open classification): present protection requires the EXACT
  # ACTIVE-AND-ENABLED match (all compares case-insensitive) on an applicable deliver:
  #   enabled  $3: "1", or absent "-" (host-table rows carry no enabled field — pre-fix shape)
  #   status   $4: "active", or absent "-" (host-table rows)
  #   deliver  $5: classify_own_deliver "ok" (""/"-" absent, the OWN platform: token, or the
  #                arm's own origin form on a surface that witnesses it); EVERYTHING else —
  #                "dead-target", foreign platform, UNKNOWN (unverifiable addressee) — is NOT
  #                confirmable: dormant/DEGRADED direction (a confirmation never rests on an
  #                unverifiable addressee).
  local f_en f_st f_dl
  f_en=$(printf '%s\n' "$found" | awk '{print $3}')
  f_st=$(printf '%s\n' "$found" | awk '{print $4}')
  f_dl=$(printf '%s\n' "$found" | awk '{print $5}')
  case "$f_en" in 1|-) ;; *) CRON_MATCH_CLASS="dormant"; return 7;; esac
  case "$f_st" in active|-) ;; *) CRON_MATCH_CLASS="dormant"; return 7;; esac
  case "$(classify_own_deliver "$f_dl")" in ok) ;; *) CRON_MATCH_CLASS="dormant"; return 7;; esac
  # A9 M (ocr r6): strip id+name+enabled+status+deliver — the schedule is the LAST fields, so
  # a whole-ISO schedule renders space-separated and the old `awk '{print $3}'` truncated it
  # to the bare date (midnight), misclassifying a still-future one-shot as fired.
  # f123 F2: the classification is the SHARED cron_when_class (one parser for every host
  # display form; recurring/expr schedules are PRESENT by definition; unparseable stays
  # fail-safe PRESENT + one loud diagnostic line).
  CLS=$(cron_when_class "$(printf '%s\n' "$found" | awk '{ $1=""; $2=""; $3=""; $4=""; $5=""; sub(/^ */, ""); print }')")
  case "$CLS" in past) return 3;; *) return 0;; esac
}
# M3 (ocr r1): portable SHA-256 — shasum is macOS/Perl-only; Linux ships sha256sum. Pick by
# availability, fail-closed when NEITHER exists (never a silent skip of the hash gate).
HASH_TOOL=""
pick_hasher() {
  if command -v sha256sum >/dev/null 2>&1; then HASH_TOOL="sha256sum"
  elif command -v shasum >/dev/null 2>&1; then HASH_TOOL="shasum -a 256"
  else echo "FATAL: no SHA-256 hasher available (need sha256sum or shasum)" >&2; exit 2
  fi
}
file_sha256() {  # file_sha256 <path> -> hex digest; fail-closed when the hasher is missing
  # L12 (ocr r4): capture the hasher's output AND status directly — the old pipeline returned
  # awk's status, so a present-but-unreadable file yielded rc 0 with an EMPTY digest that
  # cmd_hash_pin persisted into runtime_shas.json.
  local out
  out=$(pick_hasher; $HASH_TOOL "$1" 2>/dev/null) || { echo "FATAL: hasher failed for $1" >&2; return 2; }
  out=$(printf '%s\n' "$out" | awk 'NR==1{print $1}')
  case "$out" in ''|*[!0-9a-f]*) echo "FATAL: hasher produced no usable digest for $1" >&2; return 2;; esac
  [ "${#out}" = "64" ] || { echo "FATAL: hasher digest malformed for $1" >&2; return 2; }
  printf '%s\n' "$out"
}
verify_hash_record() {  # verify_hash_record — drift gate against served/runtime_shas.json (dir 23)
  # M9 (ocr r1) framing: this is a DRIFT-DETECTION gate, not tamper-proofing — the record is
  # controller-written (self-attestation); its purpose is to catch a runtime topology change
  # (a different/stale installed copy going live after §7 pinning). Hardening: the gate also
  # refuses when the record's hash is malformed (not 64 hex) or the controller file is absent.
  local rec me mine want
  rec="$SERVED/runtime_shas.json"
  [ -f "$rec" ] || { echo "REFUSED: runtime_shas.json missing — pin the runtime first (hash-pin subcommand)"; exit 2; }
  me="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
  [ -f "$me" ] || { echo "FATAL: controller file missing at $me" >&2; exit 2; }
  mine=$(file_sha256 "$me") || { echo "FATAL: cannot hash the controller" >&2; exit 2; }
  case "$mine" in ''|*[!0-9a-f]*) echo "FATAL: controller hash malformed ($mine) — hasher fault" >&2; exit 2;; esac
  [ "${#mine}" = "64" ] || { echo "FATAL: controller hash malformed ($mine) — hasher fault" >&2; exit 2; }
  want=$(python3 -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get("campaign_controller.sh",""))
except Exception: print("")' "$rec")
  [ -n "$want" ] || { echo "REFUSED: runtime_shas.json carries no campaign_controller.sh record"; exit 2; }
  [ "$mine" = "$want" ] || { echo "REFUSED: controller SHA $mine != pinned $want (runtime topology changed — re-pin before use)"; exit 2; }
}
window_next_applicable_workday() {  # [now-epoch] nearest future weekday 11:01 Europe/Warsaw (dir 19); weekends skipped
  # f123 F2: optional epoch arg = the caller's (fake-clock) now — reconcile_cron_state passes
  # its resolved NOW_EPOCH so the accelerated chain proof drives the arm date deterministically.
  # `d.weekday()` below is load-bearing for the fc1 clock shim (test_frozen_checks.sh) — keep it.
  local now_arg="${1:-}"
  case "$now_arg" in ""|*[!0-9]*) now_arg="";; esac
  WNW_EPOCH="$now_arg" python3 -c '
import datetime, zoneinfo, os
tz = zoneinfo.ZoneInfo("Europe/Warsaw")
e = os.environ.get("WNW_EPOCH", "")
now = datetime.datetime.fromtimestamp(float(e), tz) if e else datetime.datetime.now(tz)
d = now.date()
t = datetime.time(11, 1)
cand = datetime.datetime.combine(d, t, tzinfo=tz)
if cand <= now or d.weekday() >= 5:
    cand += datetime.timedelta(days=1); cand = cand.replace(hour=11, minute=1)
    while cand.weekday() >= 5: cand += datetime.timedelta(days=1)
print(cand.isoformat())'
}
# f123 F2: ONE shared classifier for the whole hermes-cron schedule display space, used by
# BOTH consumers (cron_arm_confirm's presence check and reconcile_cron_state's fired/expired
# cleanup). Accepts EVERY real host `cron list` display form (all verified live 21.12):
#   bare ISO with offset     2026-12-21T11:01:00+01:00
#   bare ISO, no offset      2026-12-21T11:01:00   (Naive timestamps become aware in the
#   naive "YYYY-MM-DD HH:MM[:SS]"     CONFIGURED Hermes timezone, jobs.py #51021 — the host's
#   display "once at YYYY-MM-DD HH:MM" pinned zone, Europe/Warsaw on this host: +01/+02 DST
#                            per date; a naive form is therefore read as Europe/Warsaw, never
#                            as the controller process's local zone)
# Cron-expression schedules ("30 11 21 12 *", "30m", "every 360m", "every monday at 21:00",
# "in 30m") are NOT dates: class recurring/expr — never date-classified, never fired-cleanup'd
# as dates (a recurring job is PRESENT by definition). Fail-closed stays: unparseable ->
# "future" (never delete on parse failure) and ONE loud diagnostic line on stderr.
# now-epoch seam: NOW_EPOCH (when set) replaces time.time() for the past/future decision AND
# anchors naive-form wall-clock resolution (datetime.fromtimestamp) — the accelerated chain
# proof runs two full fire->cleanup->arm cycles with no real waiting and no live cron spam.
cron_when_class() {  # cron_when_class <schedule-token> -> stdout: past|future|recurring|expr ; 0 always (fail-soft leg)
  printf '%s' "$1" | CWC_EPOCH="${NOW_EPOCH:-}" python3 -c '
import sys, re
from datetime import datetime, timezone
try:
    from zoneinfo import ZoneInfo
    TZ = ZoneInfo("Europe/Warsaw")
except Exception:
    TZ = timezone.utc   # zoneinfo unusable: UTC is the documented degraded fallback
import time, os
raw = sys.stdin.read().strip()
e = os.environ.get("CWC_EPOCH", "")
try: now = datetime.fromtimestamp(float(e), TZ) if e else datetime.now(TZ)
except Exception: now = datetime.now(TZ)

def out(cls):
    print(cls); raise SystemExit(0)

s = raw
if s.lower().startswith("once at "):
    s = s[len("once at "):].strip()
elif s.lower() == "once":
    out("recurring")            # "once" alone is the one-shot REPEAT marker form, not a date
# OCR r7 F2 (1): canonical cron-expression detector — star, star/n (*/5), ranges (1-5),
# numeric lists (1,15), ? in dom/dow positions, name fields in dow/6th position; optional
# 6th field (as the old numeric-only detector tolerated). Any 5/6-field cron-shaped token is
# expression-class: NEVER date-classified, never fail-closed-cleaned (0 5 * * * used to
# survive only by a parse-failure accident). Date display forms can never fullmatch this
# shape (a space-date has colon/dash-structured tokens and only 2 fields), so precedence is safe.
CRON_F = r"(?:[0-9*?][0-9*?/,-]*[0-9*?-]|[0-9*?])"                          # one field, no names
CRON_N = r"(?:[0-9*A-Za-z?][0-9*A-Za-z?/,-]*[0-9*A-Za-z?-]|[0-9*A-Za-z?])"  # dow/6th: names ok
CRON_EXPR = rf"{CRON_F} {CRON_F} (?:\?|{CRON_F}) {CRON_F} (?:\?|{CRON_N})(?: {CRON_N})?"
if re.fullmatch(CRON_EXPR, s):
    out("expr")                 # canonical cron expression: expr class, never a date
elif re.fullmatch(r"@[a-z]+", s) or s.lower().startswith("every ") \
     or re.fullmatch(r"[0-9]+[mhds]", s) or re.fullmatch(r"in [0-9]+[mhds]", s):
    out("recurring")
try:
    if "T" in s:
        dt = datetime.fromisoformat(s)
    else:
        # OCR r7 F2 (2): the space-separated host display form now ALSO accepts a trailing
        # explicit offset (2026-07-20 11:01+02:00, real host shape) — spliced into the ISO
        # form so the stamp is OFFSET-AWARE exact (DST-exact vs the Europe/Warsaw now), not
        # rejected into the fail-closed branch. Forms WITHOUT offset stay naive == host
        # pinned zone (Europe/Warsaw). Genuinely unparseable tokens (including offset-SHAPED
        # garbage like +ZZ:zz) still raise -> fail-closed future + the loud diagnostic.
        m = re.fullmatch(r"(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}(?::\d{2})?)([+-]\d{2}:\d{2})?", s)
        if not m:
            raise ValueError(s)
        dt = datetime.fromisoformat(m.group(1) + "T" + m.group(2) + (m.group(3) or ""))
except Exception:
    sys.stderr.write("CRON: unparseable schedule form\n")
    out("future")               # fail-closed: unparseable == future, never delete on parse failure
if dt.tzinfo is None:
    dt = dt.replace(tzinfo=TZ)  # naive display form == host pinned zone (jobs.py #51021 semantics)
out("past" if dt <= now.astimezone(dt.tzinfo) else "future")
'
}
# f123 F1 — WATCHER RECOVERY (controller-side re-arm). The reconcile WATCHER leg historically
# only REPORTED ("re-arm is the tick instruction's Step 2") while the chatkind tick template
# carried no concrete arm command — a restored coordinator never re-armed the watcher
# (live 21.12: 6+ ticks, no arm). The controller now arms through the EXACT START-time arm
# form (SKILL.md chat-kind contract + the aro evidence ledger): the served per-campaign
# arm_watcher_wrapper.template instantiation — resolver -> quoted served watcher.env -> source
# (NO eval) -> pid/stamp recording -> exec into the SHIPPED bounded_watcher.sh. The wrapper is
# the one campaign-templated surface: it pins the watched worktree/jsonl/handle triplet and the
# watcher env, so the controller NEVER invents watcher parameters (brief F1(c): campaign-specific
# parameters taken from the served env). Lock discipline: the reconcile invocation already holds
# the per-campaign single-flight controller.lock (same lock as the restore send) — the pidfile/
# stamp writes and the spawn all happen INSIDE it; no served artifact is written outside the lock.
# F4: a live age-MISMATCHED pid is never killed (ownership elsewhere); only a dead pidfile —
# provably our own stale record — is replaced. The spawn is fully detached (setsid + stdio
# null'd): the watcher must survive THIS controller invocation, and it never inherits the
# lock fd (fd 42 closed) or the caller's pipes.
# portable elapsed-seconds probe: `ps -o etimes=` exists on Linux/procps; macOS /bin/ps has
# NO etimes keyword (it prints its keyword list and exits 1 — the ETIMES guard classifies
# that as wmatch=2 UNKNOWN). Fall back to BSD `etime` ([[DD-]HH:]MM:SS) parsed to seconds;
# a pid that exited between the probes yields "" -> UNKNOWN (fail-safe, unchanged).
ps_elapsed_secs() {  # ps_elapsed_secs <pid> -> seconds on stdout, "" on any failure/ambiguity
  local e
  e=$(ps -p "$1" -o etimes= 2>/dev/null | tr -d ' ') || e=""
  case "$e" in ''|*[!0-9]*) ;;
    *) printf '%s\n' "$e"; return 0;;
  esac
  e=$(ps -p "$1" -o etime= 2>/dev/null | tr -d ' ') || e=""
  case "$e" in
    *[!0-9:-]*|"") return 1;;          # junk/gone: UNKNOWN
    *-*) return 1;;                    # day-granularity: well past the 5s skew budget
  esac
  local days=0 hrs=0 mins=0 secs=0 rest="$e"
  case "$rest" in
    *:*:*) secs="${rest##*:}"; rest="${rest%:*}"; mins="${rest##*:}"; rest="${rest%:*}"; hrs="$rest";;
    *:*)  secs="${rest##*:}"; rest="${rest%:*}"; mins="$rest";;
    *) return 1;;
  esac
  case "$secs$mins$hrs" in *[!0-9]*) return 1;; esac
  printf '%s\n' $(( hrs * 3600 + mins * 60 + secs ))
}

# REPAIR-6 (option B) — STRICT IN-GRAMMAR DUTY-VALUE VALIDATION (operator-approved).
# Grammar = what the downstream parser represents: WATCHER_WATCHED is SPACE-SEPARATED
# (bounded_watcher.sh `read -r -a _items`), fields '|'-separated, serialized into
# campaign-chat.env single-quoted lines and instantiated into the wrapper double-quoted
# duty line. A duty value is VALID iff every byte is in the allowlist class: Unicode
# letters/digits + / . _ - ~ @ + , : % ( ) [ ]. ONE canonical predicate; this is the
# controller's BYTE-IDENTICAL twin of provision_served.sh's duty_validate — the suite's
# twin-equivalence leg diffs the TWIN-FINGERPRINT-marked bodies and asserts IDENTICAL
# verdicts over a shared value matrix (valid values incl. Cyrillic; each deny char;
# empty; '-').
# TWIN-FINGERPRINT:BEGIN duty_validate_v1 (byte-identical in provision_served.sh)
duty_ok() {  # duty_ok <value> -> rc 0 iff every byte is inside the duty grammar
  DUTY_ARG="$(printf '%s' "$1" | base64)" python3 -c 'import base64,re,sys,os
try:
    v = base64.b64decode(os.environ["DUTY_ARG"]).decode("utf-8")
except Exception:
    v = None
sys.exit(0 if v is not None and re.fullmatch(r"[\w/._~@+,:%()\[\]-]+", v) else 1)' 2>/dev/null
}
duty_validate() {  # duty_validate <field-name> <value> -> loud rc2 refuse outside the duty grammar
  duty_ok "$2" || { echo "FATAL: duty value for $1 is unrepresentable in the duty grammar (allowlist: Unicode letters/digits and /._-~@+,:%()[] only; no space, quote, pipe, dollar, backtick, backslash, control bytes) — refused before any artifact is written" >&2; exit 2; }
}
# TWIN-FINGERPRINT:END duty_validate_v1

reconcile_watcher_rearm() {  # reconcile_watcher_rearm <walive> <wmatch> -> prints the WATCHER verdict line; never aborts the reconcile
  local walive="$1" wmatch="$2"
  local WRAP S
  set +e
  # (a) a live age-matched watcher already exists — never duplicate (checked by the caller;
  # defensive re-check under the same facts)
  if [ "$walive" = "1" ] && [ "$wmatch" = "1" ]; then
    echo "WATCHER: ok (pid $WPID, age-match)"; set -e; return 0
  fi
  if [ "$walive" = "1" ] && [ "$wmatch" = "2" ]; then
    # live pid whose ownership cannot be verified (no ps etimes / no epoch record) —
    # fail-safe UNKNOWN: byte-identical FYI verdict, never armed-over, never killed.
    echo "WATCHER: alive (pid $WPID); start-match UNKNOWN on this host (no ps etimes or no epoch record) — operator FYI"
    set -e; return 0
  fi
  if [ "$walive" = "1" ]; then
    # (b) LIVE but mismatched: recycled/foreign pid — report, never kill, never overwrite the
    # pidfile (the record may be the OTHER owner's truth; F4).
    echo "WATCHER: arm REFUSED live-pid-mismatch (pid $WPID not age-matched; foreign/recycled process never killed — operator decides, F4)"
    set -e; return 0
  fi
  # dead or absent pidfile -> re-arm through the served wrapper (the START-time arm form).
  # f123 F1(iii)/(iv): ESTOP and an operator pause refuse the arm — arming monitoring during
  # an ESTOP or against an operator pause would re-launch watch processes the operator
  # explicitly stopped (pause wins, never self-released).
  if [ -f "${HERMES_HOME:-$HOME/.hermes}/ESTOP" ] || [ -f "$HOME/.hermes-next/ESTOP" ]; then
    echo "WATCHER: arm REFUSED estop (sentinel present — no monitoring arm under ESTOP)"; set -e; return 0
  fi
  if [ -n "${CAMPAIGN_STATE_PATH:-}" ] && [ -f "$CAMPAIGN_STATE_PATH" ]; then
    local sp_pause
    sp_pause=$(python3 -c 'import json,sys
try:
    p=(json.load(open(sys.argv[1])).get("pause") or {})
    print("held" if (p.get("active") is True and p.get("actor")=="operator") else "clear")
except Exception: print("clear")' "$CAMPAIGN_STATE_PATH" 2>/dev/null) || sp_pause="clear"
    [ "$sp_pause" = "held" ] && { echo "WATCHER: arm REFUSED operator-pause (STATE pause actor=operator stands — pause wins, never self-released)"; set -e; return 0; }
  fi
  WRAP="$SERVED/arm_watcher_wrapper.sh"
  # REPAIR-3/REPAIR-4: an ALREADY-EXISTING wrapper whose WATCHER_WATCHED is not a FULL
  # valid triplet is NOT readiness. The historical '-|-|-' placeholder keeps its exact
  # verdict; a MIXED triplet (any '-' or EMPTY or MISSING field — e.g. 'tree|-|handle')
  # gets the sibling verdict naming the defect, never an arm (it would ERROR-exit within
  # seconds). F4/guard order unchanged: ESTOP and operator pause were refused above.
  local WW_D WW_J WW_H WWRAP_LINE WW_RAW_D WW_RAW_J WW_RAW_H
  WW_D="full"; WW_J="full"; WW_H="full"
  if [ -f "$WRAP" ]; then
    # EXTRACTED: marker separates "a duty line exists" from "the duty line is EMPTY" —
    # an empty WATCHER_WATCHED value must classify as incomplete, never pass silently.
    WWRAP_LINE=$(sed -n 's/^[[:space:]]*\(export \)\{0,1\}WATCHER_WATCHED="\([^"]*\)".*$/EXTRACTED:\2/p' "$WRAP" 2>/dev/null | head -1)
    if [ -n "$WWRAP_LINE" ]; then
      WWRAP_LINE="${WWRAP_LINE#EXTRACTED:}"
      if [ -z "$WWRAP_LINE" ]; then
        WW_D="bad"; WW_J="bad"; WW_H="bad"   # empty duty line: no watchable target at all
      else
        WW_D="${WWRAP_LINE%%|*}"; WWRAP_LINE="${WWRAP_LINE#*|}"
        WW_J="${WWRAP_LINE%%|*}"
        WW_H="${WWRAP_LINE#*|}"
        WW_RAW_D="$WW_D"; WW_RAW_J="$WW_J"; WW_RAW_H="$WW_H"
        case "$WW_D" in ""|-*) WW_D="bad";; *) WW_D="ok";; esac
        case "$WW_J" in ""|-*) WW_J="bad";; *) WW_J="ok";; esac
        case "$WW_H" in ""|-*) WW_H="bad";; *) WW_H="ok";; esac
      fi
    elif grep -qE '^[[:space:]]*(export[[:space:]]+)?WATCHER_WATCHED=' "$WRAP" 2>/dev/null; then
      WW_D="bad"; WW_J="bad"; WW_H="bad"     # duty line present but unparsable/multi-line
    else
      :   # no duty line at all: legacy f1 fixture wrappers arm as today
    fi
    # REPAIR-6 (option B): deny bytes inside ANY WATCHER_WATCHED field are caught by this
    # completeness gate (byte-in-grammar check per RAW field value) with the named
    # refusal — a hand-forged wrapper is never armed.
    if [ "${WW_D:-}" = "ok" ] && ! duty_ok "$WW_RAW_D"; then WW_D="deny"; fi
    if [ "${WW_J:-}" = "ok" ] && ! duty_ok "$WW_RAW_J"; then WW_J="deny"; fi
    if [ "${WW_H:-}" = "ok" ] && ! duty_ok "$WW_RAW_H"; then WW_H="deny"; fi
  fi
  if [ -f "$WRAP" ] && grep -q -- '-|-|-' "$WRAP" 2>/dev/null; then
    echo "WATCHER: arm REFUSED wrapper-defective ($WRAP carries the '-'-'-' placeholder triplet — it ERROR-exits within seconds; run a FULL provision_served.sh provision <served> <run-tree> <writer-jsonl> <writer-handle> with the real handles (after removing the defective wrapper), or keep the watcher unarmed)"
    set -e; return 0
  fi
  if [ -f "$WRAP" ] && { [ "$WW_D" = "bad" ] || [ "$WW_D" = "deny" ] || [ "$WW_J" = "bad" ] || [ "$WW_J" = "deny" ] || [ "$WW_H" = "bad" ] || [ "$WW_H" = "deny" ]; }; then
    echo "WATCHER: arm REFUSED wrapper-incomplete ($WRAP carries an incomplete watcher duty triplet in existing wrapper — not readiness; re-provision with a full triplet; run-tree/jsonl/handle field states: ${WW_D}/${WW_J}/${WW_H}; state deny = a field byte is outside the duty grammar — unrepresentable)"
    set -e; return 0
  fi
  if [ ! -f "$WRAP" ] || [ ! -r "$WRAP" ]; then
    # f1prov recovery: the wrapper is a PROVISION-TIME artifact, but a surface
    # provisioned BEFORE this contract (pre-F1 install) can still be upgraded by its
    # OWN coordinator's controller: when the canonical provisioner sits next to THIS
    # controller (the pinned runtime layout) and a template triplet is derivable,
    # provision the missing wrapper ONCE (recovery re-provision; the provisioner is
    # idempotent and never touches a live watcher) and CONTINUE into the arm leg.
    # Guards stay ahead of this call (ESTOP, operator pause refused above); the
    # provisioner only ever writes THIS surface's served dir — it never auto-mutates
    # a foreign served dir (the reconcile of campaign A never provisions campaign B's
    # surface; the served dir here is the one THIS invocation was pinned to).
    # REPAIR-3 HIGH-1 — the recovery leg distinguishes THREE states; it NEVER instantiates
    # the wrapper with a fictitious durable triplet and NEVER reports armed for a watcher
    # whose checks cannot pass:
    #   (a) NO WRITER DUTY on this surface — neither the served env nor an adjacent live
    #       writer worktree yields a trustable watched target -> the honest no-duty verdict
    #       (loud FYI; the arm is skipped, the wrapper is not instantiated);
    #   (b) WRITER DUTY required but the durable triplet is absent/incomplete/untrustworthy
    #       -> explicit REFUSED verdict naming the operator action (a full provision_served.sh
    #       run with the real handles). "-"-fields are NOT "-"-semantics here: inside this
    #       recovery decision a "-" triplet means "not provisioned", never "pure slice
    #       watcher" (a wrapper instantiated -|-|- would ERROR-exit within seconds —
    #       bounded_watcher treats "-" as a literal worktree path — and an in-reconcile
    #       re-instantiation can never upgrade it: the provisioner is idempotent and never
    #       re-instantiates an existing wrapper. The upgrade path is the FULL provisioner run
    #       or the honest no-duty verdict, never this recovery arm).
    #   (c) a VALID full triplet (trustable watched writer worktree + session jsonl + handle
    #       evidence derivable from THIS surface's pins/environment) -> recovery provisions
    #       with the REAL triplet and arms as today.
    # An ALREADY-EXISTING defective wrapper ("-|-|" inside) is NOT readiness: the arm refuses
    # it loudly (same operator action) — never re-instantiated blindly (idempotent
    # provisioner), never armed-over.
    local PROV RT_JSONL RT_TREE PROV_OUT WATCH_DUTY RT_HANDLE
    PROV="$(cd "$(dirname "$0")" && pwd -P)/provision_served.sh"
    # Writer-duty evidence, in priority order (all sources are pins/verifiable facts —
    # ambient values never steer a pin):
    #   1. the served chatkind_loop_instruction.md instantiation, when THIS controller wrote
    #      the watched-worktree trio into it (a full provisioner run did — trustable);
    #   2. the RECON_WATCH_RUN_TREE/RECON_WATCH_JSONL/RECON_WATCH_HANDLE served env pins
    #      (a full provisioner surface records them in campaign-chat.env; read like every
    #      pin — sourced from the served file only).
    # Anything else: no trustable writer duty on THIS surface -> state (a).
    RT_TREE=""; RT_JSONL=""; RT_HANDLE=""
    if [ -f "$SERVED/campaign-chat.env" ]; then
      RT_TREE=$(sed -n "s/^ARO_WATCH_RUN_TREE='\(.*\)'\$/\1/p" "$SERVED/campaign-chat.env" 2>/dev/null | head -1)
      RT_JSONL=$(sed -n "s/^ARO_WATCH_WRITER_JSONL='\(.*\)'\$/\1/p" "$SERVED/campaign-chat.env" 2>/dev/null | head -1)
      RT_HANDLE=$(sed -n "s/^ARO_WATCH_WRITER_HANDLE='\(.*\)'\$/\1/p" "$SERVED/campaign-chat.env" 2>/dev/null | head -1)
    fi
    # REPAIR-6 (option B) — site 2: hand-edited ARO_WATCH_* pins are validated at the
    # RECOVERY READ, BEFORE any wrapper instantiation / re-pin / watcher launch. A pin
    # value outside the duty grammar (space/quote/pipe/dollar/backtick/backslash/control
    # byte) cannot survive the downstream grammars (space-separated WATCHER_WATCHED items,
    # '|'-fields, single-quoted env lines, double-quoted wrapper line): the refusal is
    # LOUD and names the offending field + the deny reason. No wrapper is instantiated,
    # no pin re-written, nothing armed.
    if [ -n "$RT_TREE" ] && ! duty_ok "$RT_TREE"; then
      echo "WATCHER: arm REFUSED duty-pin-unrepresentable (hand-edited/foreign ARO_WATCH_RUN_TREE pin is outside the duty grammar — allowlist: Unicode letters/digits and /._-~@+,:%()[] only, no space/quote/pipe/dollar/backtick/backslash/control bytes; run-tree: '$RT_TREE'; operator re-provisions with a full in-grammar triplet)"; set -e; return 0
    fi
    if [ -n "$RT_JSONL" ] && ! duty_ok "$RT_JSONL"; then
      echo "WATCHER: arm REFUSED duty-pin-unrepresentable (hand-edited/foreign ARO_WATCH_WRITER_JSONL pin is outside the duty grammar — allowlist: Unicode letters/digits and /._-~@+,:%()[] only, no space/quote/pipe/dollar/backtick/backslash/control bytes; writer-jsonl: '$RT_JSONL'; operator re-provisions with a full in-grammar triplet)"; set -e; return 0
    fi
    if [ -n "$RT_HANDLE" ] && ! duty_ok "$RT_HANDLE"; then
      echo "WATCHER: arm REFUSED duty-pin-unrepresentable (hand-edited/foreign ARO_WATCH_WRITER_HANDLE pin is outside the duty grammar — allowlist: Unicode letters/digits and /._-~@+,:%()[] only, no space/quote/pipe/dollar/backtick/backslash/control bytes; writer-handle: '$RT_HANDLE'; operator re-provisions with a full in-grammar triplet)"; set -e; return 0
    fi
    # REPAIR-4 G2: ANY pin present means writer duty EXISTS on this surface — the
    # no-duty ("no writer duty derivable") wording is only for the TRUE no-pin case.
    RT_HAS_DUTY=0
    if [ -n "$RT_TREE" ] || [ -n "$RT_JSONL" ] || [ -n "$RT_HANDLE" ]; then
      RT_HAS_DUTY=1
    fi
    WATCH_DUTY="none"
    if [ "$RT_HAS_DUTY" = "1" ]; then
      # SOME duty evidence exists — the full triplet is required (state b/c decision).
      if [ -n "$RT_TREE" ] && [ -n "$RT_JSONL" ] && [ -n "$RT_HANDLE" ] \
         && [ ! "${RT_TREE}" = "-" ] && [ ! "${RT_JSONL}" = "-" ] && [ ! "${RT_HANDLE}" = "-" ] \
         && [ -d "$RT_TREE" ] && [ -d "$RT_TREE/.git" -o -f "$RT_TREE/.git" ] \
         && [ -f "$RT_JSONL" ]; then
        WATCH_DUTY="full"        # (c): trustable, complete, resolvable triplet
      else
        WATCH_DUTY="required"    # (b): duty present, triplet absent/incomplete/untrustworthy
      fi
    fi
    # (the defective-wrapper refusal ran ABOVE, before this branch — every path covered)
    # REPAIR-3: the legacy byte-identical verdicts stand on the RECOVERY-INFEASIBLE surface
    # (no provisioner/runtime.json — the pre-F1 shapes keep their exact lines; pair_ab
    # legacy_no_refusal + the frozen no-refusal legs depend on them). The three-state
    # classification applies on the FEASIBLE recovery surface only.
    if [ ! -x "$PROV" ] || [ ! -f "$SERVED/runtime.json" ]; then
      # REPAIR-4 G2: duty pins present + wrapper absent is operator-actionable PENDING
      # duty — NEVER the no-duty wording and never a silent FYI (the pins exist on BOTH
      # feasible and recovery-infeasible surfaces). Wording constraint: this verdict must
      # not carry the legacy line's terms (the honest-no-duty wording stays exclusive to
      # the true no-pin surface). The byte-identical legacy lines stand ONLY on the
      # true no-pin surface (pair_ab legacy_no_refusal, frozen no-refusal legs).
      if [ "$RT_HAS_DUTY" = "1" ]; then
        echo "WATCHER: pending duty — the served ARO_WATCH_* pins carry an incomplete duty triplet (not readiness; re-provision with a full triplet); run-tree/jsonl/handle: '${RT_TREE:-}'/'${RT_JSONL:-}'/'${RT_HANDLE:-}'"
      elif [ ! -f "$SERVED/watcher.pid" ]; then
        # NO pidfile AND no wrapper AND no recovery surface: the byte-identical legacy
        # FYI verdict stands (no arm attempt was possible; nothing refused).
        echo "WATCHER: dead or pid-mismatch (walive=$walive wmatch=$wmatch) — no served arm_watcher_wrapper.sh: watcher surface not provisioned (operator FYI, not a controller send)"
      else
        echo "WATCHER: arm REFUSED watcher-env-missing (dead pidfile stands — no served arm_watcher_wrapper.sh to re-arm through; operator arms per the START checklist)"
      fi
      set -e; return 0
    fi
    if [ "$WATCH_DUTY" = "none" ]; then
      # (a) NO writer duty on a FEASIBLE recovery surface: the honest loud verdict — no arm
      # attempt, no wrapper invented, no '-'-triplet instantiation. (Reachable ONLY with
      # zero ARO_WATCH_* pins — any pin routes to pending/required above.)
      if [ ! -f "$SERVED/watcher.pid" ]; then
        echo "WATCHER: dead or pid-mismatch (walive=$walive wmatch=$wmatch) — no served arm_watcher_wrapper.sh and no writer duty derivable on this surface (no ARO_WATCH_* pins): pure slice-watcher duty NOT inferred — watcher surface not provisioned for a watched writer (operator FYI, not a controller send; a full provision_served.sh run with real handles arms the watched writer)"
      else
        echo "WATCHER: arm REFUSED watcher-env-missing (dead pidfile stands — no served arm_watcher_wrapper.sh to re-arm through and no writer duty derivable on this surface: no ARO_WATCH_* pins; operator arms per the START checklist)"
      fi
      set -e; return 0
    fi
    if [ "$WATCH_DUTY" = "required" ]; then
      # (b) duty required, triplet untrustworthy: explicit REFUSED (never a doomed arm).
      echo "WATCHER: arm REFUSED triplet-incomplete (writer duty required on this surface but the durable triplet is absent/incomplete/untrustworthy — run-tree/jsonl/handle: '${RT_TREE:-}'/'${RT_JSONL:-}'/'${RT_HANDLE:-}'; operator runs a FULL provision_served.sh provision <served> <run-tree> <writer-jsonl> <writer-handle>)"
      set -e; return 0
    fi
    # (c) full valid triplet: recovery provisioning with the REAL handles.
    # ARO_PROV_SKIP_HASHPIN: THIS invocation already holds the served single-flight
    # lock AND verified its own SHA (verify_hash_record ran before the watcher leg) —
    # a nested hash-pin would dead-lock on our own lock and refuse. The drift record
    # is caller-owned on this path; the provisioner only asserts it exists.
    if PROV_OUT=$(ARO_PROV_SKIP_HASHPIN=1 bash "$PROV" provision "$SERVED" "$RT_TREE" "$RT_JSONL" "$RT_HANDLE" 2>&1) && [ -f "$WRAP" ]; then
      echo "WATCHER: wrapper provisioned by recovery (provision_served.sh; full durable triplet from the served pins — arm proceeds)"
    else
      echo "WATCHER: arm REFUSED wrapper-recovery-failed (provision_served.sh could not instantiate the wrapper — served pins/template missing; operator provisions per the START checklist)$( [ -n "${PROV_OUT:-}" ] && printf ' — %s' "$(printf '%s' "$PROV_OUT" | tail -1)")"
      set -e; return 0
    fi
  fi
  bash -n "$WRAP" 2>/dev/null || { echo "WATCHER: arm REFUSED wrapper-unparsable (bash -n failed on $WRAP)"; set -e; return 0; }
  # detached spawn: own session (setsid where available), stdio detached, lock fd closed.
  # stdout/stderr ride the watcher's own event log (the wrapper execs bounded_watcher.sh with
  # WATCHER_EVENT_LOG pinned); nothing of THIS invocation's stdio reaches the watcher.
  if command -v setsid >/dev/null 2>&1; then
    ( exec 42>&- </dev/null >/dev/null 2>&1; exec setsid bash "$WRAP" ) &
  else
    ( exec 42>&- </dev/null >/dev/null 2>&1; exec bash "$WRAP" ) &   # Linux without setsid (defensive; setsid ships everywhere the controller is supported)
  fi
  local NEWPID=$!
  disown "$NEWPID" 2>/dev/null || true
  # REPAIR-4 (compat): record the spawn FACT before the confirm poll. The template wrapper
  # records its own pid/stamp at exec, but a minimal/indented wrapper may exec straight into
  # the watcher body and leave the stale record standing — the poll below would then refuse
  # an arm that in fact launched. NEWPID IS the watcher pid (exec preserves it) and the
  # epoch is its start: the same two facts the wrapper would write; a wrapper-side record
  # overwrites ours with equivalent values (F4: replacing the dead stale record we own).
  local SPAWN_T0
  SPAWN_T0=$(date +%s)
  printf '%s\n' "$NEWPID" > "$SERVED/watcher.pid" 2>/dev/null || true
  printf '%s\n' "$SPAWN_T0" > "$SERVED/watcher.started" 2>/dev/null || true
  # (d) verify with the SAME age-match logic as the healthy leg: the wrapper records ITS pid
  # (exec preserves it) into watcher.pid + watcher.started; if the record is not (yet) ours,
  # the poll window decides arm-unconfirmed — the verdict is the loud operator surface.
  local verified="" i etimes rec diffp
  for i in 1 2 3 4 5 6 7 8 9 10; do
    [ -r "$SERVED/watcher.pid" ] || { sleep 1; continue; }
    NEWPID=$(cat "$SERVED/watcher.pid" 2>/dev/null); WSTART=$(cat "$SERVED/watcher.started" 2>/dev/null)
    case "$NEWPID" in ""|*[!0-9]*) NEWPID="";; esac
    case "$WSTART" in ""|*[!0-9]*) WSTART="";; esac
    [ -n "$NEWPID" ] || { sleep 1; continue; }
    kill -0 "$NEWPID" 2>/dev/null || { sleep 1; continue; }
    ETIMES=$(ps_elapsed_secs "$NEWPID") || ETIMES=""
    case "$ETIMES" in ''|*[!0-9]*) ETIMES="";; esac
    if [ -n "$ETIMES" ] && [ -n "$WSTART" ]; then
      rec=$(( $(date +%s) - WSTART )); [ "$rec" -ge 0 ] || rec=0
      diffp=$(( ETIMES - rec )); [ "$diffp" -lt 0 ] && diffp=$((-diffp))
      if [ "$diffp" -le 5 ]; then verified=1; break; fi
    fi
    sleep 1
  done
  if [ "$verified" = "1" ]; then
    echo "WATCHER: armed (pid $NEWPID)"
  else
    echo "WATCHER: arm REFUSED not-confirmed (spawned wrapper did not record an age-matched pid within 10s — check $SERVED/watcher-events.jsonl / wrapper stderr; dead pidfile stands)"
  fi
  set -e
  return 0
}
# hermes cron binary: the served pin ONLY (A8 M2, ocr r5 — dir 23/header invariant: ambient
# values must never satisfy a pin; a PATH-resolved fallback would execute an ambient binary
# with full campaign identity). HERMES_BIN is unset pre-source (M4) and stays unset unless the
# served file pins it; no pin / pinned file missing => loud exit 2.
HERMES_BIN="${CAMPAIGN_HERMES_BIN:-${HERMES_BIN:-}}"
[ -n "$HERMES_BIN" ] || { echo "FATAL: hermes binary not pinned (set CAMPAIGN_HERMES_BIN in campaign-chat.env, dir 23)"; exit 2; }
[ -f "$HERMES_BIN" ] || { echo "FATAL: pinned hermes binary missing: $HERMES_BIN"; exit 2; }
# `reconcile` — the W3 executor. Order: identity gate -> watcher -> loop row table -> cron.
# Restore actions run through the SAME bounded send+confirm machinery as the legacy commands
# (one action per invocation per row class: exactly-once semantics per seam — a second
# reconcile run re-evaluates and reports no-op/hold). Action mapping (matrix AC4):
#   active+correct -> no-op          active+wrong -> controller `set` (replace once)
#   paused auto+executing, budget -> `set --forever` re-arm (max_ticks=0 same step, dir 9)
#   paused auto+executing, schedule -> controller `resume`
#   paused unmarked / marker-STATE-disagree / 2nd cleared / foreign -> HOLD/REFUSE, NO send
#   absent/cleared(first)/own-done+executing -> controller `set` (arm/restore once)
cmd_reconcile() {
  # ocr r2 low: the CLI positional wins over any ambient env — an explicit `reconcile cron <instr>`
  # must not silently run whatever surface a stale RECONCILE_SURFACE names (env stays the override
  # seam for harness use only, i.e. when NO positional word is given).
  local surface="session" raw decision="active" action=""
  case "${1:-}" in session|cron|detached) surface="$1";; *) surface="${RECONCILE_SURFACE:-session}";; esac
  local instr="${2:-}"; local secs_arg="${3:-}"   # called as cmd_reconcile <surface> <instr> [interval]; EMPTY = defaulted (A9 H1, ocr r6 — the dispatch no longer masks it with 30m)
  # M2 (ocr r4) + A9 H1 (ocr r6): distinguish EXPLICIT from DEFAULTED interval args — the
  # decision table compares the required interval ONLY when the caller passed an explicit
  # arg (any value, including 30m); a defaulted arg must not reclassify (and must not
  # rewrite the durable interval in a prompt-only replace).
  INSTR_SECS_REQ=""
  if [ -n "${3:-}" ]; then
    INSTR_SECS_REQ=$(parse_interval_secs "$3")
    case "$INSTR_SECS_REQ" in ""|BAD|*[!0-9]*) INSTR_SECS_REQ="";; esac
  fi
  [ -n "$instr" ] && [ -f "$instr" ] || { echo "REFUSED: reconcile needs an instruction path (arg 4, or arg 3 when no surface word is given)"; exit 3; }
  ROW_ST=""  # GLOBAL (no local): the restore-confirm case block below the dispatch reads it
             # for the cleared-re-arm exactly-once carrier — function locals would die here.
  verify_hash_record
  identity_gate "$surface"
  echo "IDENTITY: ok ($surface surface, chat $OWN_CHAT_ID)"
  # --- watcher check INDEPENDENT of the loop row (pidfile + alive + start-match) ---
  # M2 (ocr r2): portable start-match via AGE COMPARISON, no lstart parsing. The arm-time record
  # (watcher.started, epoch) and `ps -o etimes=` (elapsed seconds, macOS + modern Linux ps) give
  # two independent ages of the same process; a live pid whose ages agree within the skew window
  # is THE armed watcher, a recycled pid's ages disagree wildly. No date dialects involved — the
  # A4 lstart/epoch parser was dead on GNU/Linux (date -d never reads stdin; -j/-f is BSD-only).
  # etimes missing (exotic ps) or arithmetic fault -> wmatch=2 UNKNOWN, fail-safe (never false-
  # healthy), verdict line says so.
  local WPID WSTART walive=0 wmatch=0 ETIMES AGE_REC AGE_DIFF
  if [ -f "$SERVED/watcher.pid" ]; then
    WPID=$(cat "$SERVED/watcher.pid" 2>/dev/null); WSTART=$(cat "$SERVED/watcher.started" 2>/dev/null)
    case "$WPID" in ""|*[!0-9]*) WPID="";; esac
    if [ -n "$WPID" ] && kill -0 "$WPID" 2>/dev/null; then
      walive=1
      ETIMES=$(ps_elapsed_secs "$WPID") || ETIMES=""   # A8 M4 (ocr r5): watcher may die between kill -0 and ps (TOCTOU) — non-zero rc = dead, not an errexit abort; f123 F1: portable etimes/etime probe (macOS /bin/ps has no etimes keyword)
      case "$ETIMES" in ''|*[!0-9]*) ETIMES="";; esac
      case "$WSTART" in ''|*[!0-9]*) WSTART="";; esac
      if [ -n "$ETIMES" ] && [ -n "$WSTART" ]; then
        AGE_REC=$(( $(date +%s) - WSTART ))
        [ "$AGE_REC" -ge 0 ] || AGE_REC=0   # clock skew / future stamp: clamp, never negative-match
        AGE_DIFF=$(( ETIMES - AGE_REC )); [ "$AGE_DIFF" -lt 0 ] && AGE_DIFF=$((-AGE_DIFF))
        [ "$AGE_DIFF" -le 5 ] && wmatch=1 || wmatch=0   # 5s skew budget: ps sampling vs stamp write
      else
        wmatch=2   # no etimes on this ps, or unparsable/missing record — UNKNOWN, fail-safe
      fi
    fi
  fi
  if [ "$walive" = 1 ] && [ "$wmatch" = 1 ]; then echo "WATCHER: ok (pid $WPID, age-match)"
  elif [ "$walive" = 1 ]; then
    # f123 F1: BOTH live-unmatched classes route through the re-arm gate — a live but
    # age-MISMATCHED pid (wmatch=0) is a recycled/foreign process, a live pid whose start
    # can't be verified (wmatch=2) is fail-safe UNKNOWN: NEITHER may be armed-over or killed.
    # The gate prints the exact FYI line for wmatch=2 (byte-identical to the pre-F1 verdict),
    # the REFUSED line for wmatch=0.
    reconcile_watcher_rearm "$walive" "$wmatch"
  else
    # f123 F1: dead/absent pidfile is the controller's OWN stale record (its pid, its stamp,
    # written by the arm form the campaign uses) -> REPLACE it by re-arming.
    reconcile_watcher_rearm "$walive" "$wmatch"
  fi
  # --- loop row decision table on the RAW status, OWN rows only (route.chat_id == own) ---
  raw=$(meta_value "loop:$SESSION_ID") || { echo "FATAL: loop row read failed (reconcile)" >&2; exit 2; }
  if [ -n "$raw" ]; then
    # M8 (ocr r1): under set -e a bare `read_own_row loop` returning 2 aborts the shell BEFORE
    # `local rrc=$?` runs — the guard was unreachable. Shield the call so the fault is classified
    # here with the fail-closed verdict instead of a silent exit-2 shell abort.
    rrc=0; read_own_row loop || rrc=$?
    [ "$rrc" = 2 ] && { echo "FATAL: malformed own loop row — fail-closed hold" >&2; exit 2; }
    if [ -n "$ROUTE_CHAT_ID" ]; then
      if row_is_pair_bound_own "$ROUTE_CHAT_ID"; then
        echo "ROW: own (pair-bound route.chat_id $ROUTE_CHAT_ID = verified pair route = send $CAMPAIGN_CHAT_ID) — pair-bound ownership (F4 unchanged)"
      elif [ -n "$OWN_CHAT_ID" ] && [ "$ROUTE_CHAT_ID" = "$OWN_CHAT_ID" ]; then
        :   # legacy own row: falls through to the decision table unchanged
      else
        # L10 (ocr r4): the foreign-row exit runs the cron leg too — dir 19 arms/verifies the
        # 11:01 return one-shot at EVERY lifecycle seam; the leg is fail-soft and only ever
        # touches own-prefixed jobs (F4), so a foreign-row campaign never skips the operator arm.
        if [ "${ARO_RECONCILE_SKIP_CRON:-0}" != "1" ]; then
          reconcile_cron_state
        fi
        echo "ROW: foreign (route.chat_id $ROUTE_CHAT_ID != own $OWN_CHAT_ID) — read-only fact, never modified (F4)"; echo "VERDICT: reconciled"; exit 0
      fi
    fi
  fi
  ROW_ST=$(row_raw_status loop) || { echo "FATAL: raw status read failed (reconcile)" >&2; exit 2; }
  # SECS/WIRE_PROMPT for the restore sends ride the `set` parser defaults (30m);
  # reconcile's decision table keys the instruction-match on the reconcile arg.
  SECS=$(parse_interval_secs "$secs_arg") || SECS="BAD"
  if [ "$SECS" = "BAD" ]; then
    # A9 H1 (ocr r6): an ABSENT caller interval is legitimate (defaulted tick) — the wire
    # prompt text still needs a token, so the contract default applies HERE ONLY
    # (classification INSTR_SECS_REQ and the restore INTERVAL never see this value).
    [ -n "$secs_arg" ] || SECS=$(parse_interval_secs "30m") || SECS="BAD"
  fi
  [ "$SECS" != "BAD" ] || { echo "REFUSED: unusable reconcile interval '$secs_arg'"; exit 3; }
  WIRE_PROMPT="Run the ACD watch-shift: read $instr and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
  # H3 (ocr r1): a FATAL branch of loop_decision writes to STDERR and exits 2 — stdout is EMPTY
  # on that path, so a bare `|| decision=$?` would replace the decision text with "2", skip the
  # FATAL arm, still arm the cron leg and end with VERDICT: reconciled (fail-open). Capture with
  # the fail-closed idiom: any non-zero status = decision-table fault = loud exit 2 BEFORE any
  # side effect (no cron arm, no send, never a success verdict on a hold).
  if ! decision=$(loop_decision "$ROW_ST"); then
    echo "FATAL: reconcile decision fault (unreadable row or pause origin) — fail-closed hold" >&2
    exit 2
  fi
  case "$decision" in
    HOLD:*|REFUSE:*|FATAL:*)
      # ocr r3 low: run the cron leg BEFORE a hold/refuse exit too (dir 19 promises the 11:01
      # return one-shot armed/verified at EVERY lifecycle seam — a held/manual-paused campaign
      # is exactly when the operator-return one-shot matters; the leg is fail-soft by contract),
      # and end with a machine-readable VERDICT line (consumers key on it; exit code still
      # distinguishes REFUSE=3 / HOLD=0).
      if [ "${ARO_RECONCILE_SKIP_CRON:-0}" != "1" ]; then
        reconcile_cron_state
      fi
      echo "ROW: $decision"
      case "$decision" in
        HOLD:*) echo "VERDICT: held"; exit 0;;
        REFUSE:*) echo "VERDICT: refused"; exit 3;;
        *) exit 2;;   # FATAL:* cannot appear here (captured above) — defensive
      esac;;
  esac
  action="${decision##*|}"   # decision format: "<one-line report>|<send action>"; no "|" = no send
  echo "ROW: ${decision%%|*}"
  # --- cron verification AFTER the row table, BEFORE any restore send (dir 19: idempotent) ---
  if [ "${ARO_RECONCILE_SKIP_CRON:-0}" != "1" ]; then
    reconcile_cron_state
  fi
  case "$decision" in *\|*) ;; *) echo "VERDICT: reconciled"; exit 0;; esac
  # M2: only the active+wrong class legitimately REPLACES the durable configuration (interval);
  # every restore class (budget/cleared/own-done/absent-arm) re-arms with the captured interval.
  case "$decision" in
    wrong-instruction-or-interval*) RESTORE_REPLACE_CONFIG=1;;
    *) RESTORE_REPLACE_CONFIG=0;;
  esac
  # --- perform the restore through the bounded send+confirm path (one action) ---
  ARO_RESTORE_ACTION="$action"
  return 0
}
loop_decision() {  # loop_decision <raw-status> -> one-line decision; ACTION:<text>|<send-text> when a restore send is due
  local st="$1"
  case "$st" in
    active)
      # M2 (ocr r4): the interval half of the classification keys the REQUIRED instruction
      # interval — INSTR_SECS_REQ captured by the reconcile dispatch when the caller passed an
      # explicit interval arg (any value) — never ROW_INTERVAL_SECS (read from the very field
      # check_loop_row compares: tautological, interval drift was undetectable). No explicit
      # interval arg => the REQUIRED interval is the durable one ("" disables the interval
      # check): classification is prompt-only and an interval-only drift cannot reclassify.
      if [ -n "${INSTR_SECS_REQ:-}" ]; then
        if check_loop_row "$WIRE_PROMPT" "$INSTR_SECS_REQ" active; then echo "no-op: own loop active and correct"
        else echo "wrong-instruction-or-interval — replace ONCE|set"; fi
      else
        if check_loop_row "$WIRE_PROMPT" "${ROW_INTERVAL_SECS:-$SECS}" active; then echo "no-op: own loop active and correct"
        else echo "wrong-instruction-or-interval — replace ONCE|set"; fi
      fi;;
    paused)
      # M1 (ocr r1): the pause-origin carrier is the SERVED FILE <served>/pause_origin.json —
      # the read-only-DB invariant forbids a state_meta carrier, so the reader must NOT go
      # through meta_value. Read the file read-only; unreadable/malformed = FATAL (fail-closed).
      local origin marker_state lifecycle
      if [ -f "$SERVED/pause_origin.json" ]; then
        origin=$(cat "$SERVED/pause_origin.json" 2>/dev/null) || { echo "FATAL: pause_origin read failed" >&2; exit 2; }
      else
        origin=""   # no marker file = unmarked pause = manual/user pause = HOLD (fail-safe)
      fi
      if [ -z "$origin" ]; then echo "HOLD: paused unmarked (manual/user pause) — never resumed"; return 0; fi
      marker_state=$(json_field "$origin" actor) || { echo "FATAL: pause_origin malformed" >&2; exit 2; }
      [ "$marker_state" = "auto" ] || { echo "HOLD: pause origin actor '$marker_state' — not auto-resumable"; return 0; }
      lifecycle=$(STATE_LIFECYCLE)
      [ "$lifecycle" = "executing" ] || { echo "REFUSE: pause origin auto but STATE lifecycle '$lifecycle' disagrees — operator notify (never a PASS)"; return 0; }
      case "$ROW_PAUSED_REASON" in
        *"tick budget exhausted"*)
          echo "budget-exhausted — re-set with max_ticks=0 in the SAME step (never a bare resume, dir 9)|set";;
        *)
          # M4 (ocr r2): the paused_reason wording is loops.py's, outside this repo — classify
          # ALSO from the durable fields: both counters present and fired >= max = budget class,
          # regardless of wording. A bare resume does not reset ticks_fired (loops.py:481-489),
          # so misrouting budget into the schedule branch would violate dir 9 with a false
          # 'restored' verdict.
          if [ -n "${ROW_TICKS:-}" ] && [ -n "${ROW_MAX_TICKS:-}" ] && [ "${ROW_MAX_TICKS:-0}" != "0" ] \
             && awk -v a="${ROW_TICKS}" -v b="${ROW_MAX_TICKS}" 'BEGIN { exit !(a+0 >= b+0) }'; then
            echo "budget-exhausted (ticks_fired >= max_ticks) — re-set with max_ticks=0 in the SAME step (never a bare resume, dir 9)|set"
          else
            echo "schedule pause (auto origin, STATE executing) — resume ONCE|resume"
          fi;;
      esac;;
    absent) echo "absent — arm once|set";;
    cleared)
      if [ -f "$SERVED/.cleared_rearm_used" ]; then echo "REFUSE: cleared already re-armed once (carrier marker present) — self-healing: a failed prior attempt released this budget; this refuse is a genuine second cleared event — operator recovery: rm '$SERVED/.cleared_rearm_used'"; return 0; fi
      echo "cleared — re-arm ONCE (carrier released on any unconfirmed attempt; re-armable per event)|set";;
    done)
      local lifecycle; lifecycle=$(STATE_LIFECYCLE)
      if [ "$lifecycle" = "executing" ]; then echo "own-done + STATE executing (permitted continuation, R-C3/R-C4 class) — restore ONCE|set"
      else echo "HOLD: own-done + STATE lifecycle '$lifecycle' — not a permitted continuation"; fi;;
    *) echo "FATAL: unreadable raw status '$st' — fail-closed hold" >&2; exit 2;;
  esac
}
rc_clear_after_fetch() {  # r2 leak-fix: post-fetch record removal — run after ANY listing fetch whose result window has closed and no parse_rc_clear/sweep follows (MEDIUM r2: post-sweep fetches republished chf-list-rc.$$ with nothing downstream to remove it — arm/confirm :1135, fired-removal confirm :1075, the FAULT-verdict probe :1092 — a fresh class record LEAKED on every such reconcile; harness 4caaf67 chf_rca_record_published expected 0 got 1). Pure telemetry: rm the $$-keyed record, reset PARSE_RC to the ok default. Advisory like the whole record path (rm -f ... || true): never aborts the fail-soft cron leg. Callers here are single-shell (no subshell), so the rm lands in the real file.
  parse_rc_clear
}
# FIX-ROUND-2 DEFECT 2: the final reconcile verdict must never claim healthy autonomy
# when NO confirmed active return mechanism exists. CRON_RETURN_STATE is decided by the
# cron-leg classification pass:
#   absent  — nothing listed, or fired/completed rows removed/re-armed;
#   dormant — a one-shot IS listed but disabled/paused/undeliverable (it never fires);
#   unknown — a one-shot IS listed but its ADDRESSEE is unverifiable on this surface
#             (REPAIR-3: origin without a witnessed create-origin, or a platform: token
#             with no own-platform evidence — honest diagnostic, never present/dormant);
#   present — active-and-enabled on a VERIFIED own addressee (never DEGRADED from the leg).
# cron_chain_state_line prints the DEGRADED verdict (with the reason) when the state is
# absent/dormant/unknown AND no live watcher (current pidfile probe — the WATCHER leg above may
# have just re-armed one, and that fresh mechanism is real) AND no active loop row. It is
# wired at EVERY leg exit that can leave no mechanism: the dormant verdict, the failed
# fired/completed removals, and the failed/unconfirmed live arm. A test-mode marker or a
# confirmed live create IS a modeled mechanism — no DEGRADED there. The dormant leg always
# runs BEFORE any restore send: on the combo fixture (dormant cron + dead watcher + arm
# class) the DEGRADED reason precedes the send and stays visible in the final verdict
# window. Nested `local` never re-executes a function body, so this helper lives at TOP
# level (the in-function definition was dead code — command not found at every call site).
cron_chain_state_line() {
  local W_PID_NOW="" W_LIVE=0
  if [ -f "$SERVED/watcher.pid" ]; then W_PID_NOW=$(cat "$SERVED/watcher.pid" 2>/dev/null); fi
  case "$W_PID_NOW" in ""|*[!0-9]*) W_PID_NOW="";; esac
  if [ -n "$W_PID_NOW" ] && kill -0 "$W_PID_NOW" 2>/dev/null; then W_LIVE=1; fi
  [ "$CRON_RETURN_STATE" != "present" ] || return 0
  [ "$W_LIVE" != "1" ] || return 0
  [ "$(row_state loop)" != "active" ] || return 0
  if [ "$CRON_RETURN_STATE" = "unknown" ]; then
    # REPAIR-3: an UNVERIFIABLE-ADDRESSEE row is no confirmed mechanism — say degraded AND
    # name the honest reason (never binned dormant, never counted present).
    echo "CHAIN: DEGRADED — return one-shot addressee unverifiable on this surface (no confirmed mechanism), no active loop, no live watcher — autonomy degraded, operator return NOT scheduled"
  elif [ "$CRON_RETURN_STATE" = "dormant" ]; then
    echo "CHAIN: DEGRADED — return one-shot dormant (paused/disabled; manual pause wins, no duplicate created), no active loop, no live watcher — autonomy degraded, operator return NOT scheduled"
  else
    echo "CHAIN: DEGRADED — no enabled return one-shot, no active loop, no live watcher — autonomy degraded, operator return NOT scheduled"
  fi
  return 0
}
reconcile_cron_state() {  # verify/arm the 11:01 return one-shot (dir 19: armed in advance, idempotent)
  # FAIL-SOFT BY CONTRACT: the cron leg never aborts the reconcile (a cron-leg fault is an
  # operator-warning verdict, not a row-restore refusal). set +e for the whole leg; every
  # outcome prints its one-line verdict and returns 0.
  # f123 F2: NOW_EPOCH is resolved ONCE per leg (ARO_NOW_EPOCH injected = accelerated chain
  # proof seam) and drives the fired classification, cron_arm_confirm, and the next-workday
  # arm date — one coherent fake-clock instant for the whole leg.
  NOW_EPOCH=""
  if [ -n "${ARO_NOW_EPOCH:-}" ] && [[ "$ARO_NOW_EPOCH" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then NOW_EPOCH="$ARO_NOW_EPOCH"; fi
  [ -n "$NOW_EPOCH" ] || NOW_EPOCH=$(python3 -c 'import time;print(time.time())' 2>/dev/null) || NOW_EPOCH=""
  # FIX-ROUND-2 DEFECT 2: machine-readable state of the return one-shot for THIS pass —
  # absent (nothing listed / fired / completed) | dormant (listed but disabled/paused/
  # undeliverable) | present (active-and-enabled on an applicable schedule). Consumed by
  # the reconcile-level DEGRADED verdict: an absent/dormant return mechanism with no live
  # loop and no live watcher is NEVER reported as healthy autonomy.
  CRON_RETURN_STATE="absent"
  local want11="$CRON_NAME_PREFIX""return-1101" found when JOB_ID
  set +e
  hermes_cron_surface   # cron-host-fix: feature-detect ONCE per invocation HERE (main shell — listing helpers run in $( ) subshells and cannot carry the cache); a usage-error rc 2 arms the HOST-table fallback for every later poll of this run
  found=$(own_cron_jobs 2>/dev/null | awk -v w="$want11" '$2 == w { print; exit }')   # ocr r3 low: exact name-field match
  # canon-fix M-3 (r2): LEGACY-PREFIX MIGRATION for in-place upgrades. Installs written under
  # the old regime resolved the canonical id through the AMBIENT FALLBACK "aro": this no-pin
  # dir's own one-shots were created as `aro-aro-return-1101` — outside the new
  # `aro-${CANON_ID}-` filter, so reconcile would never list them for mutation and a FIRED
  # legacy one-shot would keep waking forever. Recognise a legacy one-shot as THIS campaign's
  # own ONLY when ALL of: (a) the served dir has NO CAMPAIGN_ID pin (the old fallback regime;
  # CAMPAIGN_ID-bearing dirs are new-regime and get NO legacy tolerance), (b) the job's
  # campaign-id token is "aro" — the old fallback that applied to this dir too (an
  # `aro-alpha-*` job belongs to the alpha campaign: FOREIGN, never touched), (c) the exact
  # `-return-1101` one-shot shape (anchored regex — no superstring names). Recognised jobs
  # feed the NORMAL fired/expired classifier below (no silent foreign deletion: a FUTURE
  # legacy one-shot stands untouched), and the recognised names are logged once per served
  # dir as a MIGRATION note (marker file, fail-soft).
  LEGACY_TOKEN=""
  if [ -z "${CAMPAIGN_ID:-}" ]; then
    # canon-fix r3 H-1: the emission carries the FULL row "<id> <name> <enabled> <status>
    # <deliver> <schedule>" (same layout own_cron_jobs produces) — the FIRED/EXPIRED
    # classifier below strips id+name+enabled+status+deliver, so a state-field-less legacy
    # row fed it an EMPTY schedule, fromisoformat('') raised, IS_PAST fell back to 'future'
    # and a FIRED legacy one-shot stayed 'present' forever (dead-wake regression). The note
    # loop/marker builder keep consuming id+name only.
    LEGACY_TOKEN=$(cron_list_normalized 2>/dev/null | python3 -c '
import sys, json, re
try: d = json.load(sys.stdin)
except Exception: raise SystemExit(0)
jobs = d.get("result", {}).get("jobs") if isinstance(d.get("result"), dict) else d.get("jobs")
if jobs is None: raise SystemExit(0)
out = []
for j in jobs:
    m = re.match(r"^aro-(aro)-return-1101$", j.get("name") or "")
    if m and m.group(1):
        # FIX-ROUND-2 r2 MEDIUM (enabled-parse hole, duplicated verbatim in own_cron_jobs —
        # fixed in LOCKSTEP): same rule — bool true or string true/yes/1/enabled (ci); absent
        # keeps the pre-fix "1" shape (host-table rows).
        en = j.get("enabled")
        if en is None: en = "1"
        elif isinstance(en, bool): en = "1" if en else "0"
        elif str(en).strip().lower() in ("true", "yes", "1", "enabled"): en = "1"
        else: en = "0"
        # FIX-ROUND-2 r2 MEDIUM (fail-open status, lockstep with own_cron_jobs): only the exact
        # active match is present-eligible (sanitized lowercase); everything else = "other".
        st = j.get("status")
        st = "active" if st is None else str(st).strip().lower()
        if st not in ("active", "paused", "completed") or any(c in st for c in "|&;`$<>\\"): st = "other"
        # FIX-ROUND-2 r2 MEDIUM (fail-open deliver, lockstep): present empty/whitespace/unsafe
        # = "dead-target"; absent keeps the "-" placeholder (fc1-frozen pre-fix shape).
        dl = j.get("deliver")
        if dl is None: dl = "-"
        else:
            dl = str(dl)
            if dl == "" or any(c.isspace() for c in dl) or any(c in dl for c in "|&;`$<>\\"): dl = "dead-target"
        sched = str(j.get("schedule") or "")
        out.append("%s %s %s %s %s %s" % (j.get("id", ""), j.get("name", ""), en, st, dl, sched))
print("\n".join(out))' 2>/dev/null)
    if [ -n "$LEGACY_TOKEN" ]; then
      local lg_id lg_name
      # canon-fix r3 M-1: the WHOLE note emission (echo loop + marker write) is gated on the
      # marker — the old code echoed unconditionally, so while any legacy one-shot remains
      # listed (a FUTURE legacy job stands untouched by design) the note re-printed on every
      # reconcile pass, and a failed marker write (|| true) kept MIG_FLAG at 'commit' and
      # retried forever. Fail-soft is kept: a marker-write failure leaves the note LIVE for
      # the next pass, it only never prints twice within one pass.
      if [ ! -f "$SERVED/.cron_legacy_migration_noted" ]; then
        printf '%s\n' "$LEGACY_TOKEN" | while IFS=' ' read -r lg_id lg_name; do
          [ -n "$lg_id" ] || continue
          echo "CRON: MIGRATION: legacy-prefix one-shot recognised as this campaign's own (old ambient regime): $lg_name (id $lg_id)"
        done
        # r3 H-1 + FIX-ROUND-2: rows are six-field now — drop id+name AND the three state
        # fields before quoting (the note loop above keeps consuming id+name only; the
        # marker's `recognised` list stays name-only).
        printf '{"legacy_prefix": "aro-aro-", "canonical_id": "%s", "recognised": [%s], "noted_at": "%s"}\n' \
          "$CANON_ID" \
          "$(printf '%s\n' "$LEGACY_TOKEN" | sed 's/^[^ ]* [^ ]* [^ ]* [^ ]* [^ ]* */"/;s/$/"/' | paste -sd, -)" \
          "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$SERVED/.cron_legacy_migration_noted" 2>/dev/null || true
      fi
      lg_id=$(printf '%s\n' "$LEGACY_TOKEN" | head -1 | awk '{print $1}')
      if [ -n "$lg_id" ] && [ -z "$found" ]; then
        found=$(printf '%s\n' "$LEGACY_TOKEN" | head -1)   # feed the FIRED/EXPIRED classifier below (it owns removal+re-arm)
      fi
    fi
  fi
  # M8 (ocr r4, directive 19): a FIRED/EXPIRED one-shot (its whole-ISO schedule is already in
  # the past) counts as ABSENT — hermes retains completed one-shots in cron list, so exact-name
  # presence alone armed the operator return ONCE ever, never again. Remove the stale job and
  # re-arm the next applicable workday (removal verified; a removal fault falls through to the
  # arm attempt — cron create on the same name fails loudly there).
  if [ -n "$found" ]; then
    # FIX-ROUND-2 DEFECT 2: a NAME match alone is NOT "present" — the matched job is
    # classified by (a) ownership (the own_cron_jobs prefix filter above), (b) enabled
    # state ($3: 0 = disabled), (c) job state ($4: scheduled active|paused / completed),
    # (d) delivery-target applicability ($5: "dead-target" = inapplicable), (e) the
    # applicable schedule parse (cron_when_class below). enabled=0 or paused => the job
    # NEVER fires: CRON_RETURN_STATE=dormant and the verdict says so explicitly — a manual
    # pause is NEVER bypassed by creating a duplicate job (no re-arm on this class).
    # FIX-ROUND-2 r2 MEDIUM (fail-open classification): present protection requires the EXACT
    # ACTIVE-AND-ENABLED match (case-insensitive — the builders sanitize to lowercase) on an
    # applicable deliver:
    #   enabled  $3: "1", or "-" (absent = host-table rows carry no enabled field, pre-fix shape)
    #   status   $4: "active", or "-" (absent, pre-fix shape); "completed" = already fired
    #   deliver  $5: classify_own_deliver — ""/"-" (absent, pre-fix shape), platform:<own
    #                platform>, or the arm's `origin` form ON A SURFACE THAT WITNESSES the
    #                create-origin (REPAIR-3 HIGH-2: deliver=origin is the form THIS
    #                controller's own arm creates; verified via OWN_ORIGIN_OK, never on name
    #                alone). A SPECIFIC platform token with NO own-platform evidence, or
    #                origin with no resolvable own target, is UNKNOWN — the honest diagnostic
    #                verdict below, NEVER a silent present and NEVER the dormant wording
    #                (REPAIR-3 MEDIUM: absent HERMES_SESSION_PLATFORM is missing evidence,
    #                not a match-nothing "platform:" token). EVERYTHING else — "dead-target",
    #                foreign platform with evidence, unknown tokens — stays INAPPLICABLE:
    #                dormant/DEGRADED direction (fail-open hole closed).
    local f_en f_st f_dl
    f_en=$(printf '%s\n' "$found" | awk '{print $3}')
    f_st=$(printf '%s\n' "$found" | awk '{print $4}')
    f_dl=$(printf '%s\n' "$found" | awk '{print $5}')
    CRON_ADDR_CLASS=$(classify_own_deliver "$f_dl"); CRON_ADDR_CLASS="${CRON_ADDR_CLASS:-inapplicable}"
    # REPAIR-3 (table fallback): the table grammar historically LOST the deliver/enabled/
    # status fields. cron_list_normalized now recovers the REAL bracket status (and a
    # Deliver: line when a grammar carries one), but a row whose bracket is NOT [active]
    # can never confirm an applicable addressee on this surface: emit the honest diagnostic
    # — no silent "present", no dormant-bin wording (REPAIR-3 gate red_b3). A bracket-active
    # absent-deliver row keeps the fc1-frozen pre-fix applicable shape (present verdict,
    # amended below with the loud addressee caveat).
    if [ "$HERMES_JSON_MODE" = "table" ] && [ "$f_dl" = "-" ] && [ "$f_st" != "active" ] && [ "$f_st" != "-" ]; then
      CRON_ADDR_CLASS="unknown"; CRON_ADDR_WHY="table surface lost the deliver field and the listed status is '$f_st' — the addressee cannot be confirmed (row never fires as listed either)"
    fi
    if [ "$CRON_ADDR_CLASS" = "unknown" ]; then
      # REPAIR-3: the addressee cannot be verified on this surface — honest diagnostic, no
      # mechanism claim either way. The chain verdict (below) says DEGRADED: no CONFIRMED
      # return mechanism exists when the addressee is unproven.
      CRON_RETURN_STATE="unknown"
      case "${CRON_ADDR_WHY:-}" in
        "") case "$f_dl" in
              origin) CRON_ADDR_WHY="deliver=origin with no resolvable own target — the cron wake cannot witness the create-origin";;
              *) CRON_ADDR_WHY="deliver=$f_dl with no own-platform evidence (HERMES_SESSION_PLATFORM absent) — the row may be our own; the surface cannot prove it";;
            esac;;
      esac
      rc_clear_after_fetch   # the survey fetch published a record — this exit never reaches the sweep window
      echo "CRON: return one-shot listed but ADDRESSEE UNVERIFIABLE on this surface ($CRON_ADDR_WHY) — no silent present, no dormant bin, no duplicate create; the session-surface reconcile (the arm's own identity) is the verifier"
      cron_chain_state_line
      set -e; return 0
    elif [ "$CRON_ADDR_CLASS" != "ok" ]; then
      CRON_RETURN_STATE="dormant"
    elif [ "$f_en" != "1" ] && [ "$f_en" != "-" ]; then
      CRON_RETURN_STATE="dormant"
    elif [ "$f_st" = "completed" ]; then
      CRON_RETURN_STATE="completed"
    elif [ "$f_st" != "active" ] && [ "$f_st" != "-" ]; then
      CRON_RETURN_STATE="dormant"
    fi
    # A9 M (ocr r6): full schedule token (strip only id+name) — a space-separated ISO schedule
    # truncated to its bare date classified midnight <= now = "past" and DELETED a still-valid
    # armed operator return; destructive, so the fired check must see the whole token.
    # f123 F2: the classification is the SHARED cron_when_class (display/naive/ISO forms all
    # parse; "once at 2026-12-21 11:01" no longer space-squeezes into a ValueError; unparseable
    # stays fail-safe "future" with the loud diagnostic line).
    IS_PAST=$(cron_when_class "$(printf '%s\n' "$found" | awk '{ $1=""; $2=""; $3=""; $4=""; $5=""; sub(/^ */, ""); print }')") || IS_PAST="future"
    if [ "$CRON_RETURN_STATE" = "dormant" ]; then
      # FIX-ROUND-2 DEFECT 2: the matched one-shot is DISABLED/PAUSED/undeliverable — it
      # never fires, so the name-match "present" was illusory protection and the chain is
      # silently dormant. The verdict says so EXPLICITLY; a manual pause is NEVER bypassed
      # by creating a duplicate job (no removal + re-arm on this class — manual pause wins
      # over the fired classification too: a paused job with a past schedule stays
      # untouched, never resurrected).
      rc_clear_after_fetch   # the survey fetch published a record — this exit never reaches the sweep window
      echo "CRON: return one-shot present but PAUSED/DISABLED — chain dormant (manual pause wins; no duplicate re-arm)"
      cron_chain_state_line
      set -e; return 0
    elif [ "$IS_PAST" = "past" ]; then
      CRON_RETURN_STATE="absent"   # fired/expired = ABSENT by contract (M8); the re-arm below is honest
      JOB_ID=$(printf '%s\n' "$found" | awk '{print $1}')
      "$HERMES_BIN" cron remove "$JOB_ID" >/dev/null 2>&1 || true
      if cron_arm_confirm "$want11"; then
        rc_clear_after_fetch   # r2 leak-fix: this confirm is a post-sweep-window fetch — the sweep below never runs on this exit path
        echo "CRON: stale (fired) 11:01 one-shot removal FAILED — arm SKIPPED (operator warning, dir 19)"
        cron_chain_state_line
        set -e; return 0
      fi
      echo "CRON: fired/expired 11:01 one-shot removed — re-arming (dir 19: a fired one-shot counts as ABSENT)"
      found=""
    elif [ "$CRON_RETURN_STATE" = "completed" ]; then
      # FIX-ROUND-2 DEFECT 2: a COMPLETED own one-shot (host status "completed", schedule
      # unparseable/unclassifiable as past) is NOT present protection — it already fired.
      # The M8 fired-removal only consumes it when the schedule parses to the past; an
      # unparseable completed row falls through HERE to the honest ABSENT arm path instead
      # of masquerading as "present" (never a false healthy claim). The stale job is
      # removed with the SAME verified-removal contract as the fired class (a removal
      # fault falls through to the arm attempt — cron create on the same name fails
      # loudly there).
      CRON_RETURN_STATE="absent"
      JOB_ID=$(printf '%s\n' "$found" | awk '{print $1}')
      "$HERMES_BIN" cron remove "$JOB_ID" >/dev/null 2>&1 || true
      if cron_arm_confirm "$want11"; then
        rc_clear_after_fetch   # post-removal confirm fetch — no sweep runs on this exit path
        echo "CRON: stale (completed) 11:01 one-shot removal FAILED — arm SKIPPED (operator warning, dir 19)"
        cron_chain_state_line
        set -e; return 0
      fi
      echo "CRON: 11:01 return one-shot COMPLETED — treated as absent, re-arming (dir 19)"
    else
      # ACTIVE-AND-ENABLED on an applicable schedule: present (the frozen fc1 needle
      # "11:01 return one-shot present" stays intact).
      # Legacy one-shot rows (M-3) feed this classifier as six-field rows now: a legacy
      # row's synthetic state tokens can never equal 0|paused|completed|dead-target, so a
      # legacy row classifies active-and-enabled and exits here unchanged.
      # REPAIR-3 (table fallback honesty): on the TABLE surface with an absent deliver
      # field the addressee is NOT confirmed by this verdict — the caveat rides the line
      # loudly (the fc1 pre-fix applicable shape stands, never a silent confirm).
      CRON_RETURN_STATE="present"
      rc_clear_after_fetch   # r2 leak-fix: the survey fetch published a record — PRESENT exits before the verdict-window clear and sweep ever run
      if [ "$HERMES_JSON_MODE" = "table" ] && [ "$f_dl" = "-" ]; then
        echo "CRON: 11:01 return one-shot present ($found) — deliver field ABSENT on this table surface: addressee unconfirmed (pre-fix shape; the session/JSON surface is the addressee verifier)"
      else
        echo "CRON: 11:01 return one-shot present ($found)"
      fi
      set -e; return 0
    fi
  fi
  # r2 H-1/M-1: the survey verdict names its fault class; a FAULTed survey exits fail-closed
  # BEFORE the presence/arm lines (no listing re-fetch — the verdict is the announcement).
  # r3 M-3/H-1: the verdict NAMES the class (format drift vs surface failure) — parse_fault_class
  # recovers the class of the fetch that just FAULTed from the persisted chf-list-rc record
  # (variable plumbing is subshell-dead by construction; see cron_list_normalized).
  parse_rc_clear   # r3: an unambiguous window — only THIS verdict probe's fetch class can be read below
  PARSE_FAULT=0
  own_cron_jobs >/dev/null 2>/dev/null || PARSE_FAULT=1
  if [ "$PARSE_FAULT" = "1" ]; then
    if [ "$(parse_fault_class)" = "2" ]; then
      echo "CRON: cron listing SURFACE FAULT (listing fetch failed) — verdict FAULT: survey fail-closed, 11:01 arm SKIPPED, foreign jobs untouched (operator warning, dir 19)"
    else
      echo "CRON: cron listing PARSE FAULT (format drift) — verdict FAULT: survey fail-closed, 11:01 arm SKIPPED, foreign jobs untouched (operator warning, dir 19)"
    fi
    rc_clear_after_fetch   # r2 leak-fix: the FAULT-verdict probe fetch published a record — this exit has NO sweep after it (the clear must precede the return, the r3b sweep below never runs on this path)
    set -e; return 0
  fi
  echo "CRON: 11:01 return one-shot NOT present in cron list (list parse: ok)"   # A8 H1: the $3 schedule token is consumed by classification only, never echoed (it may embed spaces); r2 H-1: an empty survey reaching this line is a CLEAN parse (FAULTed surveys exited above)
  # r3b M stale cleanup: the verdict window is closed — sweep every chf-list-rc.* record owned
  # by THIS uid with an mtime at-or-before THIS process's start (leaks from dead runs only;
  # concurrent controllers have their own $$ keys and younger mtimes). BSD -newermt takes the
  # captured wall-clock string directly — no anchor file to leak. Fail-soft: never a data-path
  # abort; without a start timestamp (date failure) the sweep is skipped entirely.
  if [ -n "$CHF_RC_START" ]; then
    # I6 (r5, amended after the Codex cross-check): mtime alone does NOT prove the owning
    # controller exited — a parallel LIVE controller started EARLIER holds older-mtime
    # records. Sweep eligibility therefore additionally requires the pid embedded in the
    # record name (chf-list-rc.<pid>) to be DEAD: kill -0 must fail specifically with
    # "no such process". ANY other probe failure (EPERM ambiguity, probe outage) means
    # POTENTIALLY LIVE -> the record STANDS. Cheap (one kill per candidate, candidates are
    # rare) and advisory like the whole sweep (fail-soft: never aborts the data path).
    chf_sweep_stale() {
      local f base pid perr
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        base="${f##*/}"
        [ "$base" != "$CHF_RC_BASE" ] || continue          # never our own key
        pid="${base#chf-list-rc.}"
        case "$pid" in
          ''|*[!0-9]*) rm -f "$f" 2>/dev/null || true; continue;;  # pre-pid-naming legacy leaks: no owning pid exists to probe, mtime-stale alone is sweep-eligible (r3b form; a live controller ALWAYS publishes chf-list-rc.$$)
        esac
        # bash's kill -0 returns 1 BOTH for a dead pid (ESRCH, "No such process") and for a
        # live other-uid pid (EPERM, "Operation not permitted") — the rc alone cannot
        # distinguish them, so the DIAGNOSTIC string is the discriminator (LC_ALL=C-pinned).
        perr="$(LC_ALL=C kill -0 "$pid" 2>&1)" && continue # live -> stand
        case "$perr" in
          *"No such process"*) ;;                          # dead -> the ONLY sweep-eligible class
          *) continue;;                                    # EPERM/ambiguity/probe outage = POTENTIALLY LIVE -> stand
        esac
        rm -f "$f" 2>/dev/null || true
      done < <(find "$CHF_RC_DIR" -maxdepth 1 -name 'chf-list-rc.*' -user "$(id -u)" ! -name "$CHF_RC_BASE" ! -newermt "$CHF_RC_START" 2>/dev/null)
    }
    chf_sweep_stale
  fi
  # r2 leak-fix note: the sweep EXEMPTS this run's own $$ key (! -name "$CHF_RC_BASE") — any
  # fetch made AFTER this line republishes that key and NOTHING sweeps it. Every exit path
  # carrying a post-sweep fetch therefore calls rc_clear_after_fetch (the final arm confirm,
  # the fired-removal confirm, the FAULT probe, and the remaining early returns).
  if [ "${INSTALL_TEST_MODE:-0}" = "1" ]; then
    echo "CRON: test mode: arm recorded in served marker only (no live cron)"
    # canon-fix r3 H-2: the marker RECORDS the canonical one-shot name it stands for (the
    # test-mode stand-in for the live `cron create --name "$want11"` below, which the tests
    # assert on via the served file) — the old bare truncate (`: >`) left the marker empty.
    printf '%s' "$want11" > "$SERVED/.cron_1101_armed" 2>/dev/null
    # FIX-ROUND-2 DEFECT 2: only the ABSENT state reaches this path (dormant/present exit
    # inside the classification block above). The test-mode marker IS the modeled mechanism
    # for this reconcile pass — frozen fc2/fc1 armstate legs assert on it — so no DEGRADED
    # line here. The LIVE arm path below still emits DEGRADED when its real arm fails.
    rc_clear_after_fetch   # r2 leak-fix: test-mode path — the verdict probe's fetch record must not survive the leg (4caaf67: chf_rca_record_published got 1 exactly here)
    set -e; return 0
  fi
  # M8 (ocr r4): an unparsable clock is an operator WARNING and an arm SKIP — never a garbage
  # "unparsable-clock" schedule forwarded to cron create (the leg is fail-soft by contract).
  # f123 F2: the arm date is computed on the SAME fake-clock instant as the fired
  # classification (NOW_EPOCH) — Fri-fire -> (fake) Sat/Mon cleanup -> Tue arm chains
  # deterministically with no real waiting.
  when=$(window_next_applicable_workday "${NOW_EPOCH%.*}") || { rc_clear_after_fetch; echo "CRON: next-workday clock unparsable — arm SKIPPED (operator warning, dir 19)"; set -e; return 0; }   # r2 leak-fix: the verdict probe's record is cleared on this early exit too
  # LIVE FACT B (18.12 11:01 CET repro, job 26fdbe2b9c25): a bare/local deliver target fails host
  # delivery — the preflight rejects 'local' as unknown and platform:chat is metasyntax (LIVE FACT
  # D below), so the arm creates deliver=origin: the origin chat is captured at CREATE time from
  # the session env (job_args._origin_from_env requires BOTH HERMES_SESSION_PLATFORM and
  # HERMES_SESSION_CHAT_ID — served campaign-chat.env exports both), and at fire the response is
  # written into that local chat's history note lane (session_cron.deliver_to_local_chat), which
  # the coordinator's next turn ingests. deliver=origin is the form of the PROVEN working return
  # job 3c1ca6a0c09d (fired 17.12 11:01, origin local-0f795…).
  # LIVE FACT D (18.12 18:3x CET, source-verified): `platform:` in the CLI help is METASYNTAX —
  # scheduler_delivery.py splits on ':' and builds Platform("platform") (:1710), which raises for
  # a non-platform name → delivery error; job a3821eb7a8de so armed would NEVER deliver.
  "$HERMES_BIN" cron create --name "$want11" \
    --timezone Europe/Warsaw --deliver origin \
    "$when" "aro ${CANON_ID} reconcile tick: campaign id ${CANON_ID}" >/dev/null 2>&1
  if [ $? -eq 0 ] && cron_arm_confirm "$want11"; then
    echo "CRON: 11:01 return one-shot ARMED + installation confirmed for $when"
  else
    echo "CRON: arm FAILED/UNCONFIRMED — advance operator warning (dir 19)"
    cron_chain_state_line   # FIX-ROUND-2 DEFECT 2: the arm failed — no confirmed mechanism exists; say DEGRADED when nothing else carries the chain
  fi
  rc_clear_after_fetch   # r2 leak-fix (the brief's arm-path site): the arm/confirm listing is the LAST fetch of the reconcile and POST-sweep — the sweep above EXEMPTS $CHF_RC_BASE (never touches this run's own $$ key), so without this clear the confirm's record leaked on EVERY arm-path reconcile
  set -e
  return 0
}
# --- dispatch table: command -> send text --------------------------------------
# lig t1 deferred-install protocol: `set --after-idle [BUDGET_SECS] <instr> [interval]`
# arms the detached scheduler (params + intent, NO send); `set --idle-gated <instr>
# [interval]` refuses exit 3 while busy (S1 lease + S2 cross-check) and sends only on
# confirmed idle; bare `set` keeps its legacy immediate-send contract (exit codes
# unchanged for existing callers). Exit codes: 0 ok/ALREADY/ARMED, 1 no-confirmation,
# 2 environment, 3 refused.
INTERVAL=""; INSTR=""; SET_MODE="legacy"
# `hash-pin` (dir 23): write/refresh the served runtime_shas.json — the ONLY pinning mechanism;
# covers the controller (+ scheduler and receipt_waiter.sh WHEN THEY EXIST — dir 22). Every
# consumer re-verifies its own SHA against this record and refuses exit 2 on mismatch.
# M9 (ocr r1) framing: this is a DRIFT-DETECTION record (controller-written, self-attested —
# it detects a runtime topology change between §7 pinning and runtime, it is NOT tamper-proof),
# hardened: malformed 64-hex digests are refused by the verify gate.
cmd_hash_pin() {
  local rec="$SERVED/runtime_shas.json" h p
  pick_hasher   # M3: sha256sum on Linux, shasum -a 256 on macOS; fail-closed when neither
  for f in campaign_controller.sh install_scheduler.sh receipt_waiter.sh; do
    p="$(cd "$(dirname "$0")" && pwd)/$f"
    [ -f "$p" ] || continue   # receipt_waiter.sh is t3 — covered only when it exists (dir 22)
    h=$(file_sha256 "$p") || { echo "FATAL: cannot hash $p" >&2; exit 2; }
    python3 - "$rec" "$f" "$h" <<'PY'
import json, os, sys
path, name, h = sys.argv[1:]
try: rec = json.load(open(path))
except Exception: rec = {}
rec[name] = h
tmp = path + ".tmp.%d" % os.getpid()
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f: json.dump(rec, f, indent=1); f.flush(); os.fsync(f.fileno())
os.replace(tmp, path)
PY
  done
  chmod 600 "$rec" 2>/dev/null || true
  echo "HASH-PIN ok: $rec refreshed (controller$( [ -f "$(dirname "$0")/install_scheduler.sh" ] && echo ' + scheduler' )$( [ -f "$(dirname "$0")/receipt_waiter.sh" ] && echo ' + receipt_waiter' ))"
}
# FIX-ROUND-2 DEFECT 1 — EXPLICIT restore/replace interval derivation (fixround2 brief).
# Old derivation left INTERVAL="" whenever the row was ABSENT (read_own_row returned 1, so
# ROW_INTERVAL_SECS was never captured) and the caller passed no interval arg (the automated
# tick form) — the arm refused exit 3 and never sent. The derivation is now an EXPLICIT
# priority, identical for EVERY restore/replace class (set|resume action alike):
#   1. a VALID explicit caller interval  (parse succeeds AND >= MIN_INTERVAL_SECS)  -> verbatim;
#   2. else a VALID durable interval from the surface's OWN row (read_own_row captured
#      ROW_INTERVAL_SECS; never a foreign row's value) -> "<n>s" token;
#   3. else the approved campaign default 30m.
# An INVALID explicit caller value (parse failure or < minimum) is returned AS-IS: the caller
# runs it through the UNCHANGED fail-closed guard ("REFUSED: restore/replace interval '' unusable
# or below loops.min_interval_seconds …") — never silently replaced by the default. The
# derivation only chooses the interval token; every other guard (deferred START, idle-gates,
# manual pause, ESTOP, the min_interval bound itself) is untouched.
restore_interval_derive() {  # restore_interval_derive <caller-arg> <durable-secs|"" -> echo the interval token
  local arg="$1" durable="$2" s
  if [ -n "$arg" ]; then
    s=$(parse_interval_secs "$arg") || s="BAD"
    # FIX-ROUND-2 r2 LOW (P1 integer assumption): parse_interval_secs can return a FRACTIONAL
    # seconds value (1.5m -> 90.0, 0.05h -> 180.0 — float pipeline); the bare `[ -ge ]` treated
    # any non-integer token as a parse fault and DEMOTED a valid explicit interval to the
    # fail-closed leg (a "90.0" arg refused "unusable" despite parsing clean). Numeric-compare
    # against the minimum with awk (the codebase's numeric_eq convention), real garbage (BAD)
    # still demotes to the loud fail-closed guard below.
    if [ "$s" != "BAD" ] && awk -v a="$s" -v b="$MIN_INTERVAL_SECS" 'BEGIN { exit !(a+0 >= b+0) }' 2>/dev/null; then
      printf '%s\n' "$arg"   # P1: valid explicit caller interval (integer OR fractional), verbatim
      return 0
    fi
    printf '%s\n' "$arg"     # INVALID explicit arg: kept for the fail-closed guard, never defaulted away
    return 0
  fi
  if [ -n "$durable" ]; then
    case "$durable" in *[!0-9.]*) ;; *)   # P2: valid durable interval from THIS surface's own row
      [ "$(printf '%s' "$durable" | sed 's/\..*//')" -ge "$MIN_INTERVAL_SECS" ] 2>/dev/null && {
        printf '%ss\n' "${durable%.*}"
        return 0
      };; esac
  fi
  printf '30m\n'             # P3: approved campaign default
}
case "$CMD" in
  set)
    FIRST="${3:?usage: … set [--after-idle [BUDGET_SECS]|--idle-gated] <instruction-path> [interval]}"
    case "$FIRST" in
      --after-idle)
        SET_MODE="after-idle"
        # A6/OCR fix 12: `set --after-idle <instr>` (no BUDGET_SECS) used to be unrepresentable —
        # position 4 was ALWAYS consumed as the budget, so an instruction path landed in the
        # budget validator (exit 2). Ambiguity resolution on the RAW position-4 string:
        # PATH-SHAPED (contains '/') => the instruction (1800 default budget, interval at 5);
        # everything else (an integer 60, integer-ish junk '12x' — the raw-string validator
        # case must keep reaching its exit 2) => the budget (instruction at 5, interval at 6).
        # Bare-number relative instruction paths are not supported by design (fixtures and
        # production always pass real paths).
        case "${4:-}" in
          */*) AFTER_IDLE_BUDGET="1800"; INSTR="${4:-}"; INTERVAL="${5:-30m}";;
          *)   AFTER_IDLE_BUDGET="${4:-1800}"; INSTR="${5:-}"; INTERVAL="${6:-30m}";;
        esac;;
      --idle-gated)  SET_MODE="idle-gated";  INSTR="${4:-}"; INTERVAL="${5:-30m}";;
      --*) echo "REFUSED: unknown set flag '$FIRST'"; exit 3;;
      *)             SET_MODE="legacy";      INSTR="$FIRST"; INTERVAL="${4:-30m}";;
    esac
    case "$SET_MODE" in after-idle)
      case "$AFTER_IDLE_BUDGET" in ""|*[!0-9]*|0) echo "FATAL: --after-idle BUDGET_SECS must be a bare positive integer, got '$AFTER_IDLE_BUDGET'" >&2; exit 2;; esac;; esac
    [ -f "$INSTR" ] || { echo "REFUSED: instruction file missing: $INSTR"; exit 3; }
    SECS=$(parse_interval_secs "$INTERVAL") || SECS="BAD"
    [ "$SECS" != "BAD" ] || { echo "REFUSED: unusable interval '$INTERVAL'"; exit 3; }
    [ "$SECS" -ge "$MIN_INTERVAL_SECS" ] || { echo "REFUSED: interval ${SECS}s below loops.min_interval_seconds ($MIN_INTERVAL_SECS); set would silently raise it (loops.py:455) and interval==requested verification would be impossible"; exit 3; }
    TEXT="/loop $INTERVAL Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop) --later --forever";;
  status) TEXT="/loop status";; resume) TEXT="/loop resume";; stop) TEXT="/loop stop";;
  pause)
    # M3 (ocr r3): gate EARLY (BEFORE any send machinery) — `--auto` is controller-internal,
    # gated by the served CAMPAIGN_AUTO_PAUSE_TOKEN pin; ungated CLI invocation REFUSES exit 3.
    if [ "${3:-}" = "--auto" ]; then
      case "${CAMPAIGN_AUTO_PAUSE_TOKEN:-}" in
        ""|"0"|"false") echo "REFUSED: pause --auto is controller-internal (window/auto-stop paths); set CAMPAIGN_AUTO_PAUSE_TOKEN in the served campaign-chat.env to enable it"; exit 3;;
      esac
    fi
    TEXT="/loop pause";;
  reconcile)
    # usage: campaign_controller.sh <served> reconcile [session|cron|detached] <instruction-path> [interval]
    # RECONCILE_SURFACE env overrides; a literal surface word as arg 3 selects the surface,
    # otherwise arg 3 IS the instruction (session surface implied).
    RARG="${3:-}"
    case "$RARG" in session|cron|detached) RECONCILE_SURFACE="$RARG"; RINSTR="${4:-}"; RINTERVAL="${5:-}";;   # ocr r2 low: the CLI word WINS over a stale ambient env
      *) RECONCILE_SURFACE="${RECONCILE_SURFACE:-session}"; RINSTR="$RARG"; RINTERVAL="${4:-}";;
    esac
    # A9 H1 (ocr r6): NO 30m default here — a defaulted tick reconcile must arrive at
    # cmd_reconcile with an EMPTY interval arg, or the explicit-vs-defaulted distinction
    # (M2, ocr r4) is defeated: the defaulted 30m masqueraded as a REQUIRED interval and
    # every defaulted tick rewrote a non-30m operator interval. The contract-default token
    # lives INSIDE cmd_reconcile and only feeds the wire prompt text.
    cmd_reconcile "$RECONCILE_SURFACE" "$RINSTR" "$RINTERVAL"
    # cmd_reconcile returns 0 with ARO_RESTORE_ACTION set when a restore send is due; a
    # restore rides THIS invocation's bounded send+confirm path below — the same machinery,
    # the same poll budget, one action per reconcile (exactly-once per seam).
    # M2 (ocr r1) intent PRESERVED: an automated tick with a defaulted arg never rewrites the
    # operator's configured interval (P2 keeps the durable token); the caller interval wins
    # ONLY when explicitly given (P1). FIX-ROUND-2 extends the table with the P3 default so
    # absent-row restore classes arm instead of refusing.
    INSTR="$RINSTR"
    # FIX-ROUND-2 DEFECT 1: the derivation is the EXPLICIT priority table (see
    # restore_interval_derive): valid explicit caller arg -> verbatim; else a valid durable
    # interval from THIS surface's own row; else the approved 30m default. An INVALID
    # explicit value is carried through UNCHANGED so the min_interval guard below still
    # refuses fail-closed with the loud diagnostic (never silently defaulted). The old block
    # left INTERVAL="" on absent-row restore classes with a defaulted tick arg — the arm
    # refused and never sent (live r2cb repro 21:57).
    INTERVAL="$(restore_interval_derive "$RINTERVAL" "${ROW_INTERVAL_SECS:-}")"
    # FIX-ROUND-2 DEFECT 1 (confirm-poll contract): SECS rides the DERIVED token — the
    # post-dispatch reconcile confirm compares the durable row against check_loop_row
    # "$WIRE_PROMPT" "$SECS"; with the derivation now able to pick the durable-token or
    # default legs on a defaulted arg, SECS must track INTERVAL or every such restore
    # fails its own confirmation (no-confirmation) even though the gateway installed it.
    # By this point INTERVAL is guard-valid (invalid explicit args refused above), so
    # SECS is numeric here whenever the action needs it.
    SECS=$(parse_interval_secs "$INTERVAL") || SECS="BAD"
    # M2 (ocr r3): a /loop <interval> restore send is due — enforce the SAME
    # MIN_INTERVAL_SECS bound plain `set` enforces (the gateway silently RAISES sub-minimum
    # intervals, loops.py:455, so a below-minimum re-arm could never confirm: silent durable
    # config drift + a misleading no-confirmation after the full poll budget).
    if [ "$ARO_RESTORE_ACTION" = "set" ]; then
      RSECS=$(parse_interval_secs "$INTERVAL") || RSECS="BAD"
      # FIX-ROUND-2 r2 LOW (P1 integer assumption, downstream leg): a VALID fractional parse
      # ("1.5m" -> 90.0) must not trip the bare integer `-ge` ("integer expression expected"
      # rc 2 -> the REFUSED branch) — numeric-compare like the P1 leg above; real garbage
      # (BAD) still takes the loud fail-closed refusal below.
      { [ "$RSECS" != "BAD" ] && awk -v a="$RSECS" -v b="$MIN_INTERVAL_SECS" 'BEGIN { exit !(a+0 >= b+0) }' 2>/dev/null; } || { echo "REFUSED: restore/replace interval '$INTERVAL' unusable or below loops.min_interval_seconds ($MIN_INTERVAL_SECS) — gateway would silently raise it (loops.py:455); no send"; exit 3; }
    fi
    # f123 F3: the RESTORE template drops --later — an approved proposal never mandated it, and
    # `--later` holds the first run one interval (loops.py set(), next_due_at = now + interval),
    # so a restored loop idled a full interval before the first real coordinator tick (observed
    # 11:30:00 fire -> 12:00:54 first tick = 1854s vs the approved <=120s criterion). Without
    # --later the first tick fires immediately at install (next_due_at = now) — the immediate
    # tick's own reconcile sees its just-restored active+correct row and no-ops (no recursion,
    # leg (v)). Everything else stays identical, INCLUDING --forever (max_ticks=0, dir 9).
    # --later is KEPT on: plain operator/START `set` (below), the deferred scheduler template
    # (install_intent.json prompt, unchanged), and any quiet-mode template (quiet =
    # forever AND later in loops.py:467 — none exists in this repo's controller paths).
    case "$ARO_RESTORE_ACTION" in
      set)    TEXT="/loop $INTERVAL Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop) --forever";;
      resume) TEXT="/loop resume";;
      *) echo "FATAL: unusable restore action '$ARO_RESTORE_ACTION'"; exit 2;;
    esac
    # f123 F3 guard verification outcome: the tick path (gateway loop-tick) checks the
    # instruction-level ESTOP sentinel and STATE only INSIDE the coordinator turn; a bare
    # `/loop set` send itself had NO ESTOP/manual-pause gate on the restore path (the pre-send
    # revalidation checked the ROW shape only). The immediate first tick a --later-less restore
    # schedules would therefore land even under a fresh ESTOP/operator pause — a guard bypass.
    # Fix HERE (never weaken a guard to make the tick land): refuse the restore send when the
    # ESTOP sentinel exists or the pinned STATE records an operator pause. Advisory-only STATE
    # pin (missing/unreadable = no gate, reconcile's own row-level holds still apply).
    if [ -f "${HERMES_HOME:-$HOME/.hermes}/ESTOP" ] || [ -f "$HOME/.hermes-next/ESTOP" ]; then
      echo "REFUSED: ESTOP sentinel present — restore send withheld (no immediate tick under ESTOP)"; exit 3
    fi
    if [ -n "${CAMPAIGN_STATE_PATH:-}" ] && [ -f "$CAMPAIGN_STATE_PATH" ]; then
      SP_ST=$(python3 -c 'import json,sys
try:
    p=(json.load(open(sys.argv[1])).get("pause") or {})
    print("held" if (p.get("active") is True and p.get("actor")=="operator") else "clear")
except Exception: print("clear")' "$CAMPAIGN_STATE_PATH" 2>/dev/null) || SP_ST="clear"
      [ "$SP_ST" = "held" ] && { echo "REFUSED: STATE records an operator pause — restore send withheld (pause wins, never self-released)"; exit 3; }
    fi
    WIRE_PROMPT="Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)";;
  hash-pin) cmd_hash_pin; exit 0;;
  *) echo "REFUSED: command '$CMD' not whitelisted (set|status|pause|resume|stop|reconcile|hash-pin|identity-check)"; exit 3;;
esac
[ "$CMD" != "set" ] || case "$SET_MODE" in legacy|after-idle|idle-gated) ;; *) echo "REFUSED: unusable set mode '$SET_MODE'"; exit 3;; esac
WIRE_PROMPT="Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"  # EXACT key for check_loop_row (a substring once let a prefix misclassify)
# aro t1 reconcile restore: SECS was parsed in cmd_reconcile; the legacy `WIRE_PROMPT` line
# above re-derives the identical text (INSTR was set in the reconcile dispatch arm), so
# check_loop_row's EXACT key matches for both the pre-check and the confirmation poll.
# ONLY set/reconcile need SECS — status/pause/resume/stop must NOT parse the (empty) INTERVAL
# or they would exit 3 before running (the ROWS regression this guard fixes).
# fd r7: on the reconcile restore path ONLY the `set` action needs SECS (the resume wire text
# is "/loop resume" — a defaulted tick arg must not refuse a schedule-pause resume restore).
if [ "$CMD" = "set" ] || { [ "$CMD" = "reconcile" ] && [ "${ARO_RESTORE_ACTION:-}" = "set" ]; }; then
  [ -n "$SECS" ] || SECS=$(parse_interval_secs "$INTERVAL") || SECS="BAD"
  [ "$SECS" != "BAD" ] || { echo "REFUSED: unusable interval '$INTERVAL'"; exit 3; }
fi
# r6 R6-4: PRE-SEND durable validation — a PRESENT row unparseable or status not active|paused refuses exit 2 BEFORE any node invocation. "cleared" is wire-WRITTEN on BOTH rows (loops.py:274-279 stop => audit-preserving; has_loop() = active|paused at :384 — absent-equivalent, same as row_state's mapping).
for PREF in loop heartbeat; do
  PRAW=$(meta_value "$PREF:$SESSION_ID") || exit 2
  [ -n "$PRAW" ] || continue
  PST=$(json_field "$PRAW" status) || { echo "FATAL: malformed durable row for $PREF:$SESSION_ID (json unparsable)" >&2; exit 2; }
  # aro t1: reconcile already classified the RAW LOOP row (done/cleared are restore classes for
  # it); the legacy send-path validation must not abort a reconcile restore on those statuses.
  # r4 low: the exemption is scoped to the LOOP PREFIX ONLY — a malformed heartbeat row (any
  # out-of-contract status) still fail-closes exit 2 even under reconcile (r6 R6-4 pre-send
  # invariant: nothing classified the heartbeat row, so it must never pass).
  case "$PST" in active|paused|cleared) ;;
    *) [ "$CMD" = "reconcile" ] && [ "$PREF" = "loop" ] || { echo "FATAL: malformed durable row for $PREF:$SESSION_ID (status not active|paused)" >&2; exit 2; } ;;
  esac
done

# --- set step 0: durable pre-check BEFORE any send ------------------------------
if [ "$CMD" = "set" ]; then  # FOREIGN live loop is never silently replaced (loops.py set() replaces per-session -> send withheld)
  # FD-INSTALLED-CONFIRM r8: a PLAIN set invoked from the coordinator's OWN active turn
  # would pass the lease check (self-exemption), initiate the native send, then block in
  # the confirm-wait poll — the turn lifecycle kills the shell (~10 s budget) before any
  # confirmation. Detect the caller-turn lease FIRST (SAME lease/session state the
  # refused-agent-running check uses: the session_turn_leases row keyed by the resolved
  # SESSION_ID — no new identity sources), and refuse BEFORE the send with the
  # --after-idle hint. Guard must NOT block: (a) the detached scheduler's own
  # --idle-gated install attempts (they run in their own process context with NO session
  # env; when the lease is held by ANOTHER party the existing refused-agent-running path
  # stays byte-identical below), (b) script-mode cron recovery (cron surface carries NO
  # session env, so no caller turn can exist), (c) external operator control from an idle
  # context (no lease row = idle), (d) --after-idle / --idle-gated arms (they never enter
  # this synchronous send path). Read failure = ENVIRONMENT exit 2 (never fail-open),
  # mirroring lease_state's contract. Fired BEFORE any durable read/write and BEFORE the
  # send-ledger ATTEMPT line: no send initiated, pre-existing intent untouched.
  if [ "$SET_MODE" = "legacy" ]; then
    S1_SELF=$(lease_state "$SESSION_ID"); S1_SELF_RC=$?
    [ "$S1_SELF_RC" -eq 2 ] && exit 2            # lease read failure = ENVIRONMENT, never "idle"
    if [ "$S1_SELF" = "busy" ]; then
      echo "REFUSED: confirm-wait cannot run under the caller turn lease — use --after-idle (deferred scheduler confirms detached)"; exit 3
    fi
  fi
  if check_loop_row "$WIRE_PROMPT" "$SECS" active; then
    echo "ALREADY: own suitable loop:<$SESSION_ID> timer exists (prompt/interval/active match) — reuse, no send"
    echo "VERDICT: already"   # A5/OCR fix 8: machine-readable final-line token for the scheduler
    # A5/OCR fix 12: NO fabricated `NATIVE: none` here — this path never sends and never ran the
    # opener scan; a NATIVE claim (or its negation) is only meaningful on paths that actually
    # sent (`set` confirm) or scanned (`status`). The ALREADY + VERDICT lines are the contract.
    exit 0
  fi
  LOOP_ST=$(row_state loop) || exit 2
  if [ "$LOOP_ST" != "absent" ] && ! check_loop_row "$WIRE_PROMPT" "$SECS" paused; then
    # aro t1: this pre-check runs ONLY for plain `set` (CMD=set). A reconcile restore never
    # reaches it (its dispatch arm is `reconcile`, classified by the decision table before any
    # send), so the flag-gated re-arm branch here was dead (ocr r1 low) — the strict foreign-row
    # refusal is unconditional again.
    # fd r7 pair-bound ownership: on a VERIFIED pair the row keyed by the route session is the
    # campaign's OWN same-chat row — an active pair-bound row with a drifting prompt/interval is
    # the reconcile-replace class, never the foreign-refusal class; F4 stays for genuinely
    # foreign rows (no pair relation) and every non-pair shape is byte-identical.
    OWNROW_ROUTE=""
    if [ -f "$SERVED/provisioned_pair.json" ]; then
      ROUTE_CHAT_ID=""
      read_own_row loop >/dev/null 2>&1 || true   # malformed route/row -> OWNROW_ROUTE stays "" -> NOT pair-bound -> legacy refusal
      OWNROW_ROUTE="$ROUTE_CHAT_ID"
    fi
    PB_OWN=0
    [ "$LOOP_ST" = "active" ] && row_is_pair_bound_own "$OWNROW_ROUTE" && PB_OWN=1
    if [ "$PB_OWN" = "1" ]; then
      echo "NOTE: pair-bound own loop:<$SESSION_ID> row is $LOOP_ST with a drifting prompt/interval (route.chat_id $OWNROW_ROUTE = verified pair route) — replace is the reconcile/restore class, send withheld on plain set"
      echo "VERDICT: already"   # machine-readable terminal token (VERDICT emission contract)
      exit 0
    else
      echo "REFUSED: foreign loop:<$SESSION_ID> timer is $LOOP_ST (prompt/interval differ) — left in place"; exit 3
    fi
  fi
  # --- idle-gated: the decision table gates EVERY send; busy refuses exit 3 immediately ---
  if [ "$SET_MODE" = "idle-gated" ]; then
    S1=$(lease_state "$SESSION_ID"); S1RC=$?
    [ "$S1RC" -eq 2 ] && exit 2                # S1 read failure = ENVIRONMENT, never "idle"
    if [ "$S1" = "busy" ] || ! s2_idle; then
      echo "S1: $S1"                             # machine-readable leg state for the scheduler (hold vs refusal)
      if [ "$S1" = "busy" ]; then
        echo "VERDICT: busy-refused"             # A5/OCR fix 8: S1 busy = a real agent-running refusal (consumes the attempt)
      else
        echo "VERDICT: unknown-s2"               # S1 idle + S2 not positively idle = unknown-S2 hold (never an attempt)
      fi
      echo "REFUSED: Agent is running (lease/session busy)"; exit 3   # hold on unknown S2 = same refusal verdict, no send
    fi
  fi
  echo "== set baseline (pre-send durable: loop $LOOP_ST)"
fi
# --- after-idle: arm = write intent + spawn the DETACHED scheduler; NO send, NO lock hold ---
if [ "$CMD" = "set" ] && [ "$SET_MODE" = "after-idle" ]; then
  # raw-string knob validation, same discipline as the watchdog knobs (r7 M2/r8 L206)
  case "${INSTALL_POLL_SECS:-30}" in ""|*[!0-9.]|*.*.*|.*|*.) echo "FATAL: INSTALL_POLL_SECS must be a bare non-negative decimal, got '${INSTALL_POLL_SECS:-30}'" >&2; exit 2;; esac
  SCHED="$(cd "$(dirname "$0")" && pwd)/install_scheduler.sh"
  [ -f "$SCHED" ] || { echo "FATAL: scheduler script missing: $SCHED"; exit 2; }
  INTENT="$SERVED/install_intent.json"
  # A5 (LOW, overlapping arms): an intent WITHOUT a receipt means a scheduler is (or was last)
  # armed on THIS served dir and hasn't concluded — refuse the second arm (exit 3) so two
  # detached schedulers can never race one served dir. Re-arming after a CONCLUDED run is fine
  # (receipt present); a stale intent with no receipt after a hard kill is operator-cleanable
  # (rm the intent) — the refusal NAMES the files, never silently overwrites.
  if [ -f "$INTENT" ] && [ ! -f "$SERVED/install_receipt.json" ]; then
    echo "REFUSED: install already armed ($INTENT exists, no install_receipt.json yet) — one scheduler per served dir; remove the intent to re-arm"; exit 3
  fi
  INSTR_B64=$(base64 < "$INSTR" | tr -d '\n') || { echo "FATAL: cannot read instruction file $INSTR"; exit 2; }
  ( INTENT_OUT="$INTENT" INSTR_FILE="$INSTR" INSTR_B64="$INSTR_B64" AFTER_IDLE_BUDGET="$AFTER_IDLE_BUDGET" \
      INTERVAL_SECS="$SECS" INTERVAL_TOKEN="$INTERVAL" WIRE_PROMPT="$WIRE_PROMPT" SESSION_ID="$SESSION_ID" SERVED_DIR="$SERVED" \
    python3 - <<'PY'
import json, os, time
d = {
    "armed_at": time.time(),
    "budget_secs": str(os.environ["AFTER_IDLE_BUDGET"]),
    "interval_secs": str(os.environ["INTERVAL_SECS"]),
    "interval_token": os.environ["INTERVAL_TOKEN"],
    "instruction_path": os.environ["INSTR_FILE"],
    "instruction_b64": os.environ["INSTR_B64"],
    "prompt": os.environ["WIRE_PROMPT"],
    "prompt_sha256": __import__("hashlib").sha256(os.environ["WIRE_PROMPT"].encode()).hexdigest(),
    "session_id": os.environ["SESSION_ID"],
    "served_dir": os.environ["SERVED_DIR"],
}
tmp = os.environ["INTENT_OUT"] + ".pytmp.%d" % os.getpid()   # A6/OCR LOW: uniqueness derived INSIDE python — the heredoc-literal `$$` never expands, so the shell-side cleanup named a different file (a stale .pytmp could survive a failed write)
# A8 LOW: create the tmp ALREADY 0600 (os.open + fdopen) — the intent is never briefly
# world-readable at the TMP path either (chmod-after-write left an umask-wide window).
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(d, f, indent=1)   # json.dumps escapes EVERY string field (A5/OCR fix 2: paths/ids with quotes or backslashes can no longer corrupt the intent)
    f.flush(); os.fsync(f.fileno())
os.replace(tmp, os.environ["INTENT_OUT"])   # ATOMIC finalize at the REAL intent path: a failed write never leaves a half-intent at the target (A5: the old printf-into-TMPJ + mv shape is replaced by write-elsewhere + rename HERE)
PY
  ) || { rm -f "$INTENT".pytmp.* 2>/dev/null; echo "FATAL: cannot write install intent"; exit 2; }
  chmod 600 "$INTENT" || { echo "FATAL: cannot chmod 600 install intent ($INTENT)" >&2; exit 2; }   # A5 LOW: a failed chmod fails the arm LOUDLY (was: silent best-effort)
  echo "== armed: install intent written ($INTENT); spawning detached scheduler (no send from THIS invocation)"
  echo "VERDICT: armed"   # A6/OCR LOW: terminal machine token on the arm path (VERDICT emission contract)
  # env pass-through (A3 bugfix): the caller's INSTALL_* knobs MUST survive (INSTALL_POLL_SECS
  # defaults to 30 when unset — an empty forward must never reach the scheduler's validator),
  # INSTALL_BUDGET_SECS defaults to the armed budget but a caller-provided value wins (the
  # scheduler caps it at the intent budget — min semantics), and SCHED_TZ (a campaign-chat.env
  # pin read via the ENVIRONMENT by the scheduler's window gate) is exported when pinned
  # (sourcing does NOT export it; the detached exec would silently drop it).
  ( exec 42>&- </dev/null >/dev/null 2>&1; \
      INSTALL_ATTEMPTS="${INSTALL_ATTEMPTS:-3}" INSTALL_POLL_SECS="${INSTALL_POLL_SECS:-30}" \
      INSTALL_BUDGET_SECS="${INSTALL_BUDGET_SECS:-$AFTER_IDLE_BUDGET}" \
      SET_CONFIRM_POLL_N="${SET_CONFIRM_POLL_N:-}" SET_CONFIRM_POLL_SECS="${SET_CONFIRM_POLL_SECS:-}" \
      export INSTALL_ATTEMPTS INSTALL_POLL_SECS INSTALL_BUDGET_SECS SET_CONFIRM_POLL_N SET_CONFIRM_POLL_SECS; \
      # A8 M5: the A7 attempts-cap knob must survive the detached exec too (production default
      # 200 lives IN the scheduler; an unset forward stays unset-equivalent there).
      INSTALL_MAX_ATTEMPT_RECORDS="${INSTALL_MAX_ATTEMPT_RECORDS:-}"; export INSTALL_MAX_ATTEMPT_RECORDS; \
      # A5/OCR fix 5: SCHED_TZ is a TEST-MODE-ONLY seam — exported only when the arm itself
      # runs in the explicitly designated isolated test mode; production never forwards it.
      if [ "${INSTALL_TEST_MODE:-0}" = "1" ] && [ -n "${SCHED_TZ:-}" ]; then export SCHED_TZ; fi; \
      # r4 M4 follow-through: INSTALL_TEST_MODE is a served-env-file designation — the ambient
      # channel is unset before sourcing (header hygiene), and sourcing does NOT export, so the
      # detached scheduler (which needs the SAME designation to skip its pin gate, receipt
      # records it) would silently drop into production mode. Forward the SOURCED value on the
      # same seam as SCHED_TZ: exported only when the served file pinned it; production env
      # files never set it, so production arms never forward it (ambient stays irrelevant).
      if [ "${INSTALL_TEST_MODE:-0}" = "1" ]; then export INSTALL_TEST_MODE; fi; \
      exec "$SCHED" "$SERVED" ) &
  DISOWN_PID=$!
  disown "$DISOWN_PID" 2>/dev/null || true
  echo "ARMED: receipt $SERVED/install_receipt.json"
  exit 0
fi
# --- one send, then one tracked confirmation process ---------------------------
# r6 R6-1: stop is a NO-OP unless a loop row was PRESENT pre-send — the native /loop stop fall-through CLEARS a paused legacy heartbeat (loops.py:704-721, irreversible). Decide BEFORE any node invocation.
PRE_LOOP=""; [ "$CMD" = "stop" ] && { PRE_LOOP=$(row_state loop) || exit 2; }
[ "$CMD" = "stop" ] && [ "$PRE_LOOP" = "absent" ] && { echo "ALREADY: no active loop — nothing to stop"; echo "NATIVE: $(read_tail)"; exit 0; }
[ "$CMD" = "stop" ] && B_TAIL=$(read_tail)
# lig t1: status takes its baseline in the case block below (the stale-tail settle rule needs
# the PRE-STATUS tail, captured with the other commands before node runs; the old extra
# pre-node capture here was dead — overwritten before any consumer — A8 LOW).
# PATH node wins (honors pinned/aliased); ~/.hermes/tools glob fallback (an `ls <glob>` no-match aborts via errexit BEFORE the own FATAL).
NODE="$(command -v node 2>/dev/null || true)"
[ -n "$NODE" ] || { for c in "$HOME"/.hermes/tools/node-*/bin/node; do [ -x "$c" ] && NODE="$c" && break; done; }
[ -n "$NODE" ] || { echo "FATAL: node not found"; exit 2; }
[ -n "${CHAT_SEND_JS:-}" ] && [ -f "$CHAT_SEND_JS" ] || { echo "FATAL: CHAT_SEND_JS not pinned or missing"; exit 2; }
# aro t1 send ledger (dir 24, AC6): every send attempt = one ledger line (target + verdict).
# The verdict is patched after the bounded send below; the ATTEMPT line exists BEFORE the
# send so a hang/kill can never lose the audit record (patch-on-complete, .tmp+rename).
LEDGER="$SERVED/send_ledger.jsonl"
LEDGER_TS=$(python3 -c 'import time;print("%.6f" % time.time())')
# ocr r1 low: build the record via python json.dumps (NOT raw printf interpolation) — a quote or
# backslash inside CAMPAIGN_CHAT_ID (a served env pin) must not yield malformed JSON that would
# break patch_ledger's json.loads.
# ocr r2+r3 low: the ledger carries target chat ids — create it 0600 ATOMICALLY via
# os.open(O_CREAT|O_APPEND, 0o600) (no umask-wide >> window, no post-hoc chmod), and cap the
# file at the last 200 records (bounded audit trail under the single-flight lock).
CMD="$CMD" TARGET_CHAT="$CAMPAIGN_CHAT_ID" LEDGER_TS="$LEDGER_TS" python3 -c '
import json, os, sys
path = sys.argv[1]
rec = {"ts": float(os.environ["LEDGER_TS"]), "cmd": os.environ["CMD"],
       "target": os.environ["TARGET_CHAT"], "verdict": "attempted"}
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
try:
    os.write(fd, (json.dumps(rec) + "\n").encode())
finally:
    os.close(fd)
try:  # bounded audit: keep the newest 200 records when the file grows past 400 lines
    lines = open(path).read().splitlines()
    if len(lines) > 400:
        tmp = path + ".tmp.%d" % os.getpid()
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try: os.write(fd, ("\n".join(lines[-200:]) + "\n").encode())
        finally: os.close(fd)
        os.replace(tmp, path)
except OSError:
    pass
' "$LEDGER" || { echo "FATAL: cannot append send ledger" >&2; exit 2; }
patch_ledger() {  # patch_ledger <verdict> — rewrite the ATTEMPTED line's verdict (last line)
  local v="$1"
  python3 - "$LEDGER" "$v" <<'PY'
import json, os, sys
path, verdict = sys.argv[1:]
try:
    lines = open(path).read().splitlines()
    rec = json.loads(lines[-1]); rec["verdict"] = verdict
    tmp = path + ".tmp.%d" % os.getpid()
    # HIGH (ocr r4): the ledger carries target chat ids — the append path creates it 0600
    # atomically; this rewrite must not swap a looser 0644 inode into place (the first patched
    # verdict made the file world-readable, defeating the hardening).
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f: f.write("\n".join(lines[:-1] + [json.dumps(rec)]) + "\n"); f.flush(); os.fsync(f.fileno())
    os.replace(tmp, path)
except Exception:
    # ocr r2 low: a corrupt tail must not stay 'attempted' SILENTLY (audit gap) — leave a
    # distinct machine-readable trace line, then keep the send's success verdict intact.
    sys.stderr.write("LEDGER-PATCH-FAILED: corrupt send_ledger.jsonl tail — verdict stays 'attempted' (audit gap)\n")
PY
}
echo "== send to campaign chat $CAMPAIGN_CHAT_ID (runtime $ORCA_RUNTIME_ID, profile $ORCA_USER_DATA_PATH): $TEXT"
# freshness baselines MUST be captured BEFORE the send (a later baseline could already contain the reply); stop already took its own above
case "$CMD" in set|status|pause|resume|reconcile) B_TAIL=$(read_tail);; esac
# ocr r2 low: re-validate the row's RAW status immediately before the restore send — the decision
# table read the row BEFORE the cron leg, and a concurrent gateway transition in between (operator
# /loop stop clearing the row mid-flight) must not get re-armed by a stale classification. The
# single-flight lock serializes controller invocations only, never gateway transitions.
# Semantics: the target of every restore action is ACTIVE. Row unchanged -> send. Row ALREADY
# active -> the gateway applied the effect concurrently (fixture emulators apply the mutation on
# the first CLI read): withhold the redundant send, verdict reconciled, ledger 'skipped-concurrent'.
# Row moved to ANY OTHER state (cleared/done/absent — e.g. an operator /loop stop landed) ->
# fail-closed abort, no send.
if [ "$CMD" = "reconcile" ] && [ -n "${ARO_RESTORE_ACTION:-}" ]; then
  NOW_ST=$(row_raw_status loop) || { echo "FATAL: raw status re-read failed (pre-send)" >&2; exit 2; }
  if [ "$NOW_ST" != "$ROW_ST" ] && [ "$NOW_ST" != "active" ]; then
    echo "FATAL: loop row changed under reconcile ($ROW_ST -> $NOW_ST) between classification and send — aborting, no restore" >&2
    patch_ledger "stale-classification"
    exit 2
  fi
  if [ "$NOW_ST" = "active" ] && [ "$ROW_ST" != "active" ]; then
    echo "ROW: loop row already active (gateway applied the restore concurrently) — send withheld"
    patch_ledger "skipped-concurrent"
    echo "VERDICT: reconciled"
    exit 0
  fi
  # M7 (ocr r4) + A8 low (ocr r5): the cleared exactly-once carrier is created at ATTEMPT
  # time — BEFORE the restore send, after the stale-classification revalidation above — so a
  # crashed or timed-out controller still consumes THIS cleared event's one-shot budget. It is
  # removed when the re-arm is CONFIRMED installed (the confirm block below) AND on every
  # unconfirmed verdict (no-confirmation / send-timeout / send-failed / stale-classification —
  # the one-send restore seam cannot create a second event), so a transient gateway fault can
  # never permanently disarm the campaign; the budget is per-cleared-EVENT, self-healing.
  if [ "$ROW_ST" = "cleared" ]; then : > "$SERVED/.cleared_rearm_used" 2>/dev/null; fi
fi
# bounded send (SEND_TIMEOUT_SECS, default 60s); node stdio DETACHED: an orphaned child inheriting stdout/stderr would hold the caller's capture pipe open forever — judged by EXIT STATUS only. r6 R6-2 TWO-STAGE watchdog: SIGTERM at budget, SIGKILL after SEND_KILL_GRACE_SECS — a TERM-immune child must never wedge `wait`; the FATAL timeout verdict ALWAYS lands. r7 M2/r8 L206: knobs validated BEFORE the send, PURE-BASH on the RAW string (NO awk -v: BSD awk processes escapes, '5\60' validates as "50" while sleep sees the raw and dies -> watchdog disarmed). M6 (ocr r2)/M4 (ocr r3): decimals stay legal and the watchdog keeps EXACT-knob TERM timing; only the KILL-grace stage is ceil-stepped (see below).
SEND_TIMEOUT_SECS="${SEND_TIMEOUT_SECS:-60}"; SEND_KILL_GRACE_SECS="${SEND_KILL_GRACE_SECS:-2}"
# M6 (ocr r2)/M4 (ocr r3): the validator keeps the bare-positive-decimal contract ('60s',
# backslashes, signs, zero stay FATAL — the RAW string is what sleep sees); the watchdog keeps
# EXACT-knob TERM timing (single `sleep "$SEND_TIMEOUT_SECS"`, decimals legal on GNU+BSD) and
# the FATAL verdict reports the ORIGINAL knob value. Only the grace stage is ceil-stepped.
for KNOB in SEND_TIMEOUT_SECS SEND_KILL_GRACE_SECS; do
  V="${!KNOB}"; BAD=0
  case "$V" in ""|*[!0-9.]*|*.*.*|.*|*.) BAD=1;; esac                          # empty/backslash/sign/suffix/>1 dot/dangling dot
  case "$V" in *[1-9]*) ;; *) BAD=1;; esac                                     # zero never disables the timeout
  [ "$BAD" = 0 ] || { echo "FATAL: $KNOB must be a bare positive decimal, got '$V'" >&2; exit 2; }
done
# M6 (ocr r2)/M4 (ocr r3): decimals stay contract-legal (r7m2/r8l206), and the watchdog keeps
# EXACT-knob timing: the whole budget sleeps in ONE `sleep "$SEND_TIMEOUT_SECS"` (sleep accepts
# decimals on GNU+BSD — TERM fires AT the knob, not ceil(knob)); only the LIVENESS POLLING is
# sliced into 1s steps (controller-death exit), and the grace stage uses ceil steps.
SEND_KILL_GRACE_STEPS=$(python3 -c 'import math,sys; print(math.ceil(float(sys.argv[1])))' "$SEND_KILL_GRACE_SECS")
SEND_T0=$(python3 -c 'import time;print(time.time())')  # structural-rule (b): the opener must be timestamped AFTER THIS SEND, not process start (A5/OCR fix 1)
CAMPAIGN_CHAT_ID="$CAMPAIGN_CHAT_ID" ORCA_ASAR_DIR="$ORCA_ASAR_DIR" ORCA_USER_DATA_PATH="$ORCA_USER_DATA_PATH" \
  42>&- "$NODE" "$CHAT_SEND_JS" "$CAMPAIGN_CHAT_ID" "$TEXT" </dev/null >/dev/null 2>&1 &
SEND_PID=$!
# aro t1 (a8m2 orphan class): the watchdog must NOT outlive the controller. The scheduler's TERM
# handler TERMs the controller; if the controller dies first its children re-parent and the
# handler's follow-up `pkill -KILL -P CHILD_PID` can MISS them (nothing matches the dead pid).
# FIX: slice the waits into 1s steps and EXIT as soon as the CONTROLLER is gone. Liveness target
# is CTRL_PID=$$ captured BEFORE the subshell — inside a subshell $PPID names the controller's
# PARENT (subshells inherit PPID), which would probe the launcher instead and both (a) linger
# while the launcher outlives the controller and (b) exit early when the launcher already exited.
# M6 (ocr r4): the budget stage is sliced into ~1s steps (see below) — worst-case orphan
# lifetime ~1s holds again. Two-stage TERM/KILL semantics unchanged.
CTRL_PID=$$
# M6 (ocr r4): slice the budget into 1s steps (whole seconds + the fractional remainder as the
# final sleep) so controller-death is detected within ~1s AND TERM still fires at the knob
# (total slept time = SEND_TIMEOUT_SECS exactly; liveness probes run between whole-second
# steps only). On controller death the watchdog still KILLs the send child before exiting —
# an orphaned TERM-ignored send child must never outlive its reaper (the a8m2 hung-send class).
( exec 42>&-; \
  SLEEP_WHOLE=$(python3 -c 'import math,sys; v=float(sys.argv[1]); print(max(int(math.floor(v)) - 1, 0))' "$SEND_TIMEOUT_SECS" 2>/dev/null); \
  SLEEP_TAIL=$(python3 -c 'import math,sys; v=float(sys.argv[1]); w=max(int(math.floor(v)) - 1, 0); print(v - w)' "$SEND_TIMEOUT_SECS" 2>/dev/null); \
  S=0; while [ "$S" -lt "$SLEEP_WHOLE" ]; do sleep 1 2>/dev/null; S=$((S+1)); kill -0 "$CTRL_PID" 2>/dev/null || { kill -KILL "$SEND_PID" 2>/dev/null; exit 0; }; done; \
  sleep "$SLEEP_TAIL" 2>/dev/null; kill -0 "$CTRL_PID" 2>/dev/null || { kill -KILL "$SEND_PID" 2>/dev/null; exit 0; }; \
  kill -TERM "$SEND_PID" 2>/dev/null; \
  G=0; while [ "$G" -lt "$SEND_KILL_GRACE_STEPS" ]; do sleep 1 2>/dev/null; G=$((G+1)); kill -0 "$CTRL_PID" 2>/dev/null || { kill -KILL "$SEND_PID" 2>/dev/null; exit 0; }; done; \
  kill -KILL "$SEND_PID" 2>/dev/null ) </dev/null >/dev/null 2>&1 &
WATCHDOG_PID=$!
set +e
wait "$SEND_PID" 2>/dev/null; SEND_RC=$?
kill "$WATCHDOG_PID" 2>/dev/null || true; wait "$WATCHDOG_PID" 2>/dev/null || true
set -e
if [ "$SEND_RC" -ne 0 ]; then  # verdict AFTER the bounded wait (r6 R6-2: the timeout must be OBSERVED, never raced)
  # A8 low (ocr r5): a failed/timeout send must RELEASE the cleared exactly-once carrier —
  # the budget is per-EVENT and self-healing (see the ATTEMPT-time creation above); the
  # one-send restore seam cannot create a second cleared event inside this invocation.
  if [ "${ROW_ST:-}" = "cleared" ]; then rm -f "$SERVED/.cleared_rearm_used" 2>/dev/null; fi
  case "$SEND_RC" in 143|137) echo "FATAL: send exceeded ${SEND_TIMEOUT_SECS}s (SEND_TIMEOUT_SECS) — node killed, exchange NOT counted"; patch_ledger "send-timeout";;
    *) echo "FATAL: send failed (exit $SEND_RC) — exchange NOT counted"; patch_ledger "send-failed";; esac; exit 1
fi
patch_ledger "sent"
# --- confirmation poll: ONE tracked process per command. The checker is one of THIS SCRIPT'S OWN functions (never caller data); its exit 2 is ENVIRONMENT: ABORT as exit 2 immediately, never demote it to a failed poll round.
run_durable() {  # sets DURABLE_RC: 0 ok, 1 not-confirmed, 2 environment
  local fn="$1"; shift; set +e; ( "$fn" "$@" ); DURABLE_RC=$?; set -e
  [ "$DURABLE_RC" -ge 2 ] && { echo "FATAL: durable check aborted ($fn exit $DURABLE_RC) — environment fault" >&2; exit 2; }
  return 0
}
confirm() {  # confirm <marker-regex> <fn-name> [fn-args...] -> 0 durable ok, 1 not (env faults exit 2 inside run_durable)
  local marker="$1" fn="$2"; shift 2; local i native="" durable=0 ST
  for i in $(seq 1 "$POLL_N"); do
    sleep "$POLL_SECS" 42>&-
    if [ -z "$native" ]; then
      TAIL=$(read_tail)
      if [ -n "$TAIL" ] && [ "$TAIL" != "$B_TAIL" ] && printf '%s' "$TAIL" | grep -qE "$marker"; then native="$TAIL"; fi
    fi
    if [ "$fn" = ":" ]; then
      # r6 R6-3 inline tiebreak: capture re-checked EVERY round; a failed durable read aborts exit 2 on the FIRST failure — never a demoted poll round.
      ST=$(row_state "$TIEBREAK_PREFIX") || { echo "FATAL: durable read failed ($CMD poll)" >&2; exit 2; }
      [ "$ST" = "$WANT" ] && durable=1 && break
    else
      run_durable "$fn" "$@"
      [ "$DURABLE_RC" -eq 0 ] && { durable=1; break; }
    fi
  done
  [ -n "$native" ] && echo "NATIVE: $native"
  return "$([ "$durable" = 1 ] && echo 0 || echo 1)"
}
if ! TB_LOOP=$(row_state loop) || ! TB_HB=$(row_state heartbeat); then echo "FATAL: durable read failed (tiebreak scan)" >&2; exit 2; fi  # a FAILED read must not silently pin loop (F7)
TIEBREAK_PREFIX=$( { [ "$TB_LOOP" != "absent" ] && echo loop; } || { [ "$TB_HB" != "absent" ] && echo heartbeat; } || echo loop )

case "$CMD" in
  set)
    confirm '↻ Loop set' check_loop_row "$WIRE_PROMPT" "$SECS" active \
      && { echo "SET ok: durable loop:<$SESSION_ID> verified (prompt exact, interval $SECS numeric, active)"; echo "VERDICT: installed"; exit 0; }
    echo "FATAL: set not confirmed within budget ($POLL_N x ${POLL_SECS}s): no fresh native «↻ Loop set» + durable all-fields match — installation NOT counted"; patch_ledger "no-confirmation"; echo "VERDICT: no-confirmation"; exit 1;;
  reconcile)
    # aro t1 restore confirmation: the reconcile restore reuses the `set` poll (durable
    # all-fields verify) or the resume poll (tiebreak status), then appends the reconcile
    # verdict lines. Exactly ONE restore action ran; a second reconcile re-evaluates.
    if [ "$ARO_RESTORE_ACTION" = "resume" ]; then
      # H2 (ocr r2): confirm's inline tiebreak compares $ST against $WANT — on this path the
      # pause|resume arm (the only other WANT writer) never ran, and under set -u the first
      # poll round crashed rc 1 AFTER the /loop resume send went out (unbound variable).
      WANT=active
      confirm '▶ Loop resumed' : \
        && { echo "RESUME ok: durable $TIEBREAK_PREFIX:<$SESSION_ID> verified active"; echo "VERDICT: restored"; exit 0; }
      echo "FATAL: reconcile resume not confirmed within budget ($POLL_N x ${POLL_SECS}s)"; patch_ledger "no-confirmation"; echo "VERDICT: no-confirmation"; exit 1
    fi
    confirm '↻ Loop set' check_loop_row "$WIRE_PROMPT" "$SECS" active \
      && { echo "RESTORE ok: durable loop:<$SESSION_ID> verified (prompt exact, interval $SECS numeric, active)";
           # M7 (ocr r4): the cleared exactly-once carrier is created at ATTEMPT time (before the
           # send) and REMOVED here — the re-arm is now CONFIRMED installed, so the next genuine
           # cleared event gets a fresh exactly-once budget (re-armable once PER cleared event).
           [ "$ROW_ST" = "cleared" ] && rm -f "$SERVED/.cleared_rearm_used"
           echo "VERDICT: restored"; exit 0; }
    echo "FATAL: reconcile restore not confirmed within budget ($POLL_N x ${POLL_SECS}s)"; patch_ledger "no-confirmation"
    # A9 H2 (ocr r6): the M7 contract (creation site) releases the per-event budget on EVERY
    # unconfirmed verdict — send-timeout/send-failed already release theirs; a burnt confirm
    # budget must too, or the next reconcile REFUSEs and the campaign stays disarmed.
    [ "${ROW_ST:-}" = "cleared" ] && rm -f "$SERVED/.cleared_rearm_used" 2>/dev/null
    echo "VERDICT: no-confirmation"; exit 1;;
  status)
    # R3 (r5): the first post-send read can be STALE (gateway lag) — settle vs the pre-send baseline (max 3 rounds) until the tail DIFFERS or is unchanged.
    SETTLE_N=$(( POLL_N < 3 ? POLL_N : 3 )); SETTLE=$(read_tail)
    for i in $(seq 1 "$SETTLE_N"); do
      [ -n "$SETTLE" ] && [ "$SETTLE" != "${B_TAIL:-}" ] && break
      sleep "$POLL_SECS" 42>&-; SETTLE=$(read_tail)
    done
    if ! LOOP_S=$(row_state loop) || ! LEGACY_S=$(row_state heartbeat); then echo "FATAL: durable read failed (status scan)" >&2; exit 2; fi
    # lig t1 structural NATIVE rule (RESEARCH S3, tightened A5 per OCR): a native claim is
    # admissible ONLY when ALL THREE hold — (a) a durable `messages` row role='user' whose
    # content carries the EXACT text this invocation sent as its prefix, (b) timestamped
    # AFTER THIS SEND (T0 captured at send time, not process start), and (c) the row PRECEDES
    # the matching assistant tail (messages.id < the tail entry's newest user-row id is not
    # enough — the tail is `orca agent read` text, so precedence is enforced as: at least one
    # qualifier row exists whose id > the id of any OLDER qualifier row set). Concretely: the
    # newest qualifier opener must be NEWER than any pre-existing opener from BEFORE the send
    # — i.e. the tail's turn was opened by THIS send, not recycled from an older /loop turn.
    # A coordinator restatement, or pause/stop/other /loop rows, never match (exact-prefix on
    # THIS send's text). Read failure = ENVIRONMENT exit 2 (never fail-open).
    # SQL: PREFIX (a) via LIKE with the sent text escaped (%/_/\\, apostrophes doubled for
    # the .param token) and the trailing % wildcard appended (EXACT equality was a contract
    # deviation); send-time bound (b) via :t0 (sqlite3 has no typed params — :t0 is
    # regex-guarded numeric); precedence (c) via id: a qualifier row must EXIST whose id >
    # every non-qualifier /loop user row id (a restatement cannot sandwich itself above our
    # opener) and, for a REPEATED identical send, the newest qualifier id must exceed the id
    # at process start (a stale opener from a previous identical send cannot answer twice —
    # fresh row = fresh turn). The opener must also PRECEDE the reply it pairs with (EXISTS
    # a later row — B6/OCR fix 5).
    # A6/OCR fix 11 (MEDIUM): the .param VALUE rides a single-quoted dot-command token, so an
    # apostrophe in $TEXT splits it (sqlite3 prints its help, the parameter stays UNBOUND, the
    # COUNT silently returns empty/0). Escape for THAT token: apostrophes DOUBLED (%' -> %'')
    # in addition to the LIKE-escapes for % _ \.
    LESC=$(printf '%s' "$TEXT" | sed -e 's/\\/\\\\/g' -e 's/%/\\%/g' -e 's/_/\\_/g' -e "s/'/''/g")
    # B6/OCR fix 5 (BLOCKING): (a) the frozen rule is PREFIX matching — the pattern must END
    # in the % wildcard (LIKE :txt without a trailing wildcard is EXACT equality, not prefix);
    # (b) the opener must PRECEDE the matching assistant reply: the settle loop tolerates a
    # stale pre-send tail, so a landed opener + stale reply used to yield NATIVE:<pre-send
    # tail> (misattribution). Enforced via EXISTS: an ASSISTANT row with id > opener id AND
    # timestamp > opener timestamp must follow the qualifier opener — no fresh reply after
    # the opener ⇒ NATIVE: none (BINDING). Read failure = ENVIRONMENT exit 2 (never fail-open).
    LESC_P="$LESC%"
    OPENERS=$(printf ".param init\n.param set :sid '%s'\n.param set :txt '%s'\nSELECT COUNT(*) FROM messages AS m WHERE m.session_id = :sid AND m.role = 'user' AND m.content LIKE :txt ESCAPE '\\\\' AND m.timestamp > %.6f AND m.id > COALESCE((SELECT MAX(o.id) FROM messages AS o WHERE o.session_id = :sid AND o.role = 'user' AND o.content LIKE :txt ESCAPE '\\\\' AND o.timestamp <= %.6f), 0) AND EXISTS (SELECT 1 FROM messages AS r WHERE r.session_id = :sid AND r.role = 'assistant' AND r.id > m.id AND r.timestamp > m.timestamp);\n" \
      "$SESSION_ID" "$LESC_P" "$SEND_T0" "$SEND_T0" 2>/dev/null \
      | sqlite3 "file:${HERMES_STATE_DB}?mode=ro" 2>/dev/null) || OPENERS=""
    case "$OPENERS" in ''|*[!0-9]*) echo "FATAL: durable read failed (opener scan)" >&2; exit 2;; esac
    NATIVE_OUT="$SETTLE"
    [ "$OPENERS" -gt 0 ] || NATIVE_OUT="none (no post-send /loop turn found)"
    echo "NATIVE: $NATIVE_OUT"
    echo "ROWS: loop=$([ "$LOOP_S" != "absent" ] && echo "$LOOP_S" || echo absent) legacy=$([ "$LEGACY_S" != "absent" ] && echo "$LEGACY_S" || echo absent)"
    exit 0;;
  pause|resume)
    # M5 (ocr r2): `pause --auto` is the SEAM for window/auto-stop paths — it records the
    # origin with actor=auto (dir 8: every controller-performed pause carries an origin, and
    # the auto-resume arm in loop_decision is reachable in production, not only via hand-seeded
    # fixtures). Plain `pause` stays actor=manual (operator intent, NEVER auto-resumed).
    PAUSE_ACTOR="manual"; PAUSE_CAUSE="operator-pause"
    # M3 (ocr r3): the --auto GATE lives in the first dispatch (pre-send). Here: actor selection
    # only. F3: write_pause_origin refuses to overwrite an existing manual marker.
    if [ "${3:-}" = "--auto" ]; then PAUSE_ACTOR="auto"; PAUSE_CAUSE="window-auto-stop"; fi
    WANT=$([ "$CMD" = "pause" ] && echo paused || echo active); MARK=$([ "$CMD" = "pause" ] && echo '⏸ Loop paused' || echo '▶ Loop resumed')
    confirm "$MARK" : && { echo "$CMD ok: durable $TIEBREAK_PREFIX:<$SESSION_ID> status=$WANT";
      # dir 8: every controller-performed pause records its ORIGIN (actor, cause, ts, lifecycle).
      # L11 (ocr r4): write_pause_origin rc 3 = an existing MANUAL marker was KEPT (auto write
      # refused) — print the kept verdict, never the recorded one (no contradictory audit line).
      if [ "$CMD" = "pause" ]; then
        PORC=0; write_pause_origin "$SESSION_ID" "$PAUSE_CAUSE" "$PAUSE_ACTOR" || PORC=$?   # A8 H2 (ocr r5): rc 3 = kept-manual path, NEVER an errexit abort
        [ "$PORC" -eq 3 ] && { echo "PAUSE-ORIGIN: kept ($PAUSE_ACTOR write refused — manual marker stands, $PAUSE_CAUSE)"; exit 0; }
        [ "$PORC" -eq 0 ] || exit 2
        echo "PAUSE-ORIGIN: recorded ($PAUSE_ACTOR, $PAUSE_CAUSE, lifecycle $(STATE_LIFECYCLE))"
      fi
      exit 0; }  # r6 R6-3: inline tiebreak re-checked EVERY round (a $(row_state …) helper dies only its subshell); abort exit 2 on the FIRST failed read
    echo "FATAL: $CMD not confirmed within budget ($POLL_N x ${POLL_SECS}s): no fresh native [$MARK] + durable $TIEBREAK_PREFIX:<$SESSION_ID> status=$WANT"; patch_ledger "no-confirmation"; exit 1;;
  stop)
    # errexit-safe poll (HIGH-2/r2 M-B; r4 F5; r5 R1): the durable absence check is an INLINE capture re-check EVERY round — a $(row_state loop) helper
    # dies only its subshell on a failed read, so the poll would misread ENVIRONMENT failure as a failed round. A candidate breaks the WAIT (the gateway
    # delete may land AFTER the render); the break rides the candidate, so a regressing read can never un-confirm (LATCH). ALREADY exited pre-send (r6
    # R6-1): a PRESENT row demands BOTH fresh native AND durable absence.
    LAST=""; CAND=""
    for i in $(seq 1 "$POLL_N"); do
      sleep "$POLL_SECS" 42>&-; LAST=$(read_tail)
      ST=$(row_state loop) || { echo "FATAL: durable read failed (stop poll)" >&2; exit 2; }
      if [ "$ST" = "absent" ] && [ -n "$LAST" ] && [ "$LAST" != "${B_TAIL:-}" ] && printf '%s' "$LAST" | grep -qE '✓ Loop stopped\.|No active loop\.'; then CAND="$LAST"; break; fi
    done
    if [ -n "$CAND" ]; then
      case "$CAND" in *'No active loop.'*) V="ALREADY: fresh No-active + durable absent";; *) V="STOP ok";; esac
      echo "$V"; echo "NATIVE: $CAND"; exit 0
    fi
    echo "FATAL: stop not confirmed within budget ($POLL_N x ${POLL_SECS}s): no fresh native [✓ Loop stopped.|No active loop.] + durable loop:<$SESSION_ID> absent"; patch_ledger "no-confirmation"; exit 1;;
esac
