#!/usr/bin/env bash
# test_campaign_controller.sh — bash contract tests for skills/acd/scripts/campaign_controller.sh
# Per aclm t1 AC-2: fixture sqlite state.db (sessions + state_meta with loop:/heartbeat:
# rows), FAKE `orca` CLI on PATH (scripted responses), fake node. NO vacuous asserts.
# Tests write ONLY under a mktemp fixture root (never CWD); everything is cleaned up.
#
# Usage: bash skills/acd/scripts/test_campaign_controller.sh
# Output: "PASS <name>" / "FAIL <name>: <detail>" lines + summary; exit nonzero on any FAIL.
# NOTE: in-place env edits below use macOS/BSD sed (`sed -i ''`); GNU sed needs `sed -i`.
# The controller and resolver run under THIS bash (>=4 for patsub/[[..]] semantics);
# on macOS install a newer bash and invoke the suite with it explicitly.
[ "${BASH_VERSINFO[0]:-0}" -ge 4 ] || { echo "FATAL: bash >= 4 required (macOS /bin/bash is 3.2)"; exit 2; }
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
CC="$HERE/campaign_controller.sh"
[ -f "$CC" ] || { echo "FATAL: controller not found at $CC"; exit 2; }

PASS=0; FAIL=0
ROOT="$(mktemp -d /tmp/aclm-t1-test.XXXXXX)"
BIN="$ROOT/bin"; mkdir -p "$BIN"

# live pid for every fixture's orca-runtime.json (the controller kill -0 checks it).
# stdout/stdin detached: a background job holding the suite's stdout would stall pipes.
# STUB_OWNER_PID: a NON-Orca process owned by the suite (the M-F recycled-pid case).
SLEEP_PID=""
STUB_OWNER_PID=""
ensure_live_pid() {
  if [ -z "$SLEEP_PID" ] || ! kill -0 "$SLEEP_PID" 2>/dev/null; then
    sleep 3600 </dev/null >/dev/null 2>&1 & SLEEP_PID=$!
  fi
  if [ -z "$STUB_OWNER_PID" ] || ! kill -0 "$STUB_OWNER_PID" 2>/dev/null; then
    sleep 3600 </dev/null >/dev/null 2>&1 & STUB_OWNER_PID=$!
  fi
}
cleanup() {
  [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null
  [ -n "$STUB_OWNER_PID" ] && kill "$STUB_OWNER_PID" 2>/dev/null
  rm -rf "$ROOT"
}
trap cleanup EXIT

# --- fake orca CLI ---------------------------------------------------------------
# Behavior knobs (env, prefixed on run_cc calls; the controller process passes its whole
# env down to the fake CLI, so all knobs ride through):
#   FK_SHOW_RUNTIME  _meta.runtimeId for `agent show` (default rid-test)
#   FK_READ_TEXT     chat tail for `agent read` (default "baseline tail").
#                    ONE-SHOT: the FIRST read (the controller's baseline) answers with the
#                    plain default (or FK_FIRST_TEXT when set — emulates a stale stop
#                    marker already sitting in the tail BEFORE the send); from the second
#                    read on FK_READ_TEXT answers — emulating a fresh native reply
#                    landing after the send.
#   FK_MUTATE_DB "<key>|<field>|<value>" + FK_DB <db>:
#                    on each read, upsert that state_meta field (the gateway's durable
#                    write after the send). status flips the field in place; any other
#                    field inserts a COMPLETE loop row first (loops.py LoopState shape).
#   FK_DEL_LOOP_AFTER <n> + FK_DB <db>:
#                    from the n-th `agent read` on (counter file in the profile dir),
#                    DELETE the loop:local-abc row — emulates the gateway's durable
#                    delete AFTER the send, landing on a chosen poll (1 baseline read
#                    included in the count; 2 = first poll, 3 = second poll).
#   FK_FLIP_BACK_AT <n>: from the n-th read on, FK_READ_TEXT is IGNORED and the tail
#                    answers with the plain default ("baseline tail") — emulates a tail
#                    REGRESSING after the native reply landed (stop-latch regression).
#   FK_POLL_LOG      when set: append one line per controller read to that file
#                    (poll-budget regression: counts how many polls actually ran).
FAKE_ORCA="$BIN/orca"
cat > "$FAKE_ORCA" <<'FAKE'
#!/bin/bash
# profile dir = dirname of the pinned ORCA_USER_DATA_PATH's runtime file parent:
# the controller passes its whole env down, so ORCA_USER_DATA_PATH is authoritative.
FK_PDIR="${ORCA_USER_DATA_PATH%/*}"
case "$*" in
  *"agent show"*)
    printf '{"result": {"_meta": {"runtimeId": "%s"}}}\n' "${FK_SHOW_RUNTIME:-rid-test}";;
  *"agent read"*)
    printf '%s\n' "read" >> "${FK_POLL_LOG:-/dev/null}"
    # FK_DEL_LOOP_AFTER emulates the gateway's durable delete AFTER the send: fires
    # from the n-th read on (1 = the controller's baseline read still sees the row).
    READ_N=$(($(cat "$FK_PDIR/.readn" 2>/dev/null || echo 0) + 1))
    printf '%s' "$READ_N" > "$FK_PDIR/.readn"
    if [ -n "${FK_DEL_LOOP_AFTER:-}" ] && [ -n "${FK_DB:-}" ] && [ "$READ_N" -ge "$FK_DEL_LOOP_AFTER" ]; then
      sqlite3 "$FK_DB" "DELETE FROM state_meta WHERE key = 'loop:local-abc';" 2>/dev/null
    fi
    # FK_DROP_TABLE_AFTER <n>: on the n-th read, DROP state_meta AFTER answering — emulates
    # the table vanishing BETWEEN durable reads so the NEXT read fails mid-poll (R1).
    if [ -n "${FK_DROP_TABLE_AFTER:-}" ] && [ -n "${FK_DB:-}" ] && [ "$READ_N" -ge "$FK_DROP_TABLE_AFTER" ]; then
      sqlite3 "$FK_DB" "DROP TABLE IF EXISTS state_meta;" 2>/dev/null
    fi
    if [ -n "${FK_MUTATE_DB:-}" ] && [ -n "${FK_DB:-}" ]; then
      KEY="${FK_MUTATE_DB%%|*}"; REST="${FK_MUTATE_DB#*|}"
      FIELD="${REST%%|*}"; VAL="${REST#*|}"
      if [ "$FIELD" = "status" ]; then
        printf -v SQL "UPDATE state_meta SET value = json_set(value, '\$.%s', json_quote('%s')) WHERE key = '%s';" "$FIELD" "$VAL" "$KEY"
      else
        printf -v SQL "INSERT INTO state_meta VALUES('%s', json('{\"prompt\": \"\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 60.0}')) ON CONFLICT(key) DO UPDATE SET value = json_set(value, '\$.%s', json_quote('%s'));" "$KEY" "$FIELD" "$VAL"
      fi
      sqlite3 "$FK_DB" "$SQL" 2>/dev/null
    fi
    if [ -n "${FK_READ_TEXT:-}" ] && [ ! -f "$FK_PDIR/.oneshot" ]; then
      : > "$FK_PDIR/.oneshot"
      printf '{"result": {"entries": [{"text": "%s"}]}}\n' "${FK_FIRST_TEXT:-baseline tail}"
    elif [ -n "${FK_FLIP_BACK_AT:-}" ] && [ "$READ_N" -ge "$FK_FLIP_BACK_AT" ]; then
      printf '{"result": {"entries": [{"text": "baseline tail"}]}}\n'
    else
      printf '{"result": {"entries": [{"text": "%s"}]}}\n' "${FK_READ_TEXT:-baseline tail}"
    fi;;
  *) printf '{"result": {}}';;
esac
FAKE
chmod +x "$FAKE_ORCA"

# --- fake node (chat-send-campaign.js stand-in) ----------------------------------
FAKE_NODE="$BIN/node"
cat > "$FAKE_NODE" <<'FAKE'
#!/bin/bash
# invoked as: node <CHAT_SEND_JS> <CHAT> <TEXT>. Records the send into $FK_NODE_LOG;
# emulates the chat-send-campaign.js guard (target != CAMPAIGN_CHAT_ID -> REFUSED exit 3).
SCRIPT="$1"; CHAT="$2"; TEXT="${3:-}"
printf '%s\t%s\n' "$CHAT" "$TEXT" >> "${FK_NODE_LOG:-/dev/null}"
[ "$CHAT" = "$CAMPAIGN_CHAT_ID" ] || { echo "REFUSED: target $CHAT != pinned $CAMPAIGN_CHAT_ID" >&2; exit 3; }
echo "SENT ok: (fake)"
FAKE
chmod +x "$FAKE_NODE"

# M-E hang stub: a "node" that execs the script it is given (like real node runs
# chat-send-campaign.js), so the hang payload is a child bash script that sleeps.
HANG_NODE="$BIN/hang-node"
cat > "$HANG_NODE" <<'FAKE'
#!/bin/bash
sleep 300
FAKE
chmod +x "$HANG_NODE"
cat > "$BIN/hang-exec-node" <<'FAKE'
#!/bin/bash
exec "$1" "${@:2}"
FAKE
chmod +x "$BIN/hang-exec-node"
# r6 R6-2 stub: a "node" that IGNORES SIGTERM (and INT) and sleeps — only SIGKILL
# ends it; exercises the watchdog's second stage.
cat > "$BIN/term-ignore-node" <<'FAKE'
#!/bin/bash
trap '' TERM INT
sleep 30
FAKE
chmod +x "$BIN/term-ignore-node"

REAL_NODE="$(command -v node 2>/dev/null || true)"
export PATH="$BIN:$PATH"

OUT=""; RC=""; FXSTATE=""; S=""; FKSTATE_SNAPSHOT=""

run_cc() {  # run_cc <served> <args...> -> sets globals RC (exit code) and OUT (output).
  # Env assignments prefixed on the run_cc CALL (FK_* knobs, PATH, SEND_TIMEOUT_SECS,
  # SET_CONFIRM_*) must reach the controller subprocess. bash keeps function-call
  # prefixed assignments alive AFTER the call, so EVERY knob var is forwarded on
  # EVERY call (empty = unset-equivalent: the controller's ${VAR:-default} and the
  # fake CLI's -n guards treat "" exactly like unset — no state leaks between tests).
  local served="$1"; shift
  OUT=$(eval "SET_CONFIRM_POLL_N=\"\${SET_CONFIRM_POLL_N:-}\" SET_CONFIRM_POLL_SECS=\"\${SET_CONFIRM_POLL_SECS:-}\" \
    SEND_TIMEOUT_SECS=\"\${SEND_TIMEOUT_SECS:-}\" FK_READ_TEXT=\"\${FK_READ_TEXT:-}\" FK_FIRST_TEXT=\"\${FK_FIRST_TEXT:-}\" \
    FK_NODE_LOG=\"\${FK_NODE_LOG:-}\" FK_POLL_LOG=\"\${FK_POLL_LOG:-}\" FK_DB=\"\${FK_DB:-}\" FK_MUTATE_DB=\"\${FK_MUTATE_DB:-}\" \
    FK_DEL_LOOP_AFTER=\"\${FK_DEL_LOOP_AFTER:-}\" FK_SHOW_RUNTIME=\"\${FK_SHOW_RUNTIME:-}\" FK_FLIP_BACK_AT=\"\${FK_FLIP_BACK_AT:-}\" PATH=\"\$PATH\" \
    \"\$CC\" \"\$served\" $* " 2>&1)
  RC=$?
}

# fixture builder: new_fixture [loop_json] [heartbeat_json]
# -> sets S (served dir) and FXSTATE (state.db path) as globals (plain call, no $()).
# session id is always local-abc for chat_id test-chat; both tables always exist.
new_fixture() {
  local FXDIR loop_row="${1:-}" hb_row="${2:-}"
  ensure_live_pid
  FXDIR=$(mktemp -d "$ROOT/fx.XXXXXX"); mkdir -p "$FXDIR/served" "$FXDIR/profile"
  printf '{"runtimeId": "rid-test", "pid": "%d"}' "$SLEEP_PID" > "$FXDIR/profile/orca-runtime.json"
  sqlite3 "$FXDIR/state.db" "CREATE TABLE sessions(id TEXT PRIMARY KEY, chat_id TEXT, started_at REAL); CREATE TABLE state_meta(key TEXT PRIMARY KEY, value TEXT); INSERT INTO sessions VALUES('local-abc', 'test-chat', 1.0);"
  [ -n "$loop_row" ] && sqlite3 "$FXDIR/state.db" "INSERT INTO state_meta VALUES('loop:local-abc', '$loop_row');"
  [ -n "$hb_row" ] && sqlite3 "$FXDIR/state.db" "INSERT INTO state_meta VALUES('heartbeat:local-abc', '$hb_row');"
  cat > "$FXDIR/served/campaign-chat.env" <<ENV
CAMPAIGN_CHAT_ID='test-chat'
ORCA_ASAR_DIR='$ROOT/no-asar'
CHAT_SEND_JS='$FAKE_NODE'
ORCA_USER_DATA_PATH='$FXDIR/profile'
ORCA_CLI_PATH='$FAKE_ORCA'
ORCA_RUNTIME_ID='rid-test'
HERMES_STATE_DB='$FXDIR/state.db'
ENV
  S="$FXDIR/served"
  FXSTATE="$FXDIR/state.db"
  # content snapshot for the state_db_content_untouched assertion (new_fixture runs in
  # the caller's shell — a plain call, so the variable survives)
  FKSTATE_SNAPSHOT=$(sqlite3 "$FXSTATE" "SELECT key||'='||value FROM state_meta ORDER BY key;")
}

