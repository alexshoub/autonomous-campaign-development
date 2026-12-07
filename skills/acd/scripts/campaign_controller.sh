#!/bin/bash
# campaign_controller.sh — the ONLY wakeup-timer sender for a campaign chat-kind session.
# Speaks the LIVE /loop surface exclusively: /heartbeat and /hb are RETIRED on Hermes
# 0.23.6 (commands.py:382-410) and are never sent by this controller.
# Per-campaign pins live in <served-dir>/campaign-chat.env (written at campaign setup):
#   CAMPAIGN_CHAT_ID, ORCA_ASAR_DIR, CHAT_SEND_JS, ORCA_USER_DATA_PATH,
#   ORCA_CLI_PATH, ORCA_RUNTIME_ID, HERMES_STATE_DB
# ONE verified profile is used for EVERYTHING: agent show, send and read all run with
# ORCA_USER_DATA_PATH; the runtime file is $ORCA_USER_DATA_PATH/orca-runtime.json.
# Verifications before ANY send (inherited from the heartbeat controller):
#   - target session == CAMPAIGN_CHAT_ID (refused otherwise; chat-send-campaign.js
#     double-checks it in the Node env)
#   - Orca runtime binding: the pinned profile's orca-runtime.json runtimeId == pinned
#     ORCA_RUNTIME_ID and its pid is alive; `orca agent show <chat> --json`
#     _meta.runtimeId == pinned — the chat must not have moved instances.
# New environment checks:
#   - sqlite3 CLI available (exit 2 otherwise)
#   - HERMES_STATE_DB pinned, exists and is an openable sqlite DB (exit 2 otherwise);
#     ALL durable reads open it READ-ONLY (`file:...?mode=ro`).
# Usage: campaign_controller.sh <served-dir> set|status|pause|resume|stop [args]
#   set <instruction-path> [interval]  interval default 30m (production); tests may pass
#                                      an explicit shorter interval (e.g. 1m)
#   status | pause | resume | stop     -> the literal /loop <cmd>
# Return contract (exit codes):
#   0 ok (set/status/pause/resume confirmed; stop confirmed or ALREADY)
#   3 REFUSED — pin violation, foreign timer, interval below minimum, unusable env pin
#   1 NO CONFIRMATION — the action's confirmation did not land within the poll budget
#   2 ENVIRONMENT — sqlite3/node missing, pins unusable
# set runs as ONE tracked process: pre-checks -> baseline tail -> send -> poll
# (native candidate + MANDATORY durable all-field verify) until confirmation or budget.
# The durable check compares the interval NUMERICALLY (loop rows serialize float
# "1800.0", legacy heartbeat rows int "1800") and requires status=active.
# status prints NATIVE verbatim plus "ROWS: loop=<active|absent> legacy=<active|absent>"
# derived ONLY from durable DB facts (render discrimination is impossible: with
# --forever a loop renders exactly like a legacy row, loops.py:422 vs 695).
# pause/resume need fresh native reply + durable tiebreak on the touched row
# (loop:<sid> when present, else heartbeat:<sid>): paused / active respectively.
# stop: the native tail ("✓ Loop stopped." / "No active loop.") is only the
# CANDIDATE signal; stop_check (durable row_state loop == absent) is the MANDATORY
# tiebreak: stopped+absent = STOP ok, No-active+absent = ALREADY (exit 0), else 1.
set -euo pipefail
SERVED="${1:?usage: campaign_controller.sh <served-dir> set|status|pause|resume|stop [args]}"
. "$SERVED/campaign-chat.env"

CMD="${2:?usage: campaign_controller.sh <served-dir> set|status|pause|resume|stop [args]}"
POLL_N="${SET_CONFIRM_POLL_N:-12}"
POLL_SECS="${SET_CONFIRM_POLL_SECS:-5}"
MIN_INTERVAL_SECS="${LOOPS_MIN_INTERVAL_SECONDS:-30}"

