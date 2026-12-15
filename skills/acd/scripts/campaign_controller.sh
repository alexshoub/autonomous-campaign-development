#!/bin/bash
# campaign_controller.sh — the ONLY wakeup-timer sender for a campaign chat-kind session; the LIVE /loop surface exclusively
# (/heartbeat and /hb are RETIRED on Hermes 0.23.6, commands.py:382-410). Pins live in <served-dir>/campaign-chat.env: CAMPAIGN_CHAT_ID,
# ORCA_ASAR_DIR, CHAT_SEND_JS, ORCA_USER_DATA_PATH, ORCA_CLI_PATH, ORCA_RUNTIME_ID, HERMES_STATE_DB (+ optional HERMES_CHAT_ID).
# ONE verified profile for EVERYTHING (agent show, send, read): ORCA_USER_DATA_PATH;
# runtime file $ORCA_USER_DATA_PATH/orca-runtime.json. Before ANY send: target == CAMPAIGN_CHAT_ID (chat-send double-checks);
# runtime binding (pinned runtimeId == ORCA_RUNTIME_ID, live pid; `orca agent show` _meta.runtimeId == pinned); sqlite3 +
# python3 present; HERMES_STATE_DB pinned/existing/openable; ALL durable reads READ-ONLY (`file:...?mode=ro`).
# Usage: campaign_controller.sh <served-dir> set <instruction-path> [interval]|status|pause|resume|stop — interval default 30m (tests may pass 1m); non-set -> the literal /loop <cmd>.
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
[ -f "$ENV_FILE" ] || { echo "FATAL: campaign-chat.env missing: $ENV_FILE"; exit 2; }; unset CAMPAIGN_CHAT_ID ORCA_ASAR_DIR CHAT_SEND_JS ORCA_USER_DATA_PATH ORCA_CLI_PATH ORCA_RUNTIME_ID HERMES_STATE_DB HERMES_CHAT_ID 2>/dev/null || true
. "$ENV_FILE" || { echo "FATAL: cannot source $ENV_FILE (missing/malformed/bad quoting — ENVIRONMENT, not a fall-through to empty pins)"; exit 2; }
for pin in CAMPAIGN_CHAT_ID ORCA_ASAR_DIR CHAT_SEND_JS ORCA_USER_DATA_PATH ORCA_CLI_PATH ORCA_RUNTIME_ID HERMES_STATE_DB; do [ -n "${!pin:-}" ] || { echo "FATAL: required pin $pin is unset/empty"; exit 2; }; done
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
if [ -z "${CONTROLLER_LOCK_FD:-}" ]; then
  exec python3 -c 'import fcntl, os, sys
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
os.environ["CONTROLLER_LOCK_FD"] = "42"; os.execv(argv[0], argv)' "$SERVED/controller.lock" "$0" "$@"
fi
trap 'rm -f "$SERVED/controller.lock.claim" 2>/dev/null' EXIT  # holder cleanup (stale side-car after SIGKILL: pid-liveness check handles it)
# inner pass: the ambient fd must prove it IS this run's held lock (r9 RH1)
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
SHOW=$(ORCA_USER_DATA_PATH="$ORCA_USER_DATA_PATH" "$ORCA_CLI_PATH" agent show "$CAMPAIGN_CHAT_ID" --json 2>/dev/null | python3 -c 'import sys,json; d=json.load(sys.stdin); meta=d.get("_meta") or d.get("result",{}).get("_meta") or {}; print(meta.get("runtimeId",""))') || SHOW=""
[ "$SHOW" = "$ORCA_RUNTIME_ID" ] || { echo "REFUSED: chat $CAMPAIGN_CHAT_ID runtimeId ($SHOW) != pinned $ORCA_RUNTIME_ID"; exit 3; }

# --- durable helpers (READ-ONLY state db; sessions resolve by BOUND sqlite3 .param lookup, charset-guarded first) ---
# RESOLUTION_PIN: lookups key on sessions.chat_id — CAMPAIGN_CHAT_ID on gateway-routed chats; ACP-bridged chats use the gateway's OWN local-… id (HERMES_CHAT_ID).
RESOLUTION_CHAT_ID="${HERMES_CHAT_ID:-$CAMPAIGN_CHAT_ID}"
case "$RESOLUTION_CHAT_ID" in *[!A-Za-z0-9_-]*|"") echo "REFUSED: resolution chat id outside [A-Za-z0-9_-]+"; exit 3;; esac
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