assert() {  # assert <name> <expected> <actual> [context]
  local name="$1" expected="$2" actual="$3" ctx="${4:-}"
  if [ "$expected" = "$actual" ]; then
    PASS=$((PASS+1)); echo "PASS $name"
  else
    FAIL=$((FAIL+1)); echo "FAIL $name: expected [$expected] got [$actual]${ctx:+ — $ctx}"
  fi
}

assert_contains() {  # assert_contains <name> <needle> <haystack>
  local name="$1" needle="$2" haystack="${3:-}"
  case "$haystack" in
    *"$needle"*) PASS=$((PASS+1)); echo "PASS $name";;
    *) FAIL=$((FAIL+1)); echo "FAIL $name: missing [$needle]
---
$haystack
---";;
  esac
}

# durable row JSON templates (float interval = loop rows; int = legacy heartbeat rows).
# The loop-row prompt is the FULL WIRE prompt (the gateway stores the exact text of the
# sent /loop message body minus the trailing flags): "Run the ACD watch-shift: read
# <instr> and follow it exactly (ESTOP check, STATE read first, watcher arm/check,
# auto-stop)". check_loop_row matches it EXACTLY since fix-round r2 (M-C).
WIRE_SUFFIX=" and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
LOOP_ACTIVE_60="{\"prompt\": \"Run the ACD watch-shift: read INSTR_PLACEHOLDER${WIRE_SUFFIX}\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 60.0}"
LOOP_ACTIVE_1800="{\"prompt\": \"Run the ACD watch-shift: read INSTR_PLACEHOLDER${WIRE_SUFFIX}\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 1800.0}"
LOOP_PAUSED_60="{\"prompt\": \"Run the ACD watch-shift: read INSTR_PLACEHOLDER${WIRE_SUFFIX}\", \"status\": \"paused\", \"mode\": \"interval\", \"interval_seconds\": 60.0}"
HB_ACTIVE_1800='{"prompt": "Run the ACD watch-shift: read HB_INSTR and follow it exactly", "status": "active", "interval_seconds": 1800}'
HB_ACTIVE_60='{"prompt": "Run the ACD watch-shift: read HB_INSTR and follow it exactly", "status": "active", "interval_seconds": 60}'

instr_for() {  # fresh instruction file; echoes path
  local f="$ROOT/instr-$1.md"; printf 'watch the thing\n' > "$f"; printf '%s' "$f"
}

send_logged() { [ -s "$1" ] && echo 0 || echo 1; }  # 1 = nothing logged (no send)

# L1371: guarded node-binary swap with trap-based restore — an interrupt inside the swap window
# can never leave the hang stub (or term-ignore stub) as $BIN/node. Usage:
#   swap_node_to <stub-file> <backup-suffix>  (swaps + installs EXIT/INT/TERM restore trap)
#   restore_node <backup-suffix>              (normal-path restore; clears the trap)
swap_node_to() {  # $1 stub-path, $2 backup-suffix (suffix chars must be trap-safe: alnum)
  local stub="$1" suffix="$2"
  [ -f "$BIN/node.$suffix" ] && return 1  # L240: a previous swap still in flight — never clobber
  mv "$BIN/node" "$BIN/node.$suffix" || return 1
  cp "$stub" "$BIN/node"
  # L240: the trap disarms ITSELF FIRST, so an INT/TERM racing the restore cannot re-enter and
  # strand node.SWAPPED; the mv below is idempotent (guarded by existence checks).
  trap "trap - EXIT INT TERM; [ -f \"$BIN/node\" ] && mv \"$BIN/node\" \"$BIN/node.SWAPPED\" 2>/dev/null; mv \"$BIN/node.$suffix\" \"$BIN/node\" 2>/dev/null" EXIT INT TERM
}
restore_node() {  # $1 backup-suffix — idempotent: disarms the trap BEFORE the final mv
  local suffix="$1"
  trap - EXIT INT TERM  # disarm first: no INT/TERM can re-enter the restore window
  if [ -f "$BIN/node.$suffix" ]; then
    mv "$BIN/node" "$BIN/node.SWAPPED" 2>/dev/null
    mv "$BIN/node.$suffix" "$BIN/node" 2>/dev/null
  fi
  /bin/rm -f "$BIN/node.SWAPPED" 2>/dev/null
}

# --- pin violations (REFUSED exit 3) ------------------------------------------
echo "== pin violation cases =="

new_fixture "" ""
sed -i '' "s/ORCA_RUNTIME_ID='rid-test'/ORCA_RUNTIME_ID='other-rid'/" "$S/campaign-chat.env"
run_cc "$S" status
assert "pin_runtimeid_mismatch_refused" 3 "$RC" "$OUT"

new_fixture "" ""
python3 - "$FXSTATE" <<'PY'
import json, sys
# FXSTATE = <fxdir>/state.db -> profile sibling is <fxdir>/profile/orca-runtime.json
prof = sys.argv[1].rsplit("/", 1)[0] + "/profile/orca-runtime.json"
json.dump({"runtimeId": "rid-test", "pid": 99999999}, open(prof, "w"))
PY
run_cc "$S" status
assert "pin_dead_pid_refused" 3 "$RC" "$OUT"

new_fixture "" ""
sed -i '' "s|ORCA_CLI_PATH=.*|ORCA_CLI_PATH='$BIN/orca-wrong'|" "$S/campaign-chat.env"
run_cc "$S" status
assert "pin_agent_show_meta_refused" 3 "$RC" "$OUT"

new_fixture "" ""
sed -i '' "s/CAMPAIGN_CHAT_ID='test-chat'/CAMPAIGN_CHAT_ID='other-chat'/" "$S/campaign-chat.env"
run_cc "$S" status
assert "foreign_chat_id_no_session_refused" 3 "$RC" "$OUT"

# D1: CLI/subagent sessions carry chat_id NULL — the bound lookup (WHERE chat_id = ?)
# never matches them; the refused path is covered by the two cases above (foreign
# chat_id with no row; deleted rows). No separate case needed.

# charset guard: a chat_id carrying shell/sql metacharacters never reaches the
# sqlite dot-command; the fixture table must be intact afterwards.
new_fixture "" ""
sed -i '' "s/CAMPAIGN_CHAT_ID='test-chat'/CAMPAIGN_CHAT_ID=\"'test'; DROP TABLE sessions;--'\"/" "$S/campaign-chat.env"
run_cc "$S" status
assert "chat_id_charset_refused" 3 "$RC" "$OUT"
TBL=$(sqlite3 "$FXSTATE" "SELECT count(*) FROM sessions;" 2>/dev/null)
assert "chat_id_injection_table_intact" 1 "$TBL" "sessions count in injection fixture"

# session lookup: chat_id has no row -> REFUSED (never a confirmation)
new_fixture "" ""
sqlite3 "$FXSTATE" "DELETE FROM sessions;"
run_cc "$S" status
assert "no_session_row_refused" 3 "$RC" "$OUT"

# M7 regression (second-order injection): the resolved session id itself carries
# metacharacters — meta_value interpolates it into WHERE key='$1', so it must be
# charset-refused before any durable read.
new_fixture "" ""
sqlite3 "$FXSTATE" "UPDATE sessions SET id = 'x'' OR 1=1 --' WHERE chat_id = 'test-chat';"
run_cc "$S" status
assert "session_id_second_order_injection_refused" 3 "$RC" "$OUT"

# MEDIUM-2 (dual-id resolution): HERMES_CHAT_ID pins the gateway's LOCAL session
# chat_id; durable lookups must resolve through it (sessions row keyed on the
# local id), not fall back to the campaign pin.
new_fixture "" ""
sed -i '' "s/CAMPAIGN_CHAT_ID='test-chat'/CAMPAIGN_CHAT_ID='test-chat'\nHERMES_CHAT_ID='local-xyz'/" "$S/campaign-chat.env"
sqlite3 "$FXSTATE" "INSERT INTO sessions VALUES('local-xyz', 'local-xyz', 1.0);" \
  "INSERT INTO state_meta VALUES('loop:local-xyz', '{\"prompt\": \"p\", \"status\": \"active\", \"interval_seconds\": 60}');"
run_cc "$S" status
assert "hermes_chat_id_resolves_session" 0 "$RC" "$OUT"
assert "hermes_chat_id_rows_loop_active" "ROWS: loop=active legacy=absent" "$(printf '%s' "$OUT" | grep '^ROWS:')"

# MEDIUM-2 regression: the no-row refusal must name the id ACTUALLY searched —
# the RESOLUTION id (HERMES_CHAT_ID), never the campaign pin.
new_fixture "" ""
sed -i '' "s/CAMPAIGN_CHAT_ID='test-chat'/CAMPAIGN_CHAT_ID='test-chat'\nHERMES_CHAT_ID='local-xyz'/" "$S/campaign-chat.env"
sqlite3 "$FXSTATE" "DELETE FROM sessions WHERE chat_id = 'local-xyz';"
run_cc "$S" status
assert "hermes_chat_id_no_row_refused" 3 "$RC" "$OUT"
assert_contains "refusal_names_resolution_id" "resolves chat_id local-xyz" "$OUT"
case "$OUT" in
  *"resolves chat_id test-chat"*) FAIL=$((FAIL+1)); echo "FAIL refusal_wrong_id: output still names the campaign pin";;
  *) PASS=$((PASS+1)); echo "PASS refusal_wrong_id";;
esac

# M8 regression (discriminating): the profile dir carries a SINGLE QUOTE in its name.
# PRE-fix code interpolated $LIVE_RT into `open('$LIVE_RT')` — with a quote inside,
# that Python source breaks (LRID empty -> kill -0 fails -> REFUSED 3). The fixed
# argv form resolves any bytes. The env pin is written DOUBLE-QUOTED so the quote
# survives sourcing of campaign-chat.env.
new_fixture "" ""
PDIR="$ROOT/it's-quoted/prof"; mkdir -p "$PDIR"
mv "$(dirname "$FXSTATE")/profile" "$PDIR"
printf '{"runtimeId": "rid-test", "pid": "%d"}' "$SLEEP_PID" > "$PDIR/orca-runtime.json"
sed -i '' "s|ORCA_USER_DATA_PATH=.*|ORCA_USER_DATA_PATH=\"$PDIR\"|" "$S/campaign-chat.env"
run_cc "$S" status
assert "profile_path_with_metachar_resolves" 0 "$RC" "$OUT"

# --- environment (exit 2) ------------------------------------------------------
echo "== environment cases =="

new_fixture "" ""
sed -i '' '/^HERMES_STATE_DB=/d' "$S/campaign-chat.env"
run_cc "$S" status
assert "missing_state_db_pin_exit2" 2 "$RC" "$OUT"

new_fixture "" ""
sed -i '' "s|HERMES_STATE_DB=.*|HERMES_STATE_DB='$ROOT/no-such.db'|" "$S/campaign-chat.env"
run_cc "$S" status
assert "state_db_missing_file_exit2" 2 "$RC" "$OUT"

new_fixture "" ""
sed -i '' "s|HERMES_STATE_DB=.*|HERMES_STATE_DB='$ROOT/not-sqlite.txt'|" "$S/campaign-chat.env"
printf 'plain text\n' > "$ROOT/not-sqlite.txt"
run_cc "$S" status
assert "state_db_not_sqlite_exit2" 2 "$RC" "$OUT"

new_fixture "" ""
mv "$FAKE_ORCA" "$ROOT/orca-hidden"
run_cc "$S" status
assert "orca_cli_missing_refused" 3 "$RC" "$OUT"
mv "$ROOT/orca-hidden" "$FAKE_ORCA"

# --- set: interval guards (REFUSED before any send) ----------------------------
echo "== set interval guards =="

new_fixture "" ""
INSTR=$(instr_for min)
LOG="$ROOT/nodelog"; rm -f "$LOG"
FK_NODE_LOG="$LOG" run_cc "$S" set "$INSTR" 10s
assert "interval_below_min_refused" 3 "$RC" "$OUT"
assert "interval_below_min_no_send" 1 "$(send_logged "$LOG")"

new_fixture "" ""
run_cc "$S" set "$ROOT/missing-instr.md" 1m
assert "missing_instruction_refused" 3 "$RC" "$OUT"

new_fixture "" ""
run_cc "$S" set "$(instr_for bad)" 17x
assert "unusable_interval_refused" 3 "$RC" "$OUT"

# --- set: durable pre-check (step 0) -------------------------------------------
echo "== set durable pre-check =="

INSTR=$(instr_for reuse)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
LOG="$ROOT/nodelog2"; rm -f "$LOG"
FK_NODE_LOG="$LOG" run_cc "$S" set "$INSTR" 1m
assert "own_timer_reuse_already_ok" 0 "$RC" "$OUT"
assert_contains "own_timer_reuse_already_output" "ALREADY" "$OUT"
assert "own_timer_reuse_no_send" 1 "$(send_logged "$LOG")"

INSTR=$(instr_for foreign)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$ROOT/other-instr.md}
new_fixture "$ROW" ""
LOG="$ROOT/nodelog3"; rm -f "$LOG"
FK_NODE_LOG="$LOG" run_cc "$S" set "$INSTR" 1m
assert "foreign_timer_refused" 3 "$RC" "$OUT"
assert "foreign_timer_no_send" 1 "$(send_logged "$LOG")"
LEFT=$(sqlite3 "$FXSTATE" "SELECT count(*) FROM state_meta WHERE key='loop:local-abc';")
assert "foreign_timer_left_in_place" 1 "$LEFT" "foreign loop row still present"