# --- environment pins (exit 2) ------------------------------------------------
command -v sqlite3 >/dev/null 2>&1 || { echo "FATAL: sqlite3 CLI not found"; exit 2; }
[ -n "${HERMES_STATE_DB:-}" ] && [ -f "$HERMES_STATE_DB" ] \
  || { echo "FATAL: HERMES_STATE_DB not pinned or missing"; exit 2; }
sqlite3 "file:${HERMES_STATE_DB}?mode=ro" "SELECT count(*) FROM sqlite_master;" >/dev/null 2>&1 \
  || { echo "FATAL: HERMES_STATE_DB is not an openable sqlite database"; exit 2; }

# --- chat-id + runtime binding verification (every invocation, ONE profile) ---
LIVE_RT="$ORCA_USER_DATA_PATH/orca-runtime.json"
# path rides argv (sys.argv[1]), never interpolated into python source — the
# profile dir may contain spaces or shell metacharacters (same pattern as
# orca_runtime_resolver.sh)
LRID=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["runtimeId"])' "$LIVE_RT")
LRPID=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["pid"])' "$LIVE_RT")
kill -0 "$LRPID" 2>/dev/null || { echo "REFUSED: pinned-profile runtime pid $LRPID is dead"; exit 3; }
[ "$LRID" = "$ORCA_RUNTIME_ID" ] || { echo "REFUSED: pinned runtime $ORCA_RUNTIME_ID != live $LRID"; exit 3; }
SHOW=$(ORCA_USER_DATA_PATH="$ORCA_USER_DATA_PATH" "$ORCA_CLI_PATH" agent show "$CAMPAIGN_CHAT_ID" --json 2>/dev/null | python3 -c '
import sys, json
d = json.load(sys.stdin)
meta = d.get("_meta") or d.get("result", {}).get("_meta") or {}
print(meta.get("runtimeId", ""))
') || SHOW=""
[ "$SHOW" = "$ORCA_RUNTIME_ID" ] \
  || { echo "REFUSED: chat $CAMPAIGN_CHAT_ID runtimeId ($SHOW) != pinned $ORCA_RUNTIME_ID"; exit 3; }

# --- durable helpers (READ-ONLY state db) -------------------------------------
# Sessions resolve by BOUND lookup (sqlite3 .param on stdin; on macOS sqlite3 the
# dot-commands must ride the input stream, not -cmd before the ro URI). The
# charset guard below runs first; a value that could break the quoted dot-command
# can never reach it, and a failed .param runs no statement at all.
# RESOLUTION_PIN: the durable lookups key on sessions.chat_id. On gateway-routed
# chats that is CAMPAIGN_CHAT_ID itself. On ACP-bridged chats (headless serve
# instance) the gateway session registers its OWN local-… chat_id; an optional
# HERMES_CHAT_ID pin (same campaign-chat.env) names it. Default stays the frozen
# contract: HERMES_CHAT_ID unset ⇒ resolve by CAMPAIGN_CHAT_ID.
RESOLUTION_CHAT_ID="${HERMES_CHAT_ID:-$CAMPAIGN_CHAT_ID}"
case "$RESOLUTION_CHAT_ID" in
  *[!A-Za-z0-9_-]*|"") echo "REFUSED: resolution chat id outside [A-Za-z0-9_-]+"; exit 3;;
esac
resolve_session_id() {
  printf ".param init\n.param set :chat '%s'\nSELECT id FROM sessions WHERE chat_id = :chat ORDER BY started_at DESC LIMIT 1;\n" \
    "$RESOLUTION_CHAT_ID" \
    | sqlite3 "file:${HERMES_STATE_DB}?mode=ro" 2>/dev/null | tail -n 1
}
SESSION_ID=$(resolve_session_id) || SESSION_ID=""
# The resolved id keys every durable WHERE (meta_value interpolates it); a
# DB-supplied id outside [A-Za-z0-9_-]+ is second-order injection — refuse.
case "$SESSION_ID" in
  *[!A-Za-z0-9_-]*) echo "REFUSED: resolved session id outside [A-Za-z0-9_-]+"; exit 3;;