# --- dispatch table: command -> send text --------------------------------------
# lig t1 deferred-install protocol: `set --after-idle [BUDGET_SECS] <instr> [interval]`
# arms the detached scheduler (params + intent, NO send); `set --idle-gated <instr>
# [interval]` refuses exit 3 while busy (S1 lease + S2 cross-check) and sends only on
# confirmed idle; bare `set` keeps its legacy immediate-send contract (exit codes
# unchanged for existing callers). Exit codes: 0 ok/ALREADY/ARMED, 1 no-confirmation,
# 2 environment, 3 refused.
INTERVAL=""; INSTR=""; SET_MODE="legacy"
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
    SECS=$(INTERVAL="$INTERVAL" python3 -c '
import os, re
tok = os.environ["INTERVAL"].strip()
m = re.fullmatch(r"(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?", tok)
h, mnt, s = (int(g) if g else 0 for g in m.groups()) if m and any(m.groups()) else (None, None, None)
if h is None:
    u = {"s": 1, "m": 60, "h": 3600}.get(tok[-1:].lower())
    try: secs = int(float(tok[:-1]) * u) if u and float(tok[:-1]) > 0 else None
    except (ValueError, TypeError): secs = None
else: secs = h * 3600 + mnt * 60 + s
print(secs if secs else "BAD")') || SECS="BAD"
    [ "$SECS" != "BAD" ] || { echo "REFUSED: unusable interval '$INTERVAL'"; exit 3; }
    [ "$SECS" -ge "$MIN_INTERVAL_SECS" ] || { echo "REFUSED: interval ${SECS}s below loops.min_interval_seconds ($MIN_INTERVAL_SECS); set would silently raise it (loops.py:455) and interval==requested verification would be impossible"; exit 3; }
    TEXT="/loop $INTERVAL Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop) --later --forever";;
  status) TEXT="/loop status";; pause) TEXT="/loop pause";; resume) TEXT="/loop resume";; stop) TEXT="/loop stop";;
  *) echo "REFUSED: command '$CMD' not whitelisted (set|status|pause|resume|stop)"; exit 3;;
esac
[ "$CMD" != "set" ] || case "$SET_MODE" in legacy|after-idle|idle-gated) ;; *) echo "REFUSED: unusable set mode '$SET_MODE'"; exit 3;; esac
WIRE_PROMPT="Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"  # EXACT key for check_loop_row (a substring once let a prefix misclassify)
# r6 R6-4: PRE-SEND durable validation — a PRESENT row unparseable or status not active|paused refuses exit 2 BEFORE any node invocation. "cleared" is wire-WRITTEN on BOTH rows (loops.py:274-279 stop => audit-preserving; has_loop() = active|paused at :384 — absent-equivalent, same as row_state's mapping).
for PREF in loop heartbeat; do
  PRAW=$(meta_value "$PREF:$SESSION_ID") || exit 2
  [ -n "$PRAW" ] || continue
  PST=$(json_field "$PRAW" status) || { echo "FATAL: malformed durable row for $PREF:$SESSION_ID (json unparsable)" >&2; exit 2; }
  case "$PST" in active|paused|cleared) ;; *) echo "FATAL: malformed durable row for $PREF:$SESSION_ID (status not active|paused)" >&2; exit 2;; esac
done