# PAUSED OWN timer (prompt+interval match): setting replaces it with a fresh
# active row — the send MUST happen and confirm against the new active row.
# FK_MUTATE_DB flips the row to active on the first read poll (the gateway's
# write after the send), with the native candidate visible from poll 1.
INSTR=$(instr_for paused)
ROW=${LOOP_PAUSED_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
LOG="$ROOT/nodelog4"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" \
FK_MUTATE_DB="loop:local-abc|status|active" \
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
run_cc "$S" set "$INSTR" 1m
assert "paused_own_timer_set_confirms" 0 "$RC" "$OUT"
assert "paused_own_timer_send_happened" 0 "$(send_logged "$LOG")"

# float 30m row vs 1m request -> foreign (interval differs), REFUSED, no send
INSTR=$(instr_for mismatch)
ROW=${LOOP_ACTIVE_1800/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
LOG="$ROOT/nodelog5"; rm -f "$LOG"
FK_NODE_LOG="$LOG" run_cc "$S" set "$INSTR" 1m
assert "interval_mismatch_1m_vs_30m_refused" 3 "$RC" "$OUT"
assert "interval_mismatch_no_send" 1 "$(send_logged "$LOG")"

# --- set: confirmation paths ----------------------------------------------------
echo "== set confirmation =="

# native candidate + durable all-fields match -> SET ok (exit 0).
# The fixture starts with NO loop row; the fake gateway writes it on the first
# read poll (FK_MUTATE_DB) — the controller's step-0 pre-check sees absent, sends,
# then confirms against the freshly written row (both native + durable).
INSTR=$(instr_for ok)
new_fixture "" ""
LOG="$ROOT/nodelog6"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" \
FK_MUTATE_DB="loop:local-abc|prompt|Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)" \
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
run_cc "$S" set "$INSTR" 1m
assert "set_confirmed_native_plus_durable" 0 "$RC" "$OUT"
assert_contains "set_confirmed_set_ok_line" "SET ok" "$OUT"
assert_contains "set_confirmed_native_line" "NATIVE:" "$OUT"

# neither native candidate nor durable within budget -> exit 1, NOT counted
INSTR=$(instr_for timeout)
new_fixture "" ""
LOG="$ROOT/nodelog7"; rm -f "$LOG"
FK_NODE_LOG="$LOG" run_cc "$S" set "$INSTR" 1m
assert "set_unconfirmed_exit1" 1 "$RC" "$OUT"
assert_contains "set_unconfirmed_message" "NOT counted" "$OUT"

# native candidate WITHOUT durable -> still exit 1 (durable is MANDATORY)
INSTR=$(instr_for natonly)
new_fixture "" ""
LOG="$ROOT/nodelog8"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): ok' run_cc "$S" set "$INSTR" 1m
assert "native_without_durable_exit1" 1 "$RC" "$OUT"

# durable decides during the POLL phase: the pre-send step-0 check must NOT already
# match, so seed the matching row PAUSED (own paused timer -> send proceeds); the
# native tail never changes (no FK_READ_TEXT). FK_MUTATE_DB fires on EVERY `agent
# read` (the stub is stateless) — but the controller's ORDER is step-0 pre-check
# FIRST, baseline read SECOND, send third, so the flip cannot trigger ALREADY: at
# step 0 the row is still seeded-PAUSED (own paused timer -> send proceeds), the
# baseline read then flips it to active, and the poll's durable check finds ACTIVE —
# the post-send gateway write the flip emulates — confirming with no native
# candidate.
INSTR=$(instr_for duronly)
ROW=${LOOP_PAUSED_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
LOG="$ROOT/nodelog9"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" \
FK_MUTATE_DB="loop:local-abc|status|active" \
run_cc "$S" set "$INSTR" 1m
assert "durable_decides_even_without_native_change" 0 "$RC" "$OUT"
assert "durable_decides_send_happened" 0 "$(send_logged "$LOG")"
assert "durable_decides_no_native_line" "0" "$(printf '%s' "$OUT" | grep -c '^NATIVE:')" \
  "no NATIVE line when the tail never changed"
assert "durable_decides_row_now_active" active \
  "$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='loop:local-abc';")"

# --- status: ROWS markup from DB facts -----------------------------------------
echo "== status ROWS markup =="

mkrow() { printf '{"prompt": "p", "status": "%s", "interval_seconds": %s}' "$1" "$2"; }

new_fixture "$(mkrow active 60)" ""
run_cc "$S" status
assert "status_rows_loop_only" "ROWS: loop=active legacy=absent" "$(printf '%s' "$OUT" | grep '^ROWS:')"

new_fixture "" "$HB_ACTIVE_1800"
run_cc "$S" status
assert "status_rows_legacy_only" "ROWS: loop=absent legacy=active" "$(printf '%s' "$OUT" | grep '^ROWS:')"

new_fixture "$(mkrow active 60)" "$HB_ACTIVE_1800"
run_cc "$S" status
assert "status_rows_dual" "ROWS: loop=active legacy=active" "$(printf '%s' "$OUT" | grep '^ROWS:')"

new_fixture "" ""
run_cc "$S" status
assert "status_rows_none" "ROWS: loop=absent legacy=absent" "$(printf '%s' "$OUT" | grep '^ROWS:')"

# loop paused still present (has_loop semantics); legacy cleared = absent
new_fixture "$(mkrow paused 60)" '{"prompt": "p", "status": "cleared", "interval_seconds": 60}'
run_cc "$S" status
assert "status_rows_paused_loop_cleared_legacy" "ROWS: loop=paused legacy=absent" "$(printf '%s' "$OUT" | grep '^ROWS:')"

# NATIVE verbatim
new_fixture "" ""
FK_READ_TEXT='↻ Loop (active, every 30m, no limit, next in 29m): p' run_cc "$S" status
assert_contains "status_native_verbatim" "NATIVE: ↻ Loop (active, every 30m, no limit, next in 29m): p" "$OUT"

# --- pause / resume --------------------------------------------------------------
echo "== pause/resume =="

INSTR=$(instr_for pause)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|status|paused" \
FK_READ_TEXT='⏸ Loop paused: Run the ACD watch-shift' run_cc "$S" pause
assert "pause_confirmed_native_durable" 0 "$RC" "$OUT"
ST=$(sqlite3 "$FXSTATE" "SELECT json_extract(value, '$.prompt') FROM state_meta WHERE key='loop:local-abc';")
assert_contains "pause_row_prompt_untouched" "read $INSTR" "$ST"

INSTR=$(instr_for pauset)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
FK_READ_TEXT='no pause marker here' run_cc "$S" pause
assert "pause_unconfirmed_exit1" 1 "$RC" "$OUT"

# legacy-only session: pause tiebreaks on the heartbeat row (int interval row)
new_fixture "" "$HB_ACTIVE_60"
FK_DB="$FXSTATE" FK_MUTATE_DB="heartbeat:local-abc|status|paused" \
FK_READ_TEXT='⏸ Loop paused: legacy' run_cc "$S" pause
assert "pause_legacy_tiebreak_ok" 0 "$RC" "$OUT"

INSTR=$(instr_for resume)
ROW=${LOOP_PAUSED_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|status|active" \
FK_READ_TEXT='▶ Loop resumed (every 1m): Run the ACD watch-shift' run_cc "$S" resume
assert "resume_confirmed" 0 "$RC" "$OUT"

INSTR=$(instr_for resumef)
ROW=${LOOP_PAUSED_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
FK_READ_TEXT='nothing here' run_cc "$S" resume
assert "resume_unconfirmed_exit1" 1 "$RC" "$OUT"

# --- stop -------------------------------------------------------------------------
echo "== stop =="

# native candidate + durable absent -> STOP ok (exit 0): BOTH signals present
INSTR=$(instr_for stop)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
FK_DB="$FXSTATE" FK_DEL_LOOP_AFTER=3 FK_READ_TEXT='✓ Loop stopped.' run_cc "$S" stop
assert "stop_confirmed_ok" 0 "$RC" "$OUT"
assert_contains "stop_confirmed_output" "STOP ok" "$OUT"
LEFT=$(sqlite3 "$FXSTATE" "SELECT count(*) FROM state_meta WHERE key='loop:local-abc';")
assert "stop_confirmed_row_gone" 0 "$LEFT" "loop row must be absent after confirmed stop"

# native-only tail (row STILL PRESENT) -> NOT a stop: durable is the mandatory
# tiebreak, exit 1 (HIGH-1: the native line alone must never confirm)
INSTR=$(instr_for stopnat)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
FK_READ_TEXT='✓ Loop stopped.' run_cc "$S" stop
assert "stop_native_without_durable_exit1" 1 "$RC" "$OUT"
LEFT=$(sqlite3 "$FXSTATE" "SELECT count(*) FROM state_meta WHERE key='loop:local-abc';")
assert "stop_native_without_durable_row_stays" 1 "$LEFT" "loop row must survive an unconfirmed stop"

# durable absence WITHOUT any native candidate -> NOT confirmed either (both
# signals required; FK_DEL_LOOP_AFTER fires on reads but the tail stays baseline)
INSTR=$(instr_for stopdur)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
FK_DB="$FXSTATE" FK_DEL_LOOP_AFTER=3 run_cc "$S" stop
assert "stop_durable_without_native_exit1" 1 "$RC" "$OUT"

# TRUE stale native candidate (HIGH-1): the ✓ Loop stopped. tail was already in
# the chat BEFORE this stop (FK_FIRST_TEXT = baseline read), the row is absent,
# and the tail never changes — no FRESH candidate ever lands. The durable-absence
# tiebreak still makes this ALREADY (exit 0): the timer IS gone; a stale marker
# must never turn into a STOP ok, and freshness must not veto a durable ALREADY.
new_fixture "" ""
FK_FIRST_TEXT='✓ Loop stopped.' FK_READ_TEXT='✓ Loop stopped.' run_cc "$S" stop
assert "stop_stale_candidate_row_absent_already" 0 "$RC" "$OUT"
assert_contains "stop_stale_candidate_already_line" "ALREADY" "$OUT"
case "$OUT" in
  *"STOP ok"*) FAIL=$((FAIL+1)); echo "FAIL stop_stale_not_stop_ok: stale marker must not confirm STOP ok";;
  *) PASS=$((PASS+1)); echo "PASS stop_stale_not_stop_ok";;
esac

# stale native candidate with the row STILL PRESENT -> nothing confirms: NOT
# ok, NOT ALREADY — full budget then FATAL exit 1 (the HIGH-1 false-confirm case)
INSTR=$(instr_for stopstale)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
FK_FIRST_TEXT='✓ Loop stopped.' FK_READ_TEXT='✓ Loop stopped.' run_cc "$S" stop
assert "stop_stale_candidate_row_present_exit1" 1 "$RC" "$OUT"

# 'No active loop.' candidate + durable absent -> ALREADY (exit 0)
new_fixture "" ""
FK_DB="$FXSTATE" FK_DEL_LOOP_AFTER=3 FK_READ_TEXT='No active loop.' run_cc "$S" stop
assert "stop_already_ok" 0 "$RC" "$OUT"
assert_contains "stop_already_output" "ALREADY" "$OUT"

# HIGH-2 regression: NOTHING matches -> the unconfirmed path must consume the
# FULL budget (the pre-fix errexit abort gave up after ONE poll) and then exit 1
# with the FATAL message. Poll count comes from the fake CLI's poll log.
INSTR=$(instr_for stopf)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
PLOG="$ROOT/stoppolls"; rm -f "$PLOG"
# pin the budget: SET_CONFIRM_POLL_N used to leak 2 from an earlier test via bash
# function-call assignment persistence; run_cc now forwards uniformly (empty=unset),
# so this test pins its own budget explicitly (2 polls x 0s for speed).
SET_CONFIRM_POLL_N=2 SET_CONFIRM_POLL_SECS=0 \
FK_POLL_LOG="$PLOG" FK_READ_TEXT='still running' run_cc "$S" stop
assert "stop_unconfirmed_exit1" 1 "$RC" "$OUT"
assert_contains "stop_unconfirmed_message" "FATAL: stop not confirmed within budget" "$OUT"
# poll log: EVERY `agent read` logs a line — r6 stop reads: #1 freshness baseline + POLL_N polls
# (the ALREADY path does its own read; PRE_LOOP is a direct sqlite read, never logged)
assert "stop_unconfirmed_full_budget" "3" \
  "$(wc -l < "$PLOG" | tr -d ' ')" "1 stop baseline + 2 polls (pinned POLL_N=2): errexit abort after ONE poll is the bug"
assert "stop_unconfirmed_elapsed" 0 \
  "$([ "$(wc -l < "$PLOG" | tr -d ' ')" -ge 3 ] && echo 0 || echo 1)" "budget consumed"

# M-B regression: native lands EARLY but the durable delete lands LATE (poll 2 of 2)
# — pre-r2 the poll broke on the first candidate and checked durable exactly once,
# insta-FATAL. The durable check must be re-evaluated within the budget: still exit 0.
# r6 read map for stop: #1 = stop freshness baseline, #2/#3 = polls -> late delete = read 3.
INSTR=$(instr_for stoplate)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
PLOG="$ROOT/stoplatepolls"; rm -f "$PLOG"
FK_POLL_LOG="$PLOG" FK_DB="$FXSTATE" FK_DEL_LOOP_AFTER=3 \
  FK_READ_TEXT='✓ Loop stopped.' run_cc "$S" stop