esac

# name the id ACTUALLY searched (the resolution id, not the campaign pin)
[ -n "$SESSION_ID" ] || { echo "REFUSED: no session row resolves chat_id $RESOLUTION_CHAT_ID"; exit 3; }

meta_value() {  # meta_value <key> -> raw value or ""
  sqlite3 "file:${HERMES_STATE_DB}?mode=ro" \
    "SELECT value FROM state_meta WHERE key = '$1';" 2>/dev/null || true
}

json_field() {  # json_field <json> <field> -> extracted field or ""
  printf '%s' "$1" | python3 -c '
import sys, json
try:
    d = json.loads(sys.stdin.read())
except Exception:
    print(""); raise SystemExit
v = d.get(sys.argv[1])
print("" if v is None else v)
' "$2" 2>/dev/null || true
}

# row_state <prefix> -> "active" | "paused" | "absent" (any other status -> absent)
row_state() {
  local raw st
  raw=$(meta_value "$1:$SESSION_ID")
  [ -n "$raw" ] || { echo "absent"; return; }
  st=$(json_field "$raw" status)
  case "$st" in
    active|paused) echo "$st";;
    *) echo "absent";;
  esac
}

# numeric_eq <a> <b> -> 0 when equal as numbers (float "1800.0" vs int "1800")
numeric_eq() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a+0 == b+0) }'; }

# check_loop_row <prompt-substr> <interval> <status> -> 0 iff the loop:<sid> row
# carries ALL fields: session (key), prompt substring, numeric interval, status.
check_loop_row() {
  local raw prompt interval st
  raw=$(meta_value "loop:$SESSION_ID")
  [ -n "$raw" ] || return 1
  prompt=$(json_field "$raw" prompt)
  interval=$(json_field "$raw" interval_seconds)
  st=$(json_field "$raw" status)
  [ -n "$prompt" ] && [ -n "$interval" ] && [ -n "$st" ] || return 1
  case "$prompt" in *"$1"*) ;; *) return 1;; esac
  numeric_eq "$interval" "$2" || return 1
  [ "$st" = "$3" ]
}

# --- orca read helper ----------------------------------------------------------
read_tail() {  # last entry text of the pinned chat ("" on failure)
  ORCA_USER_DATA_PATH="$ORCA_USER_DATA_PATH" "$ORCA_CLI_PATH" agent read "$CAMPAIGN_CHAT_ID" --json 2>/dev/null \
    | python3 -c 'import sys,json;d=json.load(sys.stdin);e=d.get("result",d).get("entries",[]);print(e[-1].get("text","") if e else "")' \
    || true
}

# --- dispatch table: command -> send text --------------------------------------
INTERVAL=""
INSTR=""
case "$CMD" in
  set)
    INSTR="${3:?usage: … set <instruction-path> [interval]}"
    [ -f "$INSTR" ] || { echo "REFUSED: instruction file missing: $INSTR"; exit 3; }
    INTERVAL="${4:-30m}"
    SECS=$(INTERVAL="$INTERVAL" python3 -c '
import os, re
tok = os.environ["INTERVAL"].strip()
m = re.fullmatch(r"(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?", tok)
h, mnt, s = (int(g) if g else 0 for g in m.groups()) if m and any(m.groups()) else (None, None, None)
if h is None:
    u = {"s": 1, "m": 60, "h": 3600}.get(tok[-1:].lower())
    try:
        v = float(tok[:-1]) if u else None
    except ValueError:
        v = None
    secs = int(v * u) if v and v > 0 and u else None
else:
    secs = h * 3600 + mnt * 60 + s
print(secs if secs else "BAD")
') || SECS="BAD"
    [ "$SECS" != "BAD" ] || { echo "REFUSED: unusable interval '$INTERVAL'"; exit 3; }
    [ "$SECS" -ge "$MIN_INTERVAL_SECS" ] \
      || { echo "REFUSED: interval ${SECS}s below loops.min_interval_seconds ($MIN_INTERVAL_SECS); set would silently raise it (loops.py:455) and interval==requested verification would be impossible"; exit 3; }
    TEXT="/loop $INTERVAL Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop) --later --forever";;
  status) TEXT="/loop status";;
  pause) TEXT="/loop pause";;
  resume) TEXT="/loop resume";;
  stop) TEXT="/loop stop";;
  *) echo "REFUSED: command '$CMD' not whitelisted (set|status|pause|resume|stop)"; exit 3;;