# --- set step 0: durable pre-check BEFORE any send ------------------------------
if [ "$CMD" = "set" ]; then  # FOREIGN live loop is never silently replaced (loops.py set() replaces per-session -> send withheld)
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
    echo "REFUSED: foreign loop:<$SESSION_ID> timer is $LOOP_ST (prompt/interval differ) — left in place"; exit 3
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
echo "== send to campaign chat $CAMPAIGN_CHAT_ID (runtime $ORCA_RUNTIME_ID, profile $ORCA_USER_DATA_PATH): $TEXT"
# freshness baselines MUST be captured BEFORE the send (a later baseline could already contain the reply); stop already took its own above
case "$CMD" in set|status|pause|resume) B_TAIL=$(read_tail);; esac
# bounded send (SEND_TIMEOUT_SECS, default 60s); node stdio DETACHED: an orphaned child inheriting stdout/stderr would hold the caller's capture pipe open forever — judged by EXIT STATUS only. r6 R6-2 TWO-STAGE watchdog: SIGTERM at budget, SIGKILL after SEND_KILL_GRACE_SECS — a TERM-immune child must never wedge `wait`; the FATAL timeout verdict ALWAYS lands. r7 M2/r8 L206: knobs validated BEFORE the send, PURE-BASH on the RAW string (NO awk -v: BSD awk processes escapes, '5\60' validates as "50" while sleep sees the raw and dies -> watchdog disarmed) — a value sleep rejects would abort the watchdog subshell (set -e) BEFORE kill -TERM/KILL: silently DISARMS the timeout.
SEND_TIMEOUT_SECS="${SEND_TIMEOUT_SECS:-60}"; SEND_KILL_GRACE_SECS="${SEND_KILL_GRACE_SECS:-2}"
for KNOB in SEND_TIMEOUT_SECS SEND_KILL_GRACE_SECS; do
  V="${!KNOB}"; BAD=0
  case "$V" in ""|*[!0-9.]*|*.*.*|.*|*.) BAD=1;; esac                          # empty/backslash/sign/suffix/>1 dot/dangling dot
  case "$V" in *[1-9]*) ;; *) BAD=1;; esac                                     # zero (0 never disables the timeout)
  [ "$BAD" = 0 ] || { echo "FATAL: $KNOB must be a bare positive decimal, got '$V'" >&2; exit 2; }
done
SEND_T0=$(python3 -c 'import time;print(time.time())')  # structural-rule (b): the opener must be timestamped AFTER THIS SEND, not process start (A5/OCR fix 1)
CAMPAIGN_CHAT_ID="$CAMPAIGN_CHAT_ID" ORCA_ASAR_DIR="$ORCA_ASAR_DIR" ORCA_USER_DATA_PATH="$ORCA_USER_DATA_PATH" \
  42>&- "$NODE" "$CHAT_SEND_JS" "$CAMPAIGN_CHAT_ID" "$TEXT" </dev/null >/dev/null 2>&1 &
SEND_PID=$!
( exec 42>&-; sleep "$SEND_TIMEOUT_SECS"; kill -TERM "$SEND_PID" 2>/dev/null; sleep "$SEND_KILL_GRACE_SECS"; kill -KILL "$SEND_PID" 2>/dev/null ) </dev/null >/dev/null 2>&1 &
WATCHDOG_PID=$!
set +e
wait "$SEND_PID" 2>/dev/null; SEND_RC=$?
kill "$WATCHDOG_PID" 2>/dev/null || true; wait "$WATCHDOG_PID" 2>/dev/null || true
set -e
if [ "$SEND_RC" -ne 0 ]; then  # verdict AFTER the bounded wait (r6 R6-2: the timeout must be OBSERVED, never raced)
  case "$SEND_RC" in 143|137) echo "FATAL: send exceeded ${SEND_TIMEOUT_SECS}s (SEND_TIMEOUT_SECS) — node killed, exchange NOT counted";;
    *) echo "FATAL: send failed (exit $SEND_RC) — exchange NOT counted";; esac; exit 1
fi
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
    echo "FATAL: set not confirmed within budget ($POLL_N x ${POLL_SECS}s): no fresh native «↻ Loop set» + durable all-fields match — installation NOT counted"; echo "VERDICT: no-confirmation"; exit 1;;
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
    WANT=$([ "$CMD" = "pause" ] && echo paused || echo active); MARK=$([ "$CMD" = "pause" ] && echo '⏸ Loop paused' || echo '▶ Loop resumed')
    confirm "$MARK" : && { echo "$CMD ok: durable $TIEBREAK_PREFIX:<$SESSION_ID> status=$WANT"; exit 0; }  # r6 R6-3: inline tiebreak re-checked EVERY round (a $(row_state …) helper dies only its subshell); abort exit 2 on the FIRST failed read
    echo "FATAL: $CMD not confirmed within budget ($POLL_N x ${POLL_SECS}s): no fresh native [$MARK] + durable $TIEBREAK_PREFIX:<$SESSION_ID> status=$WANT"; exit 1;;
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
    echo "FATAL: stop not confirmed within budget ($POLL_N x ${POLL_SECS}s): no fresh native [✓ Loop stopped.|No active loop.] + durable loop:<$SESSION_ID> absent"; exit 1;;
esac