assert "stop_late_durable_after_native_ok" 0 "$RC" "$OUT"
assert "stop_late_durable_still_stop_ok_line" 1 "$(printf '%s' "$OUT" | grep -c 'STOP ok\|ALREADY')" "one ok verdict"

# M-E regression: chat-send hangs -> the controller must NOT wedge forever; the
# bounded watchdog kills node after SEND_TIMEOUT_SECS (default 60s; test pins 1s).
# For this test ONLY, $BIN/node is swapped for an EXEC-ing "node" (real node runs
# chat-send-campaign.js as a program): CHAT_SEND_JS is the sleeping payload, so
# killing NODE (SEND_PID) terminates the sleep too. Restored afterwards.
INSTR=$(instr_for hangrow); ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
swap_node_to "$BIN/hang-exec-node" bak
sed -i '' "s|CHAT_SEND_JS='.*'|CHAT_SEND_JS='$HANG_NODE'|" "$S/campaign-chat.env"
T0=$(date +%s)
SEND_TIMEOUT_SECS=1 run_cc "$S" stop
T1=$(date +%s)
restore_node bak
assert "send_hang_bounded_exit1" 1 "$RC" "$OUT"
assert_contains "send_hang_bounded_message" "FATAL: send exceeded 1s (SEND_TIMEOUT_SECS)" "$OUT"
assert "send_hang_bounded_timely" 0 "$([ $((T1 - T0)) -le 10 ] && echo 0 || echo 1)" "abort within 10s, not 300s"

# --- M-D: exit-code contract (missing python3 / missing pins -> exit 2) ----------
echo "== exit-code contract (M-D) =="

# python3 absent from PATH (isolated bin dir with only sqlite3) -> FATAL exit 2,
# never an abort (127) or REFUSED
new_fixture "" ""
mkdir -p "$ROOT/no-py3"
ln -sf "$(command -v sqlite3)" "$ROOT/no-py3/sqlite3"
PATH="$ROOT/no-py3" run_cc "$S" status
assert "missing_python3_exit2" 2 "$RC" "$OUT"
# every required pin: unset -> explicit exit 2 (never a set -u abort, exit 1)
for PIN in CAMPAIGN_CHAT_ID ORCA_ASAR_DIR CHAT_SEND_JS ORCA_USER_DATA_PATH ORCA_CLI_PATH ORCA_RUNTIME_ID HERMES_STATE_DB; do
  new_fixture "" ""
  sed -i '' "/^$PIN=/d" "$S/campaign-chat.env"
  run_cc "$S" status
  assert "missing_pin_${PIN}_exit2" 2 "$RC" "$OUT"
done

# --- M-A: sqlite read failure is ENVIRONMENT, never fail-open absent --------------
echo "== durable read failure (M-A) =="

# NOTE: corrupt/locked-at-boot dbs exit 2 at the STARTUP probe on every version, so
# they cannot discriminate this finding. The injected failure bypasses the probe and
# hits exactly the mid-run row reads: state_meta table DROPPED after boot checks —
# sqlite_master probe ok, meta reads error. PRE-fix the `|| true` swallowed the
# error -> row absent -> stop printed ALREADY (fail-open); post-fix: exit 2.
INSTR=$(instr_for nodtable)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
sqlite3 "$FXSTATE" "DROP TABLE state_meta;"
run_cc "$S" stop
assert "read_error_stop_exit2" 2 "$RC" "$OUT"
assert_contains "read_error_stop_message" "durable read failed" "$OUT"

# the same failure must fail the SET foreign-timer guard loudly (never skip it):
# pre-fix the read looked absent -> send would replace a possibly-live timer.
new_fixture "" ""
sqlite3 "$FXSTATE" "DROP TABLE state_meta;"
LOG="$ROOT/nodtablelog"; rm -f "$LOG"
FK_NODE_LOG="$LOG" run_cc "$S" set "$(instr_for nodtable)" 1m
assert "read_error_set_guard_exit2" 2 "$RC" "$OUT"
assert "read_error_set_guard_no_send" 1 "$(send_logged "$LOG")"

# --- M-C: prompt EXACT match (prefix of stored path must not own-match) ----------
echo "== exact prompt match (M-C) =="

# stored row carries /x/instr.md; requested instruction file is /x (a strict PREFIX
# of the stored path). PRE-fix substring matching reported ALREADY for the WRONG
# timer; exact equality must refuse it as a foreign timer, no send.
mkdir -p "$ROOT/prefixdir"
STORED_INSTR="$ROOT/prefixdir/instr.md"
INSTR="$ROOT/prefixdir/instr"
printf 'watch the thing\n' > "$STORED_INSTR"
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$STORED_INSTR}
new_fixture "$ROW" ""
printf 'watch the thing\n' > "$INSTR"
LOG="$ROOT/prefixlog"; rm -f "$LOG"
FK_NODE_LOG="$LOG" run_cc "$S" set "$INSTR" 1m
assert "prefix_path_foreign_refused" 3 "$RC" "$OUT"
assert_contains "prefix_path_refused_message" "foreign loop" "$OUT"
assert "prefix_path_no_send" 1 "$(send_logged "$LOG")"
LEFT=$(sqlite3 "$FXSTATE" "SELECT count(*) FROM state_meta WHERE key='loop:local-abc';")
assert "prefix_path_row_left_in_place" 1 "$LEFT" "stored row untouched"

# symmetric positive control: the EXACT stored path still reports ALREADY (reuse)
LOG="$ROOT/prefixok"; rm -f "$LOG"
FK_NODE_LOG="$LOG" run_cc "$S" set "$STORED_INSTR" 1m
assert "exact_path_own_timer_reuse" 0 "$RC" "$OUT"
assert_contains "exact_path_already_line" "ALREADY" "$OUT"
assert "exact_path_no_send" 1 "$(send_logged "$LOG")"

# --- hygiene ----------------------------------------------------------------------
echo "== hygiene =="

# the controller must never write the state db: its reads open mode=ro. Snapshot the
# full state_meta content at the last fixture build and assert byte-identical now —
# any durable write by the controller (or an accidental rw open) would change this.
# FKSTATE_SNAPSHOT is taken in new_fixture (after seeded rows, before any run_cc).
assert "state_db_content_untouched" "same" \
  "$([ "$(sqlite3 "$FXSTATE" "SELECT key||'='||value FROM state_meta ORDER BY key;")" = "$FKSTATE_SNAPSHOT" ] && echo same || echo changed)"

# --- resolver regression (M9): spaced ORCA_USER_DATA_PATH survives the scan ------
echo "== orca_runtime_resolver =="

# Stub pgrep (one fixed pid) and ps (one flattened eww env line whose
# ORCA_USER_DATA_PATH value contains a space — the pre-fix `tr ' ' '\n'` split it
# into "…/Application" + "Support/orca", so the spaced dir never matched). The
# resolver must re-join continuation tokens and write the profile UNSPLIT into
# the out-env file.
RDIR="$ROOT/resolver"; mkdir -p "$RDIR/stub" "$RDIR/spaced profile"
RID="rid-resolver-test"; RPID="$SLEEP_PID"   # a pid that is alive during the suite
printf '{"runtimeId": "%s", "pid": "%d"}' "$RID" "$RPID" > "$RDIR/spaced profile/orca-runtime.json"

cat > "$RDIR/stub/pgrep" <<STUB
#!/bin/bash
echo $RPID
STUB
chmod +x "$RDIR/stub/pgrep"
cat > "$RDIR/stub/ps" <<STUB
#!/bin/bash
# flattened eww line exactly as macOS emits it; value contains a space; the pid's
# command must look like the Orca app (M-F identity check). The pid-scoped line
# answers BOTH call forms: `ps eww -p` (env scan) and `ps -ww -p … -o command=`.
echo "provider-exec --x y ORCA_USER_DATA_PATH=$RDIR/spaced profile OTHER_ENV=1"
case \$* in
  *-p\ $RPID*) echo "/Applications/Orca.app/Contents/MacOS/Orca --joined" ;;
esac
STUB
chmod +x "$RDIR/stub/ps"

# the resolver needs python3 for its json reads and a `command -v orca` hit for the CLI
cat > "$RDIR/stub/orca" <<'STUB'
#!/bin/bash
exit 0
STUB
chmod +x "$RDIR/stub/orca"

ROUT="$RDIR/out.env"
# /bin/bash: this session's enhanced bash has a `ps` BUILTIN that would shadow the stub;
# plain bash resolves ps from PATH like production shells do.
if OUT_ENV=$(PATH="$RDIR/stub:$PATH" HOME="$ROOT/no-home" /bin/bash "$HERE/orca_runtime_resolver.sh" "$RID" "$ROUT" 2>&1); then
  RES_RV=0
else
  RES_RV=$?
fi
assert "resolver_spaced_profile_resolves" 0 "$RES_RV" "$OUT_ENV"
assert "resolver_profile_written_unsplit" "$RDIR/spaced profile" \
  "$(sed -n "s/^ORCA_PROFILE_DIR='\\(.*\\)'\$/\\1/p" "$ROUT" 2>/dev/null)"
assert "resolver_cli_pinned" "$RDIR/stub/orca" \
  "$(sed -n "s/^ORCA_CLI_PATH='\\(.*\\)'\$/\\1/p" "$ROUT" 2>/dev/null)"
assert "resolver_pid_pinned" "$RPID" \
  "$(sed -n "s/^ORCA_RUNTIME_PID='\\(.*\\)'\$/\\1/p" "$ROUT" 2>/dev/null)"
# and the out-env file SOURCES cleanly with the spaced value intact
SOURCED_PROFILE=$( { . "$ROUT" >/dev/null 2>&1; printf '%s' "$ORCA_PROFILE_DIR"; } )
assert "resolver_out_env_sources_unsplit" "$RDIR/spaced profile" "$SOURCED_PROFILE"

# MEDIUM-3 regression: a profile dir with a SINGLE QUOTE (and spaces) must
# round-trip byte-exact — pre-fix the writer emitted ORCA_PROFILE_DIR='…it's…'
# and sourcing the out-env file broke (syntax error; injection vector).
QDIR="$RDIR/it's-quoted dir"; mkdir -p "$QDIR"
printf '{"runtimeId": "%s", "pid": "%d"}' "$RID" "$RPID" > "$QDIR/orca-runtime.json"
cat > "$RDIR/stub/ps" <<STUB
#!/bin/bash
# flattened eww line whose value carries BOTH a space and a single quote
echo "provider-exec --x y ORCA_USER_DATA_PATH=$QDIR OTHER_ENV=1"
case \$* in
  *-p\ $RPID*) echo "/Applications/Orca.app/Contents/MacOS/Orca --joined" ;;
esac
STUB
chmod +x "$RDIR/stub/ps"
QOUT="$RDIR/out-quoted.env"
if QOUT_LOG=$(PATH="$RDIR/stub:$PATH" HOME="$ROOT/no-home" /bin/bash "$HERE/orca_runtime_resolver.sh" "$RID" "$QOUT" 2>&1); then
  QRES_RV=0
else
  QRES_RV=$?; printf '%s' "$QOUT_LOG"
fi
assert "resolver_quoted_profile_resolves" 0 "$QRES_RV" "$QOUT_LOG"
SOURCED_QUOTED=$( { . "$QOUT" >/dev/null 2>&1; printf '%s' "$ORCA_PROFILE_DIR"; } )
assert "resolver_quoted_profile_sources_exact" "$QDIR" "$SOURCED_QUOTED"

# MEDIUM-1 contract: the wrapper's runtime placeholder warning. Sourcing the
# wrapper logic with a fake omp — the substitution case is deploy-time and needs
# no test; the RAW-placeholder case must warn on stderr, be non-fatal, and pass
# through the CLI args.
WDIR="$RDIR/wrap"; mkdir -p "$WDIR"
cat > "$WDIR/omp" <<'STUB'
#!/bin/bash
printf 'ARGS:'; printf ' [%s]' "$@"; printf '\n'
STUB
chmod +x "$WDIR/omp"
if WLOG=$(OMP_BIN="$WDIR/omp" PATH="$WDIR:$PATH" /bin/bash "$HERE/omp_cleanwrap.sh" --model m --no-extensions 2>&1); then
  WRV=0
else
  WRV=$?; printf '%s' "$WLOG"
fi
assert "wrapper_raw_placeholder_warns" 0 "$WRV" "$WLOG"
assert_contains "wrapper_warning_mentions_placeholder" "literal placeholder" "$WLOG"
assert_contains "wrapper_warning_on_stderr_nonfatal" "ARGS: [--model] [m] [--no-extensions]" "$WLOG"

# H1 deployed-copy regression (closes the append-semantics gap too): a CORRECTLY
# substituted wrapper (global sed @OVERLAY_PATH@ -> an existing overlay file) must NOT
# warn, and a pre-existing PI_CONFIG_FILES must survive as `<pre>:<overlay>` (append,
# never replace). The substituted copy cannot self-trigger: the sentinel is split.
WDEPLOY="$WDIR/deployed-omp_cleanwrap.sh"
OVERLAY="$WDIR/overlay.yml"; printf 'composer:\n  predictions: false\n' > "$OVERLAY"
sed "s|@OVERLAY_PATH@|$OVERLAY|g" "$HERE/omp_cleanwrap.sh" > "$WDEPLOY"
DLOG=$(OMP_BIN="$WDIR/omp" PATH="$WDIR:$PATH" PI_CONFIG_FILES=/pre/a.yml /bin/bash "$WDEPLOY" --model m 2>&1); DRV=$?
assert "wrapper_deployed_no_warning" 0 "$DRV" "$DLOG"
case "$DLOG" in *WARNING*) FAIL=$((FAIL+1)); echo "FAIL wrapper_deployed_silent: deployed copy must not warn";;
  *) PASS=$((PASS+1)); echo "PASS wrapper_deployed_silent";; esac