esac

# --- set step 0: durable pre-check BEFORE any send ------------------------------
if [ "$CMD" = "set" ]; then
  if check_loop_row "$INSTR" "$SECS" active; then
    echo "ALREADY: own suitable loop:<$SESSION_ID> timer exists (prompt/interval/active match) — reuse, no send"
    exit 0
  fi
  # A FOREIGN live loop (active/paused with DIFFERENT prompt or interval) is never
  # silently replaced: loops.py set() replaces per-session, so the send is withheld.
  # A PAUSED OWN timer (prompt+interval match, status paused) is neither: setting
  # replaces it with a fresh active row whose fields must re-verify == requested.
  LOOP_ST=$(row_state loop)
  if [ "$LOOP_ST" != "absent" ] && ! check_loop_row "$INSTR" "$SECS" paused; then
    echo "REFUSED: foreign loop:<$SESSION_ID> timer is $LOOP_ST (prompt/interval differ) — left in place"
    exit 3
  fi
  echo "== set baseline (pre-send durable: loop $LOOP_ST)"
fi

# --- one send, then one tracked confirmation process ---------------------------
# PATH node wins (honors a pinned/aliased node, e.g. an isolated test env); the
# ~/.hermes/tools install dir is the fallback when PATH has no node at all.
NODE="$(command -v node 2>/dev/null || true)"
[ -n "$NODE" ] || NODE="$(ls -d "$HOME/.hermes/tools/node-"*/bin/node 2>/dev/null | sort | tail -1)"
[ -n "$NODE" ] || { echo "FATAL: node not found"; exit 2; }
[ -n "${CHAT_SEND_JS:-}" ] && [ -f "$CHAT_SEND_JS" ] \
  || { echo "FATAL: CHAT_SEND_JS not pinned or missing"; exit 2; }

echo "== send to campaign chat $CAMPAIGN_CHAT_ID (runtime $ORCA_RUNTIME_ID, profile $ORCA_USER_DATA_PATH): $TEXT"
# freshness baselines MUST be captured BEFORE the send: the native reply can land
# within seconds, and a later baseline would already contain it
case "$CMD" in
  set|status|pause|resume|stop) B_TAIL=$(read_tail);;
esac
# stop: durable PRE-SEND fact for the ALREADY branch (no loop row = nothing to stop)
PRE_LOOP=""
[ "$CMD" = "stop" ] && PRE_LOOP=$(row_state loop)
CAMPAIGN_CHAT_ID="$CAMPAIGN_CHAT_ID" \
ORCA_ASAR_DIR="$ORCA_ASAR_DIR" \
ORCA_USER_DATA_PATH="$ORCA_USER_DATA_PATH" \
  "$NODE" "$CHAT_SEND_JS" "$CAMPAIGN_CHAT_ID" "$TEXT"

# --- confirmation poll: ONE tracked process per command ------------------------
# The durable checker is ONE OF THIS SCRIPT'S OWN FUNCTIONS, picked by name from
# a fixed set (never caller data): run_durable invokes it inside a subshell.
run_durable() {  # run_durable <fn-name> [fn-args...] -> checker's exit status
  local fn="$1"; shift
  ( "$fn" "$@" )
}

