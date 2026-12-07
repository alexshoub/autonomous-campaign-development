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
SLEEP_PID=""
ensure_live_pid() {
  if [ -z "$SLEEP_PID" ] || ! kill -0 "$SLEEP_PID" 2>/dev/null; then
    sleep 3600 </dev/null >/dev/null 2>&1 & SLEEP_PID=$!
  fi
}
cleanup() {
  [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null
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
#   FK_DEL_LOOP      when set: on each read, DELETE the loop:local-abc row (the
#                    gateway's durable write after `/loop stop` — row goes absent).
#   FK_POLL_LOG      when set: append one line per controller read to that file
#                    (poll-budget regression: counts how many polls actually ran).
FAKE_ORCA="$BIN/orca"
cat > "$FAKE_ORCA" <<'FAKE'
#!/bin/bash
case "$*" in
  *"agent show"*)
    printf '{"result": {"_meta": {"runtimeId": "%s"}}}\n' "${FK_SHOW_RUNTIME:-rid-test}";;
  *"agent read"*)
    printf '%s\n' "read" >> "${FK_POLL_LOG:-/dev/null}"
    # FK_DEL_LOOP emulates the gateway's durable delete AFTER the send: it fires
    # from the SECOND read on (the first read = the controller's baseline still
    # sees the row).
    if [ -n "${FK_DEL_LOOP:-}" ] && [ -n "${FK_DB:-}" ] && [ -f "$ORCA_USER_DATA_PATH/.oneshot" ]; then
      sqlite3 "$FK_DB" "DELETE FROM state_meta WHERE key = 'loop:local-abc';" 2>/dev/null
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
    if [ -n "${FK_READ_TEXT:-}" ] && [ ! -f "$ORCA_USER_DATA_PATH/.oneshot" ]; then
      : > "$ORCA_USER_DATA_PATH/.oneshot"
      printf '{"result": {"entries": [{"text": "%s"}]}}\n' "${FK_FIRST_TEXT:-baseline tail}"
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

export PATH="$BIN:$PATH"

OUT=""; RC=""; FXSTATE=""; S=""; FKSTATE_SNAPSHOT=""

run_cc() {  # run_cc <served> <args...> -> sets globals RC (exit code) and OUT (output).
  # Env assignments prefixed on the run_cc CALL (FK_READ_TEXT, FK_NODE_LOG,
  # SET_CONFIRM_POLL_N/SECS) land in this function's environment and propagate
  # through the $() into the controller subprocess.
  local served="$1"; shift
  OUT=$(SET_CONFIRM_POLL_N="${SET_CONFIRM_POLL_N:-2}" SET_CONFIRM_POLL_SECS="${SET_CONFIRM_POLL_SECS:-1}" \
    "$CC" "$served" "$@" 2>&1)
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

# durable row JSON templates (float interval = loop rows; int = legacy heartbeat rows)
LOOP_ACTIVE_60='{"prompt": "Run the ACD watch-shift: read INSTR_PLACEHOLDER and follow it exactly", "status": "active", "mode": "interval", "interval_seconds": 60.0}'
LOOP_ACTIVE_1800='{"prompt": "Run the ACD watch-shift: read INSTR_PLACEHOLDER and follow it exactly", "status": "active", "mode": "interval", "interval_seconds": 1800.0}'
LOOP_PAUSED_60='{"prompt": "Run the ACD watch-shift: read INSTR_PLACEHOLDER and follow it exactly", "status": "paused", "mode": "interval", "interval_seconds": 60.0}'
HB_ACTIVE_1800='{"prompt": "Run the ACD watch-shift: read HB_INSTR and follow it exactly", "status": "active", "interval_seconds": 1800}'
HB_ACTIVE_60='{"prompt": "Run the ACD watch-shift: read HB_INSTR and follow it exactly", "status": "active", "interval_seconds": 60}'

instr_for() {  # fresh instruction file; echoes path
  local f="$ROOT/instr-$1.md"; printf 'watch the thing\n' > "$f"; printf '%s' "$f"
}

send_logged() { [ -s "$1" ] && echo 0 || echo 1; }  # 1 = nothing logged (no send)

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
FK_MUTATE_DB="loop:local-abc|prompt|Run the ACD watch-shift: read $INSTR and follow it exactly" \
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
FK_DB="$FXSTATE" FK_DEL_LOOP=1 FK_READ_TEXT='✓ Loop stopped.' run_cc "$S" stop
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
# signals required; FK_DEL_LOOP fires on reads but the tail stays baseline)
INSTR=$(instr_for stopdur)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
FK_DB="$FXSTATE" FK_DEL_LOOP=1 run_cc "$S" stop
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
FK_DB="$FXSTATE" FK_DEL_LOOP=1 FK_READ_TEXT='No active loop.' run_cc "$S" stop
assert "stop_already_ok" 0 "$RC" "$OUT"
assert_contains "stop_already_output" "ALREADY" "$OUT"

# HIGH-2 regression: NOTHING matches -> the unconfirmed path must consume the
# FULL budget (the pre-fix errexit abort gave up after ONE poll) and then exit 1
# with the FATAL message. Poll count comes from the fake CLI's poll log.
INSTR=$(instr_for stopf)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
PLOG="$ROOT/stoppolls"; rm -f "$PLOG"
FK_POLL_LOG="$PLOG" FK_READ_TEXT='still running' run_cc "$S" stop
assert "stop_unconfirmed_exit1" 1 "$RC" "$OUT"
assert_contains "stop_unconfirmed_message" "FATAL: stop not confirmed within budget" "$OUT"
# poll log: EVERY `agent read` logs a line — 1 baseline + POLL_N polls
assert "stop_unconfirmed_full_budget" "3" \
  "$(wc -l < "$PLOG" | tr -d ' ')" "1 baseline read + 2 polls (POLL_N=2): errexit abort after ONE poll is the bug"
assert "stop_unconfirmed_elapsed" 0 \
  "$([ "$(wc -l < "$PLOG" | tr -d ' ')" -ge 3 ] && echo 0 || echo 1)" "budget consumed"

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
# flattened eww line exactly as macOS emits it; value contains a space
echo "provider-exec --x y ORCA_USER_DATA_PATH=$RDIR/spaced profile OTHER_ENV=1"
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
assert_contains "wrapper_warning_mentions_placeholder" "@OVERLAY_PATH@" "$WLOG"
assert_contains "wrapper_warning_on_stderr_nonfatal" "ARGS: [--model] [m] [--no-extensions]" "$WLOG"

echo
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