assert_contains "wrapper_deployed_appends_overlay" "ARGS: [--model] [m]" "$DLOG"

# HIGH-A contract: the env-file write must fail LOUD. Unwritable OUT dir -> resolver
# exits non-zero and a PRE-EXISTING watcher.env is NOT touched (pre-fix the redirect
# failed silently, the script still printed "resolved:" and exited 0, and the wrapper
# would source a STALE env file).
ADIR="$RDIR/atomic"; mkdir -p "$ADIR/ro-out" "$ADIR/ff"
ensure_live_pid
ADIR_PID="$STUB_OWNER_PID"   # a live pid OWNED BY THE SUITE (a sleep, not Orca)
SSTALE="$ADIR/ro-out/watcher.env"; printf 'ORCA_PROFILE_DIR=/stale/old\n' > "$SSTALE"
printf '{"runtimeId": "%s", "pid": "%d"}' "$RID" "$ADIR_PID" > "$ADIR/ff/orca-runtime.json"
cat > "$ADIR/pgrep" <<STUB
#!/bin/bash
echo $ADIR_PID
STUB
chmod +x "$ADIR/pgrep"
cat > "$ADIR/ps" <<STUB
#!/bin/bash
case "\$1 \$2 \$3" in
  *"-p $ADIR_PID"*) echo "provider-exec --x y ORCA_USER_DATA_PATH=$ADIR/ff OTHER_ENV=1"; echo "/Applications/Orca.app/Contents/MacOS/Orca --joined" ;;
esac
STUB
chmod +x "$ADIR/ps"
chmod 555 "$ADIR/ro-out"
A_LOG=$(PATH="$ADIR:$PATH" HOME="$ROOT/no-home" /bin/bash "$HERE/orca_runtime_resolver.sh" "$RID" "$ADIR/ro-out/watcher.env" 2>&1)
A_RV=$?
chmod 755 "$ADIR/ro-out"
assert "atomic_write_unwritable_out_nonzero" 1 "$([ "$A_RV" -ne 0 ] && echo 1 || echo 0)" "rc=$A_RV: $A_LOG"
assert "atomic_write_stale_env_untouched" "ORCA_PROFILE_DIR=/stale/old" "$(cat "$SSTALE")"
assert_contains "atomic_write_error_loud" "cannot write env file" "$A_LOG"

# M-F contract: a stale orca-runtime.json naming a RECYCLED pid owned by a NON-Orca
# process must be skipped — the later LIVE Orca-pid candidate still wins.
FDIR="$RDIR/pidid"; mkdir -p "$FDIR/stale profile" "$FDIR/live profile" "$FDIR/bin"
ensure_live_pid
F_LIVE_PID="$SLEEP_PID"
F_STALE_PID="$STUB_OWNER_PID"   # owned by a plain `sleep`, alive, NOT Orca
RID2="rid-pidid"
printf '{"runtimeId": "%s", "pid": "%d"}' "$RID2" "$F_STALE_PID" > "$FDIR/stale profile/orca-runtime.json"
printf '{"runtimeId": "%s", "pid": "%d"}' "$RID2" "$F_LIVE_PID" > "$FDIR/live profile/orca-runtime.json"
cat > "$FDIR/bin/pgrep" <<STUB
#!/bin/bash
printf '%s\n' "$F_STALE_PID" "$F_LIVE_PID"
STUB
chmod +x "$FDIR/bin/pgrep"
cat > "$FDIR/bin/ps" <<STUB
#!/bin/bash
case "\$1 \$2 \$3" in
  *"-p $F_STALE_PID"*) echo "provider-exec --x y ORCA_USER_DATA_PATH=$FDIR/stale profile OTHER_ENV=1"; echo "/usr/bin/sleep 100" ;;
  *"-p $F_LIVE_PID"*)  echo "provider-exec --x y ORCA_USER_DATA_PATH=$FDIR/live profile OTHER_ENV=1"; echo "/Applications/Orca.app/Contents/MacOS/Orca --joined" ;;
esac
STUB
chmod +x "$FDIR/bin/ps"
F_OUT="$FDIR/out.env"
F_LOG=$(PATH="$FDIR/bin:$RDIR/stub:$PATH" HOME="$ROOT/no-home" /bin/bash "$HERE/orca_runtime_resolver.sh" "$RID2" "$F_OUT" 2>&1)
F_RV=$?
assert "pidid_stale_recycled_pid_skipped" 0 "$F_RV" "$F_LOG"
assert "pidid_live_orca_candidate_matched" "$FDIR/live profile" \
  "$(sed -n "s/^ORCA_PROFILE_DIR='\\(.*\\)'\$/\\1/p" "$F_OUT" 2>/dev/null)"

# --- r4: UNIFORM failure-mode contract (ENVIRONMENT = exit 2 everywhere) ----------
echo "== r4 failure-mode contract =="

# F3: missing campaign-chat.env -> exit 2 with FATAL naming the file
new_fixture "" ""
rm "$S/campaign-chat.env"
run_cc "$S" status
assert "envfile_missing_exit2" 2 "$RC" "$OUT"
assert_contains "envfile_missing_message" "campaign-chat.env missing" "$OUT"

# F3b: malformed (unsourceable) env file -> exit 2 (bash reports the quoting error itself)
new_fixture "" ""
printf "CAMPAIGN_CHAT_ID='unterminated\n" > "$S/campaign-chat.env"
run_cc "$S" status
assert "envfile_malformed_exit2" 2 "$RC" "$OUT"

# F4: unparsable orca-runtime.json -> exit 2 (was: python abort -> exit 1)
new_fixture "" ""
printf 'this is not json' > "$(dirname "$FXSTATE")/profile/orca-runtime.json"
run_cc "$S" status
assert "runtime_json_malformed_exit2" 2 "$RC" "$OUT"
assert_contains "runtime_json_malformed_message" "unparsable runtime file" "$OUT"

# F2: PRESENT loop row with malformed json -> exit 2 everywhere it decides.
# (a) stop: a malformed row must NOT be reported ALREADY (absent) — exit 2.
INSTR=$(instr_for malrow)
ROW='{prompt broken'
new_fixture "$ROW" ""
FK_READ_TEXT='✓ Loop stopped.' run_cc "$S" stop
assert "malformed_row_stop_exit2" 2 "$RC" "$OUT"
assert_contains "malformed_row_stop_message" "malformed durable row" "$OUT"

# (b) set: a malformed row must NOT skip the foreign-timer guard — exit 2, no send.
new_fixture "" ""
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', '{\"prompt\": ');"
LOG="$ROOT/malrowsetlog"; rm -f "$LOG"
FK_NODE_LOG="$LOG" run_cc "$S" set "$(instr_for malrowset)" 1m
assert "malformed_row_set_exit2" 2 "$RC" "$OUT"
assert "malformed_row_set_no_send" 1 "$(send_logged "$LOG")"

# F5a: durable-check exit 2 during the POLL must abort the whole command as 2
# immediately (never demoted to a failed round). The delete lands AFTER the send
# (FK_DEL_LOOP_AFTER=2), then state_meta is gone -> stop_check errors mid-poll.
INSTR=$(instr_for f5a)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
FK_DB="$FXSTATE" FK_DEL_LOOP_AFTER=3 run_cc "$S" stop
sqlite3 "$FXSTATE" "DROP TABLE state_meta;" 2>/dev/null || true
# rerun the SAME command against the table-less db: the poll's stop_check hits the
# failed read path and must exit 2 immediately — either the direct meta_value FATAL
# (first durable touch) or the run_durable abort line; both are the same contract.
run_cc "$S" stop
assert "poll_durable_fault_exit2" 2 "$RC" "$OUT"
case "$OUT" in
  *"durable check aborted"*|*"durable read failed"*) PASS=$((PASS+1)); echo "PASS poll_durable_fault_message";;
  *) FAIL=$((FAIL+1)); echo "FAIL poll_durable_fault_message: no environment-fault line";;
esac

# F5b latch: native candidate + durable absence seen together on poll 1 must STAY
# confirmed even when the tail later REGRESSES (flips back to the pre-stop text).
INSTR=$(instr_for latch)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
PLOG="$ROOT/latchpolls"; rm -f "$PLOG"
# fake CLI knob: from read #3 on, the tail flips back to the baseline (regression)
FK_FLIP_BACK_AT=4 FK_POLL_LOG="$PLOG" FK_DB="$FXSTATE" FK_DEL_LOOP_AFTER=3 \
  FK_READ_TEXT='✓ Loop stopped.' run_cc "$S" stop
assert "stop_latch_confirmed_despite_regression" 0 "$RC" "$OUT"
assert_contains "stop_latch_output" "STOP ok" "$OUT"

# F6: node missing entirely -> intended FATAL exit 2 (pre-fix: glob aborted via errexit).
# PATH = bin dir with the coreutils the controller needs (absolute symlinks), but NO node.
# r6: the fixture needs a PRESENT loop row — with the row absent the R6-1 ALREADY refusal
# exits 0 BEFORE the node check, which would not exercise F6 at all.
INSTR=$(instr_for f6node); ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
NNBIN="$ROOT/no-node-bin"; mkdir -p "$NNBIN" "$ROOT/no-node"
for t in /usr/bin/tail /usr/bin/awk /usr/bin/grep /usr/bin/wc /usr/bin/sed /usr/bin/tr /usr/bin/seq /usr/bin/kill /bin/sleep /bin/cat /bin/echo /bin/ls /bin/rm /bin/mkdir; do ln -sf "$t" "$NNBIN/$(basename "$t")"; done
ln -sf "$(command -v sqlite3)" "$NNBIN/sqlite3"
ln -sf "$(command -v python3)" "$NNBIN/python3"
sed -i '' "s|CHAT_SEND_JS='.*'|CHAT_SEND_JS='$ROOT/no-node/send.js'|" "$S/campaign-chat.env"
PATH="$NNBIN" run_cc "$S" stop
assert "node_missing_exit2" 2 "$RC" "$OUT"
# either FATAL is contract-correct: with CHAT_SEND_JS also absent from the reduced PATH
# the pinned-file check fires first; the point of F6 is exit 2 with A FATAL line (the
# pre-fix glob abort produced exit 1 with NO message).
case "$OUT" in
  *"FATAL: node not found"*|*"CHAT_SEND_JS not pinned or missing"*) PASS=$((PASS+1)); echo "PASS node_missing_message";;
  *) FAIL=$((FAIL+1)); echo "FAIL node_missing_message: no FATAL line";;
esac

# F7: TIEBREAK scan on a failed durable read -> exit 2 (pause path touches it first)
new_fixture "" ""
sqlite3 "$FXSTATE" "DROP TABLE state_meta;"
run_cc "$S" pause
assert "tiebreak_read_failure_exit2" 2 "$RC" "$OUT"

# M1 (chat-send-campaign.js): malformed fence argument -> usage error exit 2, no send.
# Needs a REAL node (the file is JS; bash-executing it is meaningless). When node is on
# PATH, the validation runs BEFORE the asar require, so rc 2 + USAGE ERROR is observable;
# valid/'null' fences proceed past validation and fail later at the require (rc 1).
if [ -n "$REAL_NODE" ] && "$REAL_NODE" --version >/dev/null 2>&1; then
  M1R="$ROOT/chat-send-m1"; mkdir -p "$M1R"
  M1OUT=$(ORCA_ASAR_DIR="$M1R/asar" ORCA_USER_DATA_PATH="$M1R/prof" CAMPAIGN_CHAT_ID=test-chat \
    "$REAL_NODE" "$HERE/chat-send-campaign.js" test-chat 'hello' '12a3' 2>&1); M1RC=$?
  assert "chatsend_malformed_fence_exit2" 2 "$M1RC" "$M1OUT"
  assert_contains "chatsend_malformed_fence_message" "USAGE ERROR" "$M1OUT"
  # valid fence passes validation (fails later on the missing asar module — NOT rc 2)
  M1OUT2=$(ORCA_ASAR_DIR="$M1R/asar" ORCA_USER_DATA_PATH="$M1R/prof" CAMPAIGN_CHAT_ID=test-chat \
    "$REAL_NODE" "$HERE/chat-send-campaign.js" test-chat 'hello' '42' 2>&1); M1RC2=$?
  assert "chatsend_valid_fence_not_usage_error" 1 "$([ "$M1RC2" -eq 2 ] && echo 2 || echo 1)" "rc=$M1RC2"
  # 'null' fence still accepted (contract: null allowed)
  M1OUT3=$(ORCA_ASAR_DIR="$M1R/asar" ORCA_USER_DATA_PATH="$M1R/prof" CAMPAIGN_CHAT_ID=test-chat \
    "$REAL_NODE" "$HERE/chat-send-campaign.js" test-chat 'hello' 'null' 2>&1); M1RC3=$?
  assert "chatsend_null_fence_not_usage_error" 1 "$([ "$M1RC3" -eq 2 ] && echo 2 || echo 1)" "rc=$M1RC3"
else
  echo "SKIP chatsend M1 tests: no usable node on PATH"
fi

# --- r5 micro-round ---------------------------------------------------------------
echo "== r5 =="