confirm() {  # confirm <marker-regex> <fn-name> [fn-args...] -> 0 durable ok, 1 not
  local marker="$1" fn="$2"; shift 2
  local i native="" durable=0
  for i in $(seq 1 "$POLL_N"); do
    sleep "$POLL_SECS"
    if [ -z "$native" ]; then
      TAIL=$(read_tail)
      if [ -n "$TAIL" ] && [ "$TAIL" != "$B_TAIL" ] && printf '%s' "$TAIL" | grep -qE "$marker"; then
        native="$TAIL"
      fi
    fi
    if run_durable "$fn" "$@"; then
      durable=1
      break
    fi
  done
  [ -n "$native" ] && echo "NATIVE: $native"
  return "$([ "$durable" = 1 ] && echo 0 || echo 1)"
}

# durable tiebreak target: the loop row when present, else the legacy row
TIEBREAK_PREFIX=$( { [ "$(row_state loop)" != "absent" ] && echo loop; } || { [ "$(row_state heartbeat)" != "absent" ] && echo heartbeat; } || echo loop )

case "$CMD" in
  set)
    confirm '↻ Loop set' check_loop_row "$INSTR" "$SECS" active \
      && { echo "SET ok: durable loop:<$SESSION_ID> verified (prompt substring, interval $SECS numeric, active)"; exit 0; }
    echo "FATAL: set not confirmed within budget ($POLL_N x ${POLL_SECS}s): no fresh native «↻ Loop set» + durable loop:<$SESSION_ID> all-fields match — installation NOT counted"
    exit 1;;
  status)
    NATIVE_OUT=$(read_tail)
    LOOP_S=$(row_state loop); LEGACY_S=$(row_state heartbeat)
    echo "NATIVE: $NATIVE_OUT"
    echo "ROWS: loop=$([ "$LOOP_S" != "absent" ] && echo "$LOOP_S" || echo absent) legacy=$([ "$LEGACY_S" != "absent" ] && echo "$LEGACY_S" || echo absent)"
    exit 0;;
  pause|resume)
    WANT=$([ "$CMD" = "pause" ] && echo paused || echo active)
    MARK=$([ "$CMD" = "pause" ] && echo '⏸ Loop paused' || echo '▶ Loop resumed')
    tiebreak() { [ "$(row_state "$TIEBREAK_PREFIX")" = "$WANT" ]; }
    confirm "$MARK" tiebreak \
      && { echo "$CMD ok: durable $TIEBREAK_PREFIX:<$SESSION_ID> status=$WANT"; exit 0; }
    echo "FATAL: $CMD not confirmed within budget ($POLL_N x ${POLL_SECS}s): no fresh native [$MARK] + durable $TIEBREAK_PREFIX:<$SESSION_ID> status=$WANT"
    exit 1;;
  stop)
    stop_check() { [ "$(row_state loop)" = "absent" ]; }   # durable confirm: loop row GONE
    # errexit-safe poll (HIGH-2): candidate tests ride inside `if` so a non-matching tail cannot abort
    for i in $(seq 1 "$POLL_N"); do
      sleep "$POLL_SECS"; LAST=$(read_tail)
      if [ -n "$LAST" ] && [ "$LAST" != "${B_TAIL:-}" ] && printf '%s' "$LAST" | grep -qE '✓ Loop stopped\.|No active loop\.'; then break; fi
    done
    # ALREADY keys on durable PRE-SEND fact (PRE_LOOP); a PRESENT row demands BOTH fresh native AND durable absence.
    if [ "$PRE_LOOP" = "absent" ]; then echo "ALREADY: no active loop — nothing to stop"; echo "NATIVE: $LAST"; exit 0; fi
    if [ "$LAST" != "${B_TAIL:-}" ] && printf '%s' "$LAST" | grep -qE '✓ Loop stopped\.|No active loop\.' && stop_check; then
      case "$LAST" in *'No active loop.'*) echo "ALREADY: fresh No-active + durable absent";; *) echo "STOP ok";; esac
      echo "NATIVE: $LAST"; exit 0
    fi
    echo "FATAL: stop not confirmed within budget ($POLL_N x ${POLL_SECS}s): no fresh native [✓ Loop stopped.|No active loop.] + durable loop:<$SESSION_ID> absent"
    exit 1;;
esac