# R1: stop poll ENVIRONMENT propagation. A read failure DURING the poll must exit 2
# immediately ("durable read failed (stop poll)"), never demote to ordinary failed
# rounds. Pre-r5 the poll's stop_check swallowed row_state's exit 2 inside $() —
# the failed read read as "absent" and the budget burned to the FATAL exit 1.
# Injection: FK_DROP_TABLE_AFTER=3 drops state_meta during read 3 (the FIRST poll
# read; read 1 = baseline, read 2 = PRE_LOOP — both still see the intact table), so
# read 4's (poll 2's) durable read fails MID-POLL with the poll loop already running.
INSTR=$(instr_for r1prop)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
PLOG="$ROOT/r1polls"; rm -f "$PLOG"
FK_POLL_LOG="$PLOG" FK_DB="$FXSTATE" FK_DROP_TABLE_AFTER=3 SET_CONFIRM_POLL_N=4 SET_CONFIRM_POLL_SECS=0 \
  FK_READ_TEXT='still running' run_cc "$S" stop
assert "r1_stop_poll_read_failure_exit2" 2 "$RC" "$OUT"
assert_contains "r1_stop_poll_message" "durable read failed (stop poll)" "$OUT"

# R2: ALREADY must exit BEFORE the poll loop — the durable fact was captured pre-send;
# no loop row = nothing to stop, the poll budget must not be burned. Poll log must hold
# ONLY the baseline read (1 line) when PRE_LOOP=absent.
new_fixture "" ""
PLOG="$ROOT/r2polls"; rm -f "$PLOG"
FK_POLL_LOG="$PLOG" FK_READ_TEXT='No active loop.' run_cc "$S" stop
assert "r2_already_exits_before_poll" 0 "$RC" "$OUT"
assert_contains "r2_already_line" "ALREADY: no active loop" "$OUT"
assert "r2_already_no_poll_budget_burned" "1" \
  "$(wc -l < "$PLOG" | tr -d ' ')" "poll log must hold ONLY the baseline read (pre-send); zero poll reads"

# R3: status settles the native tail against the PRE-SEND baseline (short poll,
# min(POLL_N,3)); the reported line must be the SETTLED one, not the first stale read.
# Fresh text lands on read 2: pre-r5 a single immediate read reported the stale line.
INSTR=$(instr_for r3settle)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
PLOG="$ROOT/r3polls"; rm -f "$PLOG"
FK_POLL_LOG="$PLOG" FK_FIRST_TEXT='loop: active every 1m' FK_READ_TEXT='loop: status fresh after lag' \
  SET_CONFIRM_POLL_N=3 SET_CONFIRM_POLL_SECS=0 run_cc "$S" status
assert "r3_status_settled_exit0" 0 "$RC" "$OUT"
assert_contains "r3_status_reports_settled_line" "NATIVE: loop: status fresh after lag" "$OUT"
assert "r3_status_rows_intact" "ROWS: loop=active legacy=absent" "$(printf '%s' "$OUT" | grep '^ROWS:')"

# R5: resolver atomic-write failure branch must exit EXPLICITLY (set -u has no set -e:
# a group's status is its last command — a successful trailing statement masked the
# failure). Unwritable target dir -> non-zero rc + loud message; stale env untouched.
AR5="$RDIR/r5atomic"; mkdir -p "$AR5/ro-out" "$AR5/ff"
ensure_live_pid
AR5_PID="$STUB_OWNER_PID"
SR5="$AR5/ro-out/watcher.env"; printf 'ORCA_PROFILE_DIR=/stale/r5\n' > "$SR5"
printf '{"runtimeId": "%s", "pid": "%d"}' "$RID" "$AR5_PID" > "$AR5/ff/orca-runtime.json"
cat > "$AR5/pgrep" <<STUB
#!/bin/bash
echo $AR5_PID
STUB
chmod +x "$AR5/pgrep"
cat > "$AR5/ps" <<STUB
#!/bin/bash
case "\$1 \$2 \$3" in
  *"-p $AR5_PID"*) echo "provider-exec --x y ORCA_USER_DATA_PATH=$AR5/ff OTHER_ENV=1"; echo "/Applications/Orca.app/Contents/MacOS/Orca --profile $AR5/ff" ;;
esac
STUB
chmod +x "$AR5/ps"
chmod 555 "$AR5/ro-out"
R5_LOG=$(PATH="$AR5:$RDIR/stub:$PATH" HOME="$ROOT/no-home" /bin/bash "$HERE/orca_runtime_resolver.sh" "$RID" "$AR5/ro-out/watcher.env" 2>&1)
R5_RV=$?
chmod 755 "$AR5/ro-out"
assert "r5_atomic_write_failure_exits_explicit" 1 "$([ "$R5_RV" -ne 0 ] && echo 1 || echo 0)" "rc=$R5_RV: $R5_LOG"
assert_contains "r5_atomic_write_failure_message" "cannot write env file" "$R5_LOG"
assert "r5_atomic_write_stale_env_untouched" "ORCA_PROFILE_DIR=/stale/r5" "$(cat "$SR5")"

# R4: a recycled pid whose command does NOT look like the pinned runtime's own orca
# invocation (plain sleep holding an Orca.app substring is exercised by pidid above;
# here the command lacks BOTH the resolved CLI path and any orca binary token) must be
# SKIPPED even though the pid is alive and grep-able as Orca-ish. The live candidate wins.
ensure_live_pid
R4_LIVE_PID="$SLEEP_PID"
R4_STALE_PID="$STUB_OWNER_PID"
printf '{"runtimeId": "%s", "pid": "%d"}' "$RID" "$R4_STALE_PID" > "$RDIR/notmycli profile/orca-runtime.json" 2>/dev/null || { mkdir -p "$RDIR/notmycli profile"; printf '{"runtimeId": "%s", "pid": "%d"}' "$RID" "$R4_STALE_PID" > "$RDIR/notmycli profile/orca-runtime.json"; }
mkdir -p "$RDIR/live4 profile"
printf '{"runtimeId": "%s", "pid": "%d"}' "$RID" "$R4_LIVE_PID" > "$RDIR/live4 profile/orca-runtime.json"
cat > "$RDIR/stub4bin_pgrep" <<STUB
#!/bin/bash
printf '%s\n' "$R4_STALE_PID" "$R4_LIVE_PID"
STUB
mkdir -p "$RDIR/bin4"; mv "$RDIR/stub4bin_pgrep" "$RDIR/bin4/pgrep"; chmod +x "$RDIR/bin4/pgrep"
cat > "$RDIR/bin4/ps" <<STUB
#!/bin/bash
case "\$1 \$2 \$3" in
  *"-p $R4_STALE_PID"*) echo "provider-exec --x y ORCA_USER_DATA_PATH=$RDIR/notmycli profile OTHER_ENV=1"; echo "/Applications/Orca.app/Contents/MacOS/TotallyUnrelatedHelper --worker" ;;
  *"-p $R4_LIVE_PID"*)  echo "provider-exec --x y ORCA_USER_DATA_PATH=$RDIR/live4 profile OTHER_ENV=1"; echo "/Applications/Orca.app/Contents/MacOS/Orca --profile $RDIR/live4 profile" ;;
esac
STUB
chmod +x "$RDIR/bin4/ps"
R4_OUT="$RDIR/out-r4.env"
R4_LOG=$(PATH="$RDIR/bin4:$RDIR/stub:$PATH" HOME="$ROOT/no-home" /bin/bash "$HERE/orca_runtime_resolver.sh" "$RID" "$R4_OUT" 2>&1)
R4_RV=$?
assert "r4_lookalike_stale_pid_skipped" 0 "$R4_RV" "$R4_LOG"
assert "r4_lookalike_live_candidate_matched" "$RDIR/live4 profile" \
  "$(sed -n "s/^ORCA_PROFILE_DIR='\\(.*\\)'\$/\\1/p" "$R4_OUT" 2>/dev/null)"

# --- r6 final micro-round (RP1-RP4 pinned repros flipped to CONTRACT) --------------
echo "== r6 =="

# R6-1 (RP1): repeat stop over a loop-ABSENT session (paused legacy heartbeat row) must
# refuse ALREADY BEFORE the send — the native /loop stop fall-through CLEARS the paused
# legacy heartbeat (loops.py:704-721, irreversible on 0.23.6). NO node invocation at all;
# heartbeat row must survive UNTOUCHED. Pre-fix: rc=0 but SENT (native destroyed the row).
HB_PAUSED='{"prompt": "p", "status": "paused", "interval_seconds": 60}'
new_fixture "" "$HB_PAUSED"
LOG="$ROOT/r61nodelog"; rm -f "$LOG"
SET_CONFIRM_POLL_N=2 SET_CONFIRM_POLL_SECS=0 FK_NODE_LOG="$LOG" FK_READ_TEXT='baseline tail' run_cc "$S" stop
assert "r61_repeat_stop_already_exit0" 0 "$RC" "$OUT"
assert_contains "r61_repeat_stop_already_line" "ALREADY: no active loop" "$OUT"
assert "r61_repeat_stop_no_send" 1 "$(send_logged "$LOG")" "no node invocation: the native /loop stop would clear the paused legacy"
LEFT=$(sqlite3 "$FXSTATE" "SELECT value FROM state_meta WHERE key='heartbeat:local-abc';")
assert "r61_paused_legacy_untouched" "$HB_PAUSED" "$LEFT" "repeat stop must never clear the paused legacy heartbeat"
# positive control: a PRESENT loop row still sends (existing stop flow intact)
INSTR=$(instr_for r61pos)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
LOG="$ROOT/r61poslog"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" FK_DEL_LOOP_AFTER=3 FK_READ_TEXT='✓ Loop stopped.' run_cc "$S" stop
assert "r61_present_row_still_sends_ok" 0 "$RC" "$OUT"
assert "r61_present_row_sent" 0 "$(send_logged "$LOG")" "present row: normal send flow"

# R6-2 (RP2): SIGTERM-immune send child must NOT wedge the wait past budget+grace:
# two-stage watchdog TERM -> KILL; the FATAL send-timeout verdict ALWAYS lands (rc 1).
INSTR=$(instr_for r6kill); ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
swap_node_to "$BIN/term-ignore-node" real
T0=$(date +%s)
SEND_TIMEOUT_SECS=1 SEND_KILL_GRACE_SECS=1 SET_CONFIRM_POLL_N=2 SET_CONFIRM_POLL_SECS=0 \
  FK_READ_TEXT='baseline tail' run_cc "$S" status
T1=$(date +%s)
restore_node real
assert "r62_term_immune_timeout_exit1" 1 "$RC" "$OUT"
assert_contains "r62_timeout_message" "FATAL: send exceeded 1s (SEND_TIMEOUT_SECS)" "$OUT"
assert "r62_bounded_within_grace" 0 \
  "$([ $((T1 - T0)) -le 8 ] && echo 0 || echo 1)" "elapsed=$((T1 - T0))s must be <= budget 1 + grace 1 + slack (pre-fix: wedged 17s+, rc=0)"
# regression guard for the NORMAL timeout path (TERM-killable child, existing behavior)
INSTR=$(instr_for r6hang); ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
swap_node_to "$BIN/hang-exec-node" bak
sed -i '' "s|CHAT_SEND_JS='.*'|CHAT_SEND_JS='$HANG_NODE'|" "$S/campaign-chat.env"
SEND_TIMEOUT_SECS=1 run_cc "$S" stop
restore_node bak
assert "r62_term_killable_still_timeout" 1 "$RC" "$OUT"
assert_contains "r62_term_killable_message" "send exceeded" "$OUT"

# R6-3 (RP3): pause poll aborts exit 2 on the FIRST failed durable read (inline capture
# re-check in confirm) — pre-fix the $( ) subshell swallowed exit 2 -> budget burn -> rc 1.
INSTR=$(instr_for r6pause); ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
PLOG="$ROOT/r6pausepolls"; rm -f "$PLOG"
SET_CONFIRM_POLL_N=3 SET_CONFIRM_POLL_SECS=0 FK_POLL_LOG="$PLOG" FK_DB="$FXSTATE" \
  FK_DROP_TABLE_AFTER=2 FK_READ_TEXT='⏸ Loop paused' run_cc "$S" pause
assert "r63_pause_poll_fault_exit2" 2 "$RC" "$OUT"
assert_contains "r63_pause_poll_message" "durable read failed (pause poll)" "$OUT"
assert "r63_pause_poll_aborts_first_failure" "2" \
  "$(wc -l < "$PLOG" | tr -d ' ')" "1 baseline + 1 poll: abort on the FIRST failed read (pre-fix burned the full budget)"
# cheap resume mirror: same inline re-check, same contract
INSTR=$(instr_for r6resume)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
FK_DB="$FXSTATE" FK_DROP_TABLE_AFTER=2 SET_CONFIRM_POLL_N=3 SET_CONFIRM_POLL_SECS=0 \
  FK_READ_TEXT='▶ Loop resumed' run_cc "$S" resume
assert "r63_resume_poll_fault_exit2" 2 "$RC" "$OUT"
assert_contains "r63_resume_poll_message" "durable read failed (resume poll)" "$OUT"

# R6-4 (RP4): a PRESENT durable row that is unparseable, or json-legal with a status that
# is not exactly active|paused (e.g. 42), must refuse exit 2 BEFORE any node invocation.
new_fixture 'not-json{{{' ""
LOG="$ROOT/r64a"; rm -f "$LOG"
SET_CONFIRM_POLL_N=2 SET_CONFIRM_POLL_SECS=0 FK_NODE_LOG="$LOG" FK_READ_TEXT='whatever' run_cc "$S" pause
assert "r64_parsefail_row_exit2_presend" 2 "$RC" "$OUT"
assert_contains "r64_parsefail_message_names_key" "malformed durable row for loop:local-abc" "$OUT"
assert "r64_parsefail_no_send" 1 "$(send_logged "$LOG")" "refusal must precede the node invocation"
new_fixture '{"prompt": "x", "status": 42, "mode": "interval", "interval_seconds": 60.0}' ""
LOG="$ROOT/r64b"; rm -f "$LOG"
SET_CONFIRM_POLL_N=2 SET_CONFIRM_POLL_SECS=0 FK_NODE_LOG="$LOG" FK_READ_TEXT='whatever' run_cc "$S" pause
assert "r64_wrongtyped_status_exit2_presend" 2 "$RC" "$OUT"
assert_contains "r64_wrongtyped_message_names_key" "malformed durable row for loop:local-abc" "$OUT"
assert "r64_wrongtyped_no_send" 1 "$(send_logged "$LOG")" "status 42 is not a row class — refuse before send"

echo "== r7 =="

# --- r7 M3 (verdict L1188): cleared legal-set contract coverage. The wire WRITES status="cleared"
# (loops.py clear_loop, audit-preserving); row_state maps it to absent. Three load-bearing paths.
LOOP_CLEARED_60="{\"prompt\": \"Run the ACD watch-shift: read INSTR_PLACEHOLDER${WIRE_SUFFIX}\", \"status\": \"cleared\", \"mode\": \"interval\", \"interval_seconds\": 60.0}"

# (a) repeat stop vs a CLEARED loop row: cleared == absent (nothing to stop) -> the R6-1 ALREADY/
#     no-send path; must NOT reach the native send (whose fall-through would clear the legacy).
INSTR=$(instr_for r7m3a)
ROW=${LOOP_CLEARED_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
LOG="$ROOT/r7m3alog"; rm -f "$LOG"
SET_CONFIRM_POLL_N=2 SET_CONFIRM_POLL_SECS=0 FK_NODE_LOG="$LOG" FK_READ_TEXT='baseline tail' run_cc "$S" stop
assert "r7m3a_cleared_stop_already_exit0" 0 "$RC" "$OUT"
assert_contains "r7m3a_cleared_stop_already_line" "ALREADY: no active loop" "$OUT"
assert "r7m3a_cleared_stop_no_send" 1 "$(send_logged "$LOG")" "cleared row == nothing to stop: no /loop stop may reach the wire"
LEFT=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'$.status') FROM state_meta WHERE key='loop:local-abc';")
assert "r7m3a_cleared_row_kept" "cleared" "$LEFT" "cleared row is audit state — stop must not touch it"

# (b) set vs a CLEARED loop row: NOT foreign-refused (cleared = the wire-written post-stop shape;
#     re-arm over it is the normal path). The set must SEND and confirm against the fresh active
#     row (FK_MUTATE_DB emulates the gateway writing active after the send).
INSTR=$(instr_for r7m3b)
ROW=${LOOP_CLEARED_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
LOG="$ROOT/r7m3blog"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|status|active" \
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' run_cc "$S" set "$INSTR" 1m
assert "r7m3b_cleared_set_not_refused" 0 "$RC" "$OUT"
assert "r7m3b_cleared_set_send_happened" 0 "$(send_logged "$LOG")" "re-arm over a cleared row must send"
ST=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'$.status') FROM state_meta WHERE key='loop:local-abc';")
assert "r7m3b_cleared_set_row_active" "active" "$ST" "set must land active on the re-armed row"

# (c) pause vs CLEARED loop row + ACTIVE legacy heartbeat: the tiebreak must fall to the heartbeat
#     row (cleared loop == absent); the pause lands on the LEGACY row (flips to paused) and never
#     touches the cleared loop row.
INSTR=$(instr_for r7m3c)
ROW=${LOOP_CLEARED_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" "$HB_ACTIVE_60"
FK_DB="$FXSTATE" FK_MUTATE_DB="heartbeat:local-abc|status|paused" \
FK_READ_TEXT='⏸ Loop paused: legacy' run_cc "$S" pause
assert "r7m3c_cleared_loop_pause_legacy_ok" 0 "$RC" "$OUT"
HBS=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'$.status') FROM state_meta WHERE key='heartbeat:local-abc';")
assert "r7m3c_legacy_flipped_paused" "paused" "$HBS" "tiebreak must fall to the heartbeat row and pause it"
LPS=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'$.status') FROM state_meta WHERE key='loop:local-abc';")
assert "r7m3c_cleared_loop_untouched" "cleared" "$LPS" "pause must never rewrite the cleared loop row"

# --- r7 M2 (verdict L201): non-numeric watchdog knobs are FATAL exit 2 BEFORE any send — an
# invalid knob can never silently disarm the send timeout. Bare positive decimals stay legal.
new_fixture "${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$(instr_for r7m2a)}" ""
LOG="$ROOT/r7m2log"; rm -f "$LOG"
SEND_TIMEOUT_SECS='60s' SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 FK_NODE_LOG="$LOG" FK_READ_TEXT='x' run_cc "$S" status
assert "r7m2_suffix_timeout_rejected" 2 "$RC" "$OUT"
assert_contains "r7m2_suffix_message_names_knob" "SEND_TIMEOUT_SECS must be a bare positive decimal, got '60s'" "$OUT"
assert "r7m2_suffix_no_send" 1 "$(send_logged "$LOG")" "the refusal must precede the node invocation"
new_fixture "${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$(instr_for r7m2b)}" ""
LOG="$ROOT/r7m2blog"; rm -f "$LOG"
SEND_KILL_GRACE_SECS='-1' SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 FK_NODE_LOG="$LOG" FK_READ_TEXT='x' run_cc "$S" status
assert "r7m2_negative_grace_rejected" 2 "$RC" "$OUT"
assert_contains "r7m2_negative_message_names_knob" "SEND_KILL_GRACE_SECS must be a bare positive decimal, got '-1'" "$OUT"
assert "r7m2_negative_no_send" 1 "$(send_logged "$LOG")"
new_fixture "${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$(instr_for r7m2c)}" ""
LOG="$ROOT/r7m2clog"; rm -f "$LOG"
SEND_TIMEOUT_SECS='0' SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 FK_NODE_LOG="$LOG" FK_READ_TEXT='x' run_cc "$S" status
assert "r7m2_zero_timeout_rejected" 2 "$RC" "$OUT"
assert_contains "r7m2_zero_message_names_knob" "SEND_TIMEOUT_SECS must be a bare positive decimal, got '0'" "$OUT"
assert "r7m2_zero_no_send" 1 "$(send_logged "$LOG")" "timeout 0 would disable the watchdog — never legal"
# positive control: valid DECIMAL knobs still work (0.5s timeout fires against the hang stub)
INSTR=$(instr_for r7m2pos); ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
swap_node_to "$BIN/hang-exec-node" bak7
sed -i '' "s|CHAT_SEND_JS='.*'|CHAT_SEND_JS='$HANG_NODE'|" "$S/campaign-chat.env"
SEND_TIMEOUT_SECS=0.5 SEND_KILL_GRACE_SECS=0.5 run_cc "$S" stop
restore_node bak7
assert "r7m2_decimal_timeout_still_fires" 1 "$RC" "$OUT"
assert_contains "r7m2_decimal_message" "send exceeded 0.5s (SEND_TIMEOUT_SECS)" "$OUT"
# the prefixed knobs persist on run_cc calls (forward-everything contract) — reset for the M1 test
SEND_TIMEOUT_SECS="" SEND_KILL_GRACE_SECS="" FK_DB="" FK_DEL_LOOP_AFTER="" FK_MUTATE_DB="" FK_READ_TEXT=""

# --- r7 M1 + r8 RB1/RB2/L1298: single-flight lock. Two overlapping stops: the second must exit 2
# naming the held lock WITHOUT sending, while the first holds the lock through its confirmation
# poll; the paused legacy heartbeat survives; the lock releases for the next invocation.
# L1298: NO blind sleep — wait until FK_POLL_LOG shows the first controller's first POLL round
# (line 1 = baseline read, line 2 = poll round 1), THEN start the second invocation.
HB_PAUSED='{"prompt": "p", "status": "paused", "interval_seconds": 60}'
INSTR=$(instr_for r7m1); ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" "$HB_PAUSED"
LOG="$ROOT/r7m1nodelog"; PLOG="$ROOT/r7m1polllog"; rm -f "$LOG" "$PLOG"
# Launched DIRECTLY (not run_cc): run_cc sets RC/OUT in the background SUBSHELL where the test
# shell can't read them; knobs ride prefix assignments (forward-everything contract keeps
# run_cc-only vars ""-cleared here).
SET_CONFIRM_POLL_N=6 SET_CONFIRM_POLL_SECS=2 FK_NODE_LOG="$LOG" FK_POLL_LOG="$PLOG" FK_DB="$FXSTATE" \
FK_DEL_LOOP_AFTER=2 FK_READ_TEXT='poll tick (no stop marker)' SEND_TIMEOUT_SECS="" SEND_KILL_GRACE_SECS="" \
FK_MUTATE_DB="" FK_FIRST_TEXT="" FK_SHOW_RUNTIME="" FK_FLIP_BACK_AT="" \
  "$CC" "$S" stop >"$ROOT/r7m1first.log" 2>&1 &
M1FIRST=$!
M1_T0=$SECONDS
until [ "$(wc -l < "$PLOG" 2>/dev/null | tr -d ' ')" -ge 2 ] || [ $((SECONDS - M1_T0)) -ge 30 ]; do sleep 0.2; done
[ "$(wc -l < "$PLOG" 2>/dev/null | tr -d ' ')" -ge 2 ] || { echo "FAIL r7m1_poll_sync: first never entered poll"; FAIL=$((FAIL+1)); }
OUT2=$("$CC" "$S" stop 2>&1); RC2=$?
wait "$M1FIRST"; M1FIRST_RC=$?
M1OUT=$(cat "$ROOT/r7m1first.log")
# the first holds the lock THROUGH its poll (row deleted at read 2, but the tail never shows a
# stop marker -> no candidate -> not-confirmed rc 1 after the budget): a live holder, by design
assert "r7m1_first_held_lock_through_poll" 1 "$M1FIRST_RC" "$M1OUT"
assert "r7m1_second_exit2" 2 "$RC2" "$OUT2"
assert_contains "r7m1_second_message" "another controller invocation holds" "$OUT2"
assert "r7m1_exactly_one_stop_send" 0 "$(( $(grep -c '/loop stop' "$LOG" || true) - 1 ))" "the loser must never send: exactly ONE /loop stop line total"
HBS=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'$.status') FROM state_meta WHERE key='heartbeat:local-abc';")
assert "r7m1_paused_legacy_survives" "paused" "$HBS" "double-send would fall through and CLEAR the paused legacy"
OUT3=$("$CC" "$S" status 2>&1); RC3=$?
grep -q "another controller invocation" <<<"$OUT3" && { assert "r7m1_lock_released" 0 1 "stale lock after first exited"; } || assert "r7m1_lock_released" 0 0

# --- r8 RB1: ambient CONTROLLER_LOCKED=1 must be INERT (r7 gate variable GONE); and a fake
# CONTROLLER_LOCK_FD must FAIL inode authentication (FATAL exit 2) — neither may bypass the lock.
new_fixture "${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$(instr_for r8rb1)}" ""
LOGR8="$ROOT/r8rb1log"; PLOGR8="$ROOT/r8rb1polllog"; rm -f "$LOGR8" "$PLOGR8"
# L1322: marker sync — wait until the holder's POLL round is observable (>= 2 FK_POLL_LOG lines,
# bounded), no blind sleep.
FK_DEL_LOOP_AFTER="" SET_CONFIRM_POLL_N=2 SET_CONFIRM_POLL_SECS=3 FK_NODE_LOG="$LOGR8" FK_POLL_LOG="$PLOGR8" \
FK_READ_TEXT='still running' CONTROLLER_LOCKED=1 run_cc "$S" stop &
RB1BG=$!
RB1_T0=$SECONDS
until [ "$(wc -l < "$PLOGR8" 2>/dev/null | tr -d ' ')" -ge 2 ] || [ $((SECONDS - RB1_T0)) -ge 30 ]; do sleep 0.2; done
[ "$(wc -l < "$PLOGR8" 2>/dev/null | tr -d ' ')" -ge 2 ] || { echo "FAIL r8rb1_poll_sync: holder never entered poll"; FAIL=$((FAIL+1)); }
OUTF=$(CONTROLLER_LOCKED=1 FK_NODE_LOG="$LOGR8" SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 "$CC" "$S" stop 2>&1); RCF=$?
OUTG=$(CONTROLLER_LOCK_FD=2 "$CC" "$S" stop 2>&1); RCG=$?
wait "$RB1BG"
assert "r8rb1_ambient_locked_inert" 2 "$RCF" "$OUTF"  # LOCKED=1 is no longer the gate var -> still single-flight
assert_contains "r8rb1_ambient_locked_msg" "another controller invocation holds" "$OUTF"
assert "r8rb1_fake_fd_rejected" 2 "$RCG" "$OUTG"
assert_contains "r8rb1_fake_fd_msg" "does not hold the lock (ambient fake fd)" "$OUTG"
assert "r8rb1_single_send_total" 1 "$(grep -c '/loop stop' "$LOGR8" || true)" "exactly the bg holder's send"

# --- r8 RB2: TERM to the controller pid kills the RUN that holds the lock (in-process exec —
# the pid IS the lock holder). After the TERM the lock must be re-acquirable and the follow-up
# stop must take the ALREADY/no-send path (loop row already deleted; legacy row preserved).
INSTR=$(instr_for r8rb2); ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" "$HB_PAUSED"
LOG2="$ROOT/r8rb2nodelog"; PLOG2="$ROOT/r8rb2polllog"; rm -f "$LOG2" "$PLOG2"
SET_CONFIRM_POLL_N=12 SET_CONFIRM_POLL_SECS=2 FK_NODE_LOG="$LOG2" FK_POLL_LOG="$PLOG2" FK_DB="$FXSTATE" \
FK_DEL_LOOP_AFTER=2 FK_READ_TEXT='poll tick (no stop marker)' SEND_TIMEOUT_SECS="" SEND_KILL_GRACE_SECS="" \
FK_MUTATE_DB="" FK_FIRST_TEXT="" FK_SHOW_RUNTIME="" FK_FLIP_BACK_AT="" \
  "$CC" "$S" stop >"$ROOT/r8rb2first.log" 2>&1 &
RB2=$!
RB2_T0=$SECONDS
until [ "$(wc -l < "$PLOG2" 2>/dev/null | tr -d ' ')" -ge 2 ] || [ $((SECONDS - RB2_T0)) -ge 30 ]; do sleep 0.2; done
[ "$(wc -l < "$PLOG2" 2>/dev/null | tr -d ' ')" -ge 2 ] || { echo "FAIL r8rb2_poll_sync: first never entered poll"; FAIL=$((FAIL+1)); }
# L1461: assert TERM cleanliness WITHOUT depending on bash TERM/EXIT-trap rc semantics: bash
# 4.x/5.x differ on whether a TERM-killed script reports 143 or a trap-modified status. Assert
# the OBSERVABLE state — the process is GONE (kill -0 fails) — and accept any exit status.
kill -TERM "$RB2" 2>/dev/null; wait "$RB2" 2>/dev/null; RB2_RC=$?
if kill -0 "$RB2" 2>/dev/null; then
  assert "r8rb2_term_kills_run" 0 1 "controller still alive after TERM (run must die with its lock)"
else
  assert "r8rb2_term_kills_run" 0 0 "controller gone after TERM (exit status $RB2_RC; rc semantics vary by bash version)"
fi
# L1349: TERM only after the fake's DELETE is committed (>= 2 poll-log lines = the delete round
# already ran — the fake deletes BEFORE answering read 2), and the follow-up probes only after
# the lock release is observable (bounded marker wait on a fresh acquire succeeding), no fixed sleep.
R_T0=$SECONDS
until ! grep -q "another controller invocation" <<<"$("$CC" "$S" status 2>&1)" || [ $((SECONDS - R_T0)) -ge 15 ]; do sleep 0.2; done
OUTR=$("$CC" "$S" status 2>&1); RCR=$?
grep -q "another controller invocation" <<<"$OUTR" && { assert "r8rb2_lock_reacquirable" 0 1 "lock NOT released after TERM"; } || assert "r8rb2_lock_reacquirable" 0 0
OUTA=$("$CC" "$S" stop 2>&1); RCA=$?
assert "r8rb2_followup_already_nosend" 0 "$RCA" "$OUTA"
assert_contains "r8rb2_followup_already_line" "ALREADY: no active loop" "$OUTA"
assert "r8rb2_followup_no_new_send" 0 "$(( $(grep -c '/loop stop' "$LOG2" || true) - 1 ))" "post-TERM stop must NOT send again"
HBS=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'$.status') FROM state_meta WHERE key='heartbeat:local-abc';")
assert "r8rb2_legacy_preserved" "paused" "$HBS" "the paused legacy must survive the TERM + follow-up stop"

# --- r8 L206 (RC1): '5\60' passes awk -v as "50" but sleep sees the RAW string -> watchdog
# disarmed. Pure-bash validation on the RAW string rejects it pre-send, naming the knob.
INSTR=$(instr_for r8l206a); ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
LOG3="$ROOT/r8l206log"; rm -f "$LOG3"
SEND_TIMEOUT_SECS='5\60' SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 FK_NODE_LOG="$LOG3" FK_READ_TEXT='x' run_cc "$S" stop
assert "r8l206_escape_knob_rejected" 2 "$RC" "$OUT"
assert_contains "r8l206_escape_message_names_knob" "SEND_TIMEOUT_SECS must be a bare positive decimal, got '5\\60'" "$OUT"
assert "r8l206_escape_no_send" 1 "$(send_logged "$LOG3")" "the raw value must be refused BEFORE the node invocation"
# valid '0.5' end-to-end (timeout fires against the hang stub) — validator must see what sleep sees
INSTR=$(instr_for r8l206b); ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
swap_node_to "$BIN/hang-exec-node" bak8
sed -i '' "s|CHAT_SEND_JS='.*'|CHAT_SEND_JS='$HANG_NODE'|" "$S/campaign-chat.env"
SEND_TIMEOUT_SECS=0.5 SEND_KILL_GRACE_SECS=0.5 run_cc "$S" stop
restore_node bak8
assert "r8l206_valid_decimal_fires" 1 "$RC" "$OUT"
assert_contains "r8l206_valid_decimal_message" "send exceeded 0.5s (SEND_TIMEOUT_SECS)" "$OUT"

echo "== r9 =="

# --- r9/r10 RH1 (canonical repro scenario, r10 revision): an ambient CONTROLLER_LOCK_FD whose
# fd is OPEN on the lockfile but holds NO flock must be REFUSED by the flock-proof gate. Both
# tests use the CONCURRENT fd-42 shape (r9_repro_canonical.py template): holder alive in its
# confirmation poll (FK_POLL_LOG >= 2 lines marker), second stop via a wrapper that opens fd 42
# WITHOUT flock and exports CONTROLLER_LOCK_FD=42. Assertions: second exits 2 with the
# "does not hold the lock" FATAL, EXACTLY ONE `/loop stop` send, paused legacy heartbeat row
# unchanged (durable assert on status + interval_seconds).
HB_PAUSED='{"prompt": "p", "status": "paused", "interval_seconds": 60}'
INSTR=$(instr_for r10rh1a); ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" "$HB_PAUSED"
LOGA="$ROOT/r10rh1a"; PLOGA="$ROOT/r10rh1apoll"; rm -f "$LOGA" "$PLOGA"
SET_CONFIRM_POLL_N=12 SET_CONFIRM_POLL_SECS=2 FK_NODE_LOG="$LOGA" FK_POLL_LOG="$PLOGA" FK_DB="$FXSTATE" \
FK_READ_TEXT='still running' SEND_TIMEOUT_SECS="" SEND_KILL_GRACE_SECS="" \
FK_MUTATE_DB="" FK_DEL_LOOP_AFTER="" FK_FIRST_TEXT="" FK_SHOW_RUNTIME="" FK_FLIP_BACK_AT="" \
  "$CC" "$S" stop >/dev/null 2>&1 &
RH1=$!
RH1_T0=$SECONDS
until [ "$(wc -l < "$PLOGA" 2>/dev/null | tr -d ' ')" -ge 2 ] || [ $((SECONDS - RH1_T0)) -ge 30 ]; do sleep 0.2; done
[ "$(wc -l < "$PLOGA" 2>/dev/null | tr -d ' ')" -ge 2 ] || { echo "FAIL r10rh1a_sync: holder never entered poll"; FAIL=$((FAIL+1)); }
# the wrapper seeds ITS OWN pid as the lockfile claim (exec preserves it -> the controller's
# $$) — inode+claim checks alone would PASS the fake; ONLY the flock-proof can refuse it (the
# mutation check proves this test discriminates the flock-proof specifically).
OUTF=$(FK_NODE_LOG="$LOGA" CONTROLLER_LOCK_FD=42 /bin/bash -c "echo \$\$ > '$S/controller.lock'; exec 42<'$S/controller.lock'; export CONTROLLER_LOCK_FD=42; exec '$CC' '$S' stop" 2>&1); RCF=$?
wait "$RH1"
assert "r10rh1a_fakefd_liveholder_refused" 2 "$RCF" "$OUTF"
assert_contains "r10rh1a_fakefd_flockproof_message" "does not hold the lock" "$OUTF"
assert "r10rh1a_exactly_one_send" 1 "$(grep -c '/loop stop' "$LOGA" || true)" "the fake fd must never produce a second native stop"
HBS=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'$.status'), json_extract(value,'$.interval_seconds') FROM state_meta WHERE key='heartbeat:local-abc';")
assert "r10rh1a_legacy_intact" "paused|60" "$HBS" "the unlocked second would fall through and CLEAR the paused legacy"

# (b) dead holder: fd open-but-unlocked AFTER the holder exited (CONTROLLER_LOCK_FD set) — the
# flock-proof must still refuse: the fresh-open probe acquires trivially (nobody holds), proving
# the inherited fd does NOT hold the lock.
INSTR=$(instr_for r10rh1b); ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
LOGB="$ROOT/r10rh1b"; rm -f "$LOGB"
SET_CONFIRM_POLL_N=2 SET_CONFIRM_POLL_SECS=1 FK_NODE_LOG="$LOGB" FK_READ_TEXT='still running' run_cc "$S" stop
assert "r10rh1b_first_stop_rc" 1 "$RC" "$OUT"  # poll budget burn (tail never shows a stop marker) — the row stays, holder exits
OUTG=$(FK_NODE_LOG="$LOGB" CONTROLLER_LOCK_FD=42 /bin/bash -c "echo \$\$ > '$S/controller.lock'; exec 42<'$S/controller.lock'; export CONTROLLER_LOCK_FD=42; exec '$CC' '$S' stop" 2>&1); RCG=$?
assert "r10rh1b_fakefd_deadholder_refused" 2 "$RCG" "$OUTG"
assert_contains "r10rh1b_fakefd_flockproof_message" "does not hold the lock" "$OUTG"
assert "r10rh1b_exactly_one_send" 1 "$(grep -c '/loop stop' "$LOGB" || true)" "fd open-but-unlocked proves nothing: the second must not send"

# --- r9 RL48: lockfile deleted+recreated while the first sits in its confirmation poll.
# The side-car .claim names the live holder pid on the OLD inode -> the second must exit 2
# (never a successful acquire on a fresh inode), exactly one send, legacy intact.
INSTR=$(instr_for r9rl48); ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" "$HB_PAUSED"
LOGC="$ROOT/r9rl48"; PLOGC="$ROOT/r9rl48poll"; rm -f "$LOGC" "$PLOGC"
SET_CONFIRM_POLL_N=12 SET_CONFIRM_POLL_SECS=2 FK_NODE_LOG="$LOGC" FK_POLL_LOG="$PLOGC" FK_DB="$FXSTATE" \
FK_READ_TEXT='still running' SEND_TIMEOUT_SECS="" SEND_KILL_GRACE_SECS="" \
FK_MUTATE_DB="" FK_DEL_LOOP_AFTER="" FK_FIRST_TEXT="" FK_SHOW_RUNTIME="" FK_FLIP_BACK_AT="" \
  "$CC" "$S" stop >/dev/null 2>&1 &
RL48=$!
RL_T0=$SECONDS
until [ "$(wc -l < "$PLOGC" 2>/dev/null | tr -d ' ')" -ge 2 ] || [ $((SECONDS - RL_T0)) -ge 30 ]; do sleep 0.2; done
[ "$(wc -l < "$PLOGC" 2>/dev/null | tr -d ' ')" -ge 2 ] || { echo "FAIL r9rl48_sync: holder never entered poll"; FAIL=$((FAIL+1)); }
rm -f "$S/controller.lock"
OUTR=$(SET_CONFIRM_POLL_N=2 SET_CONFIRM_POLL_SECS=1 FK_NODE_LOG="$LOGC" FK_READ_TEXT='still running' "$CC" "$S" stop 2>&1); RCR=$?
kill "$RL48" 2>/dev/null; wait "$RL48" 2>/dev/null
assert "r9rl48_replaced_lockfile_refused" 2 "$RCR" "$OUTR"
assert_contains "r9rl48_message_names_replacement" "was replaced while live holder" "$OUTR"
assert "r9rl48_exactly_one_send" 1 "$(grep -c '/loop stop' "$LOGC" || true)" "the replaced lockfile must not admit a second unlocked invocation"
HBS=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'$.status') FROM state_meta WHERE key='heartbeat:local-abc';")
assert "r9rl48_legacy_intact" "paused" "$HBS"
# claim side-car cleaned up by the holder's EXIT trap
[ -e "$S/controller.lock.claim" ] && { assert "r9rl48_sidecar_cleaned" 0 1 "side-car left behind after holder exit"; } || assert "r9rl48_sidecar_cleaned" 0 0

echo "== r10 =="

# --- r10 T2 (M-L55): claim-liveness EPERM. The suite's non-root harness cannot signal PID 1
# (launchd) -> os.kill(1, 0) raises PermissionError. A .claim side-car naming PID 1 on a
# different inode than the lockfile must REFUSE the acquire (live foreign holder), rc 2,
# naming the live pid. Pre-T2 the PermissionError mapped to dead -> take-over (rc 0).
INSTR=$(instr_for r10t2); ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
echo "1" > "$S/controller.lock"; echo "1" > "$S/controller.lock.claim"
SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 FK_READ_TEXT='x' run_cc "$S" stop  # globals RC/OUT (run_cc's own status is its last assignment, not the controller's)
assert "r10t2_eperm_claim_refused" 2 "$RC" "$OUT"
assert_contains "r10t2_names_live_pid" "live holder pid 1" "$OUT"


echo
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
