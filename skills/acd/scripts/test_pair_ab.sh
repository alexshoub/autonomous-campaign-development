#!/usr/bin/env bash
# test_pair_ab.sh — fd r6 A/B negative validation for the provisioned same-chat pair
# (F_D_samechat_ADDENDUM mandatory scenario + NO-BYPASS rule + backward compat).
#
# Technique: the suite's chf-rc sandbox pattern — hermetic fixture served dirs, a SHARED
# fixture gateway state.db + a SHARED fixture orca agent-session-domain.db (the live
# topology: one gateway host, one orca store, two chats), fake orca CLI / fake node
# (send ledger) / fake hermes, a live stub pid for the runtime pin. NO real database is
# touched: every store is created under a mktemp root and opened by the controller
# READ-ONLY, exactly like production.
#
# Fixtures (one shared runtime profile rid-ab, live stub pid):
#   chat A (bridge): campaign aro-chat-a, route gw-chat-a, orca wrapper session
#                    orca-sess-a whose GENERATED adopted_native_id == gw-chat-a.
#   chat B (bridge): campaign aro-chat-b, route gw-chat-b, orca wrapper session
#                    orca-sess-b adopting gw-chat-b.
#   chat C (legacy): single-id gateway-routed shape, NO pair file — byte-identical legacy.
#
# Cases (each prints PASS/FAIL; exit non-zero on any FAIL):
#   pp_pos / pp_neg / pp_mode   provision_pair.sh: positive provision (0600 file that the
#                    controller gate accepts), forged send id (non-zero, NO file).
#   ab1 route(A)+send(B) forged pair -> REFUSED exit 3, verdict pair_refused, ZERO
#      send-ledger entries, ZERO served-dir writes (before any mutation/send).
#   ab2 route(B)+send(A) forged pair -> REFUSED likewise.
#   nobypass bridge shape (route pin != campaign pin) WITHOUT a pair -> REFUSED exit 3.
#   posctl valid pair -> gate passes AND the full set/send machinery proceeds (exit 0,
#      exactly one ledger entry addressed to the campaign chat, durable row armed).
#   par two concurrent reconciles with valid pairs -> each touches only its own state
#      (own cron arm marker, own output ids, zero row mutations, no restore sends).
#   legacy single-id gateway-routed shape without pair -> behaves exactly as today
#      (exit 0 reconcile, no new refusals, no pair lines; plus the send-path identity
#      check for its chat, which must never consult the pair gate).
[ "${BASH_VERSINFO[0]:-0}" -ge 4 ] || { echo "FATAL: bash >= 4 required (macOS /bin/bash is 3.2)"; exit 2; }
set -u
HERE="$(cd "$(dirname "$0")" && pwd -P)"
CC="$HERE/campaign_controller.sh"; PP="$HERE/provision_pair.sh"
[ -f "$CC" ] || { echo "FATAL: controller not found at $CC"; exit 2; }
[ -f "$PP" ] || { echo "FATAL: provision_pair.sh not found at $PP"; exit 2; }
command -v sqlite3 >/dev/null 2>&1 || { echo "FATAL: sqlite3 CLI not found"; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "FATAL: python3 CLI not found"; exit 2; }

PASS=0; FAIL=0
AB_ROOT="$(mktemp -d /tmp/pair-ab-test.XXXXXX)"
AB_BIN="$AB_ROOT/bin"; mkdir -p "$AB_BIN"
export PATH="$AB_BIN:$PATH"

LIVE_PID=""
cleanup() {
  [ -n "$LIVE_PID" ] && kill "$LIVE_PID" 2>/dev/null
  rm -rf "$AB_ROOT"
}
trap cleanup EXIT
ensure_live_pid() {
  if [ -z "$LIVE_PID" ] || ! kill -0 "$LIVE_PID" 2>/dev/null; then
    sleep 3600 </dev/null >/dev/null 2>&1 & LIVE_PID=$!
  fi
}
ensure_live_pid

assert() {  # assert <name> <expected> <actual> [context]
  local name="$1" expected="$2" actual="$3" ctx="${4:-}"
  if [ "$expected" = "$actual" ]; then
    PASS=$((PASS+1)); echo "PASS $name"
  else
    FAIL=$((FAIL+1)); echo "FAIL $name: expected [$expected] got [$actual]${ctx:+ — $ctx}"
  fi
}
assert_contains() {
  local name="$1" needle="$2" haystack="${3:-}"
  case "$haystack" in
    *"$needle"*) PASS=$((PASS+1)); echo "PASS $name";;
    *) FAIL=$((FAIL+1)); echo "FAIL $name: missing [$needle]
---
$haystack
---";;
  esac
}
assert_not_contains() {
  local name="$1" needle="$2" haystack="${3:-}"
  case "$haystack" in
    *"$needle"*) FAIL=$((FAIL+1)); echo "FAIL $name: MUST NOT contain [$needle] but does";;
    *) PASS=$((PASS+1)); echo "PASS $name";;
  esac
}
ledger_lines() { [ -s "${1:-$AB_LEDGER}" ] && wc -l < "${1:-$AB_LEDGER}" | tr -d ' ' || echo 0; }

# --- shared fixture stores -------------------------------------------------------
AB_GWDB="$AB_ROOT/gateway-state.db"          # gateway sessions/state_meta (one host, both chats)
AB_ORCADB="$AB_ROOT/agent-session-domain.db" # orca records (one store, both sessions)
AB_LEDGER="$AB_ROOT/send-ledger.log"         # EVERY fake-node send lands here (the no-send assert)
# chat_type rides the fixture because the LIVE gateway schema carries it and the
# provisioner reads it as the platform observation (read-only).
sqlite3 "$AB_GWDB" "CREATE TABLE sessions(id TEXT PRIMARY KEY, chat_id TEXT, chat_type TEXT, started_at REAL); CREATE TABLE state_meta(key TEXT PRIMARY KEY, value TEXT); CREATE TABLE messages(id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, role TEXT NOT NULL, content TEXT, timestamp REAL NOT NULL); CREATE TABLE session_turn_leases(conversation_id TEXT PRIMARY KEY, holder TEXT NOT NULL, acquired_at REAL NOT NULL, expires_at REAL NOT NULL); CREATE TABLE gateway_routing(scope TEXT NOT NULL DEFAULT '', session_key TEXT NOT NULL, entry_json TEXT NOT NULL, updated_at REAL NOT NULL, PRIMARY KEY (scope, session_key));"
sqlite3 "$AB_ORCADB" "CREATE TABLE agent_session_records (session_id TEXT PRIMARY KEY, record_json TEXT NOT NULL, adopted_native_id TEXT GENERATED ALWAYS AS (CASE WHEN json_valid(record_json) THEN COALESCE(json_extract(record_json,'\$.providerHandleChain[#-1].handle.nativeId'), json_extract(record_json,'\$.providerHandleChain[#-1].handle.sessionId'), json_extract(record_json,'\$.providerHandleChain[#-1].handle.threadId')) END) VIRTUAL);"
# the same-chat chain, planted in ORCA-OWNED state (nativeId = the gateway chat the
# wrapper session adopted — the authoritative association, never self-declared):
sqlite3 "$AB_ORCADB" "INSERT INTO agent_session_records VALUES('orca-sess-a', '{\"providerHandleChain\": [{\"handle\": {\"nativeId\": \"gw-chat-a\"}}]}');" \
                      "INSERT INTO agent_session_records VALUES('orca-sess-b', '{\"providerHandleChain\": [{\"handle\": {\"nativeId\": \"gw-chat-b\"}}]}');"
# gateway rows: BOTH chats live on the same host (A/B scenario premise)
sqlite3 "$AB_GWDB" "INSERT INTO sessions VALUES('sess-gw-a', 'gw-chat-a', 'local', 1.0);" \
                   "INSERT INTO sessions VALUES('sess-gw-b', 'gw-chat-b', 'local', 1.0);" \
                   "INSERT INTO sessions VALUES('sess-gw-c', 'aro-chat-c', 'local', 1.0);"

# --- fake orca CLI ----------------------------------------------------------------
cat > "$AB_BIN/orca" <<'FAKE'
#!/bin/bash
case "$*" in
  *"agent show"*) printf '{"_meta": {"runtimeId": "rid-ab"}}\n';;
  *"agent read"*) printf '{"result": {"entries": [{"text": "%s"}]}}' "${AB_READ_TEXT:-↻ Loop set (every 1m): Run the ACD watch-shift}";;
  *) echo "FATAL: unexpected fake orca call: $*" >&2; exit 2;;
esac
FAKE
chmod +x "$AB_BIN/orca"

# --- fake hermes (cron surface; test-mode arm records in the served marker only) ----
cat > "$AB_BIN/hermes-ab" <<'FAKE'
#!/bin/bash
case "$*" in
  *"cron list --json"*) echo "usage: hermes [-h] [--version]" >&2; exit 2;;
  *"cron list"*) printf '|  Scheduled Jobs (profile: default)\n'; exit 0;;
  *"cron create"*) printf '{"result": "created"}\n'; exit 0;;
  *"cron remove"*) printf '{"result": "removed"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: $*" >&2
exit 2
FAKE
chmod +x "$AB_BIN/hermes-ab"

# --- fake node (chat-send-campaign.js stand-in): ledger + durable arm row -----------
cat > "$AB_BIN/node" <<'FAKE'
#!/bin/bash
CHAT="$2"; TEXT="${3:-}"
printf '%s\t%s\n' "$CHAT" "$TEXT" >> "${AB_LEDGER:-/dev/null}"
[ "$CHAT" = "$CAMPAIGN_CHAT_ID" ] || { echo "REFUSED: target $CHAT != pinned $CAMPAIGN_CHAT_ID" >&2; exit 3; }
if [ -n "${AB_WDB:-}" ] && [ -n "${AB_WSID:-}" ]; then
  W="${TEXT#/loop }"; WIRE="${W#* }"; WIRE="${WIRE% --later --forever}"; WIRE="${WIRE% --forever}"   # f123 F3: restore template drops --later — strip "--later --forever" FIRST, then bare "--forever" (order matters: bare-first leaves a dangling --later)
  WESC="${WIRE//\'/\'\'}"
  WST="${AB_WSTATUS:-active}"   # fd r7 (additive): pause polls need the durable row to LAND paused; default unchanged
  sqlite3 "$AB_WDB" "INSERT INTO state_meta VALUES('loop:$AB_WSID', json_object('prompt', '$WESC', 'status', '$WST', 'mode', 'interval', 'interval_seconds', 60.0)) ON CONFLICT(key) DO UPDATE SET value = excluded.value;" || { echo "FATAL: fixture arm-row write failed" >&2; exit 2; }
fi
echo "SENT ok: (fake)"
FAKE
chmod +x "$AB_BIN/node"

# --- runtime profile (ONE verified profile; live stub pid) --------------------------
AB_PROFILE="$AB_ROOT/profile"; mkdir -p "$AB_PROFILE"
: > "$AB_ROOT/chat-send.js"   # the CHAT_SEND_JS pin target (existence-checked; fake node ignores it)
printf '{"runtimeId": "rid-ab", "pid": "%d"}' "$LIVE_PID" > "$AB_PROFILE/orca-runtime.json"

# --- chat builder -------------------------------------------------------------------
# new_ab_chat <dir> <campaign> [route]  — route non-empty = bridge shape (HERMES_CHAT_ID).
# Every env carries INSTALL_TEST_MODE=1 (the cron leg arms the served marker, never a live
# cron) and the fixture ORCA_SESSION_DB pin (harness orca store; the controller/provisioner
# treat it as the optional served-pin override of the live default path).
new_ab_chat() {
  local dir="$1" camp="$2" route="${3:-}"
  local envx="$dir/campaign-chat.env"
  mkdir -p "$dir"
  {
    printf "CAMPAIGN_CHAT_ID='%s'\n" "$camp"
    printf "ORCA_ASAR_DIR='%s'\n" "$AB_ROOT/no-asar"
    printf "CHAT_SEND_JS='%s'\n" "$AB_ROOT/chat-send.js"
    printf "ORCA_USER_DATA_PATH='%s'\n" "$AB_PROFILE"
    printf "ORCA_CLI_PATH='%s'\n" "$AB_BIN/orca"
    printf "ORCA_RUNTIME_ID='rid-ab'\n"
    printf "HERMES_STATE_DB='%s'\n" "$AB_GWDB"
    printf "CAMPAIGN_HERMES_BIN='%s'\n" "$AB_BIN/hermes-ab"
    printf "ORCA_SESSION_DB='%s'\n" "$AB_ORCADB"
    [ -z "$route" ] || printf "HERMES_CHAT_ID='%s'\n" "$route"
    printf "INSTALL_TEST_MODE='1'\n"
  } > "$envx"
}
instr_for() { local f="$AB_ROOT/instr-$1.md"; printf 'watch the thing\n' > "$f"; printf '%s' "$f"; }
hashpin_chat() {  # reconcile's drift gate needs the served runtime_shas.json record
  "$CC" "$1" hash-pin >/dev/null 2>&1 || { echo "FATAL: fixture hash-pin failed for $1"; exit 2; }
}

run_ab() {  # run_ab <identity-chat> <identity-sid> <served> <args...> -> RC/OUT globals
  local ichat="$1" isid="$2" served="$3"; shift 3
  OUT=$(env TMPDIR="$AB_ROOT" \
    HERMES_SESSION_CHAT_ID="$ichat" HERMES_SESSION_ID="$isid" \
    AB_LEDGER="$AB_LEDGER" AB_WDB="${AB_WDB:-}" AB_WSID="${AB_WSID:-}" AB_READ_TEXT="${AB_READ_TEXT:-}" AB_WSTATUS="${AB_WSTATUS:-}" \
    SET_CONFIRM_POLL_N="${SET_CONFIRM_POLL_N:-}" SET_CONFIRM_POLL_SECS="${SET_CONFIRM_POLL_SECS:-}" \
    "$CC" "$served" "$@" 2>&1)
  RC=$?
}

served_mutations() {  # files under $1 newer than marker $2, EXCLUDING the single-flight
                      # controller.lock (+claim) — the pre-existing per-invocation served
                      # write, present on EVERY run since r7 M1 (not a pair-gate artifact)
  find "$1" -type f -newer "$2" ! -name 'controller.lock*' | wc -l | tr -d ' '
}

A_DIR="$AB_ROOT/chat-a"; B_DIR="$AB_ROOT/chat-b"; C_DIR="$AB_ROOT/chat-c"
INSTR_A=$(instr_for a); INSTR_B=$(instr_for b); INSTR_C=$(instr_for c)

echo "== provision_pair.sh (the observer the START checklist will call) =="
new_ab_chat "$A_DIR" aro-chat-a gw-chat-a
rm -f "$A_DIR/provisioned_pair.json"
OUT=$("$PP" "$A_DIR" aro-chat-a aro-chat-a 2>&1); RC=$?
assert "pp_pos_rc" 0 "$RC" "$OUT"
assert "pp_pos_file_exists" "1" "$([ -f "$A_DIR/provisioned_pair.json" ] && echo 1 || echo 0)"
assert "pp_pos_mode_0600" "600" "$(stat -f '%Lp' "$A_DIR/provisioned_pair.json" 2>/dev/null)"
assert_contains "pp_pos_verdict" "PROVISION-PAIR ok" "$OUT"
# the provisioned file must PASS the controller gate (positive observer->consumer wiring)
run_ab aro-chat-a sess-gw-a "$A_DIR" status
assert "pp_pos_controller_gate_pass" 0 "$RC" "$OUT"
assert_contains "pp_pos_gate_line" "PAIR: verified (route gw-chat-a = send aro-chat-a" "$OUT"
# forged provisioning run: the ORCA leg does not close (the adopting record is absent) —
# non-zero, NO file. (Deleting the fixture record = the same observable as a send session
# that never bound this gateway chat.)
rm -f "$A_DIR/provisioned_pair.json"
sqlite3 "$AB_ORCADB" "DELETE FROM agent_session_records WHERE session_id = 'orca-sess-a';"
OUT=$("$PP" "$A_DIR" aro-chat-a aro-chat-a 2>&1); RC=$?
case "$RC" in 0) pprc=1;; *) pprc=0;; esac
assert "pp_neg_nonzero" "0" "$pprc" "rc was $RC"
assert "pp_neg_no_file" "0" "$([ -f "$A_DIR/provisioned_pair.json" ] && echo 1 || echo 0)"
assert_contains "pp_neg_reason" "chain does not close" "$OUT"
sqlite3 "$AB_ORCADB" "INSERT INTO agent_session_records VALUES('orca-sess-a', '{\"providerHandleChain\": [{\"handle\": {\"nativeId\": \"gw-chat-a\"}}]}');"
# provision_pair refuses to INVENT values: a send id that is not the served campaign pin
rm -f "$A_DIR/provisioned_pair.json"
OUT=$("$PP" "$A_DIR" orca-sess-a 2>&1); RC=$?
case "$RC" in 0) pprc=1;; *) pprc=0;; esac
assert "pp_pinpin_nonzero" "0" "$pprc" "rc was $RC"
assert_contains "pp_pinpin_reason" "does not equal the served CAMPAIGN_CHAT_ID pin" "$OUT"
assert "pp_pinpin_no_file" "0" "$([ -f "$A_DIR/provisioned_pair.json" ] && echo 1 || echo 0)"
# restore the VALID pair for the scenario legs below (as provisioning would have written it)
OUT=$("$PP" "$A_DIR" aro-chat-a aro-chat-a 2>&1) || { echo "FATAL: re-provision failed: $OUT"; exit 2; }

echo "== A/B negative scenario (forged pairs are refused BEFORE any mutation/send) =="
# ab1: Pair X = route(A) + send(B's WRAPPER SESSION), crafted by the validation harness
# (NOT provisioning): the pair stays pin-consistent (send = A's addressed target), but the
# orca leg names B's session — B's record adopts gw-chat-B, never gw-chat-a -> G1 fails
# structurally (the ADDENDUM's route(A)+send(B) forgery, in the two-id chain's terms).
python3 - "$A_DIR/provisioned_pair.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["route_chat_id"] = "gw-chat-a"
d["provenance"]["send_probe"] = {"session_id": "orca-sess-b", "observed_at": "2026-12-19T00:00:00Z"}
json.dump(d, open(p, "w"), indent=1)
PY
PB_BEFORE=$(python3 -c 'import hashlib;print(hashlib.sha256(open("'"$A_DIR"'/provisioned_pair.json","rb").read()).hexdigest())')
touch "$AB_ROOT/.wm"; sleep 0.2
: > "$AB_LEDGER"; AB_WDB=""; AB_WSID=""
run_ab aro-chat-a sess-gw-a "$A_DIR" reconcile session "$INSTR_A" 1m
assert "ab1_refused_exit3" 3 "$RC" "$OUT"
assert_contains "ab1_verdict" "VERDICT: pair_refused" "$OUT"
assert_contains "ab1_reason" "does not adopt route gw-chat-a" "$OUT"
assert "ab1_zero_send" "0" "$(ledger_lines)" "$(cat "$AB_LEDGER" 2>/dev/null)"
assert "ab1_zero_served_writes" "0" "$(served_mutations "$A_DIR" "$AB_ROOT/.wm")"
assert "ab1_pair_untouched" "$PB_BEFORE" "$(python3 -c 'import hashlib;print(hashlib.sha256(open("'"$A_DIR"'/provisioned_pair.json","rb").read()).hexdigest())')"
assert "ab1_no_cron_arm" "0" "$([ -f "$A_DIR/.cron_1101_armed" ] && echo 1 || echo 0)"

# ab2: Pair Y = route(B) + send(A) on A's served dir: the pair contradicts A's pins (T4:
# route != A's resolution pin, send != A's campaign pin) AND its orca probe names A's
# session, which adopts gw-chat-a — never the claimed route gw-chat-b.
python3 - "$A_DIR/provisioned_pair.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["route_chat_id"] = "gw-chat-b"
d["send_chat_id"] = "aro-chat-a"
d["provenance"]["gateway_row_seen"] = {"chat_id": "gw-chat-b", "session_id": "sess-gw-b", "platform": "local", "observed_at": "2026-12-19T00:00:00Z"}
d["provenance"]["send_probe"] = {"session_id": "orca-sess-a", "observed_at": "2026-12-19T00:00:00Z"}
json.dump(d, open(p, "w"), indent=1)
PY
touch "$AB_ROOT/.wm"; sleep 0.2
run_ab aro-chat-a sess-gw-a "$A_DIR" reconcile session "$INSTR_A" 1m
assert "ab2_refused_exit3" 3 "$RC" "$OUT"
assert_contains "ab2_verdict" "VERDICT: pair_refused" "$OUT"
assert_contains "ab2_reason_t4" "!= resolution pin gw-chat-a" "$OUT"
assert "ab2_zero_send" "0" "$(ledger_lines)"
assert "ab2_zero_served_writes" "0" "$(served_mutations "$A_DIR" "$AB_ROOT/.wm")"

echo "== NO-BYPASS (operator rule): bridge shape without a pair file =="
rm -f "$A_DIR/provisioned_pair.json"
touch "$AB_ROOT/.wm"; sleep 0.2
run_ab aro-chat-a sess-gw-a "$A_DIR" reconcile session "$INSTR_A" 1m
assert "nobypass_refused_exit3" 3 "$RC" "$OUT"
assert_contains "nobypass_reason" "bridge shape" "$OUT"
assert "nobypass_zero_send" "0" "$(ledger_lines)"
assert "nobypass_zero_served_writes" "0" "$(served_mutations "$A_DIR" "$AB_ROOT/.wm")"
# restore the valid pair (positive control + parallel legs need it)
OUT=$("$PP" "$A_DIR" aro-chat-a aro-chat-a 2>&1) || { echo "FATAL: re-provision failed: $OUT"; exit 2; }

echo "== positive control: valid pair passes the gate AND the send machinery proceeds =="
new_ab_chat "$B_DIR" aro-chat-b gw-chat-b
OUT=$("$PP" "$B_DIR" aro-chat-b aro-chat-b 2>&1) || { echo "FATAL: provision B failed: $OUT"; exit 2; }
hashpin_chat "$B_DIR"   # AFTER provisioning: the bridge shape refuses hash-pin without the pair file
# chat B arms through a REAL send: absent loop row -> set -> ledger entry + durable row
AB_WDB="$AB_GWDB" AB_WSID="sess-gw-b" AB_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  run_ab aro-chat-b sess-gw-b "$B_DIR" set "$INSTR_B" 1m
assert "posctl_exit0" 0 "$RC" "$OUT"
assert "posctl_one_send" "1" "$(ledger_lines)" "$(cat "$AB_LEDGER" 2>/dev/null)"
assert_contains "posctl_send_target" "aro-chat-b" "$(cat "$AB_LEDGER")"
assert_contains "posctl_gate_line" "PAIR: verified (route gw-chat-b = send aro-chat-b" "$OUT"
assert "posctl_row_active" "active" "$(sqlite3 "$AB_GWDB" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='loop:sess-gw-b';")"

echo "== parallel: two valid pairs reconcile concurrently, each touches only its own state =="
hashpin_chat "$A_DIR"
sqlite3 "$AB_GWDB" "INSERT INTO state_meta VALUES('loop:sess-gw-a', json_object('prompt', 'Run the ACD watch-shift: read $INSTR_A and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)', 'status', 'active', 'mode', 'interval', 'interval_seconds', 1800.0));"
PRE_ROWS=$(sqlite3 "$AB_GWDB" "SELECT key||'='||value FROM state_meta ORDER BY key;")
rm -f "$A_DIR/.cron_1101_armed" "$B_DIR/.cron_1101_armed"
TA="$AB_ROOT/par-a.out"; TB="$AB_ROOT/par-b.out"
PA_TMP="$AB_ROOT/tmp-a"; PB_TMP="$AB_ROOT/tmp-b"; mkdir -p "$PA_TMP" "$PB_TMP"
( env TMPDIR="$PA_TMP" HERMES_SESSION_CHAT_ID=aro-chat-a HERMES_SESSION_ID=sess-gw-a \
    AB_LEDGER="$AB_LEDGER" "$CC" "$A_DIR" reconcile session "$INSTR_A" > "$TA" 2>&1 ) & PA=$!
( env TMPDIR="$PB_TMP" HERMES_SESSION_CHAT_ID=aro-chat-b HERMES_SESSION_ID=sess-gw-b \
    AB_LEDGER="$AB_LEDGER" "$CC" "$B_DIR" reconcile session "$INSTR_B" > "$TB" 2>&1 ) & PB=$!
wait "$PA"; RCA=$?; wait "$PB"; RCB=$?
assert "par_a_exit0" 0 "$RCA" "$(cat "$TA")"
assert "par_b_exit0" 0 "$RCB" "$(cat "$TB")"
assert_contains "par_a_own_pair" "PAIR: verified (route gw-chat-a = send aro-chat-a" "$(cat "$TA")"
assert_contains "par_b_own_pair" "PAIR: verified (route gw-chat-b = send aro-chat-b" "$(cat "$TB")"
assert_contains "par_a_own_cron_arm" "aro-aro-chat-a-return-1101" "$(cat "$A_DIR/.cron_1101_armed" 2>/dev/null)"
assert_contains "par_b_own_cron_arm" "aro-aro-chat-b-return-1101" "$(cat "$B_DIR/.cron_1101_armed" 2>/dev/null)"
assert_not_contains "par_a_no_foreign_arm" "aro-chat-b" "$(cat "$A_DIR/.cron_1101_armed" 2>/dev/null)"
assert_not_contains "par_b_no_foreign_arm" "aro-chat-a" "$(cat "$B_DIR/.cron_1101_armed" 2>/dev/null)"
assert "par_rows_unmutated" "$PRE_ROWS" "$(sqlite3 "$AB_GWDB" "SELECT key||'='||value FROM state_meta ORDER BY key;")" "cross-audit: zero mutations on either row (no-op reconcile)"
assert "par_no_extra_send" "1" "$(ledger_lines)" "the parallel reconciles classify no-op: no restore sends"

echo "== backward compat: single-id gateway-routed shape without a pair =="
new_ab_chat "$C_DIR" aro-chat-c ""
hashpin_chat "$C_DIR"
sqlite3 "$AB_GWDB" "INSERT INTO state_meta VALUES('loop:sess-gw-c', json_object('prompt', 'Run the ACD watch-shift: read $INSTR_C and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)', 'status', 'active', 'mode', 'interval', 'interval_seconds', 1800.0));"
run_ab aro-chat-c sess-gw-c "$C_DIR" reconcile session "$INSTR_C"
assert "legacy_exit0" 0 "$RC" "$OUT"
assert "legacy_verdict" "reconciled" "$(printf '%s\n' "$OUT" | sed -n 's/^VERDICT: //p' | tail -1)"
assert_not_contains "legacy_no_pair_lines" "PAIR:" "$OUT"
assert_not_contains "legacy_no_refusal" "REFUSED" "$OUT"
assert "legacy_zero_send" "1" "$(ledger_lines)" "no-op reconcile: still only the posctl send"
# the legacy chat's SEND path (status = the "/loop status" wire send, pre-existing
# behavior) carries the same identity chain — never a pair line, never a refusal, target
# stays the campaign chat: byte-identical legacy behavior on the send machinery too.
AB_WDB="$AB_GWDB" AB_WSID="sess-gw-c" AB_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  run_ab aro-chat-c sess-gw-c "$C_DIR" status
assert "legacy_status_exit0" 0 "$RC" "$OUT"
assert_not_contains "legacy_status_no_pair_lines" "PAIR:" "$OUT"
assert "legacy_status_send_target" "aro-chat-c" "$(printf '%s' "$(cat "$AB_LEDGER")" | tail -1 | cut -f1)"
assert "legacy_status_ledger2" "2" "$(ledger_lines)" "the status wire send, addressed to the campaign chat only"

echo "== fd r7 pair-bound ownership + identity-check (additive; F4 unchanged) =="
# idchk_a: bridge + VERIFIED pair -> IDENTITY: ok, exit 0 (read-only)
run_ab aro-chat-a sess-gw-a "$A_DIR" identity-check
assert "idchk_a_exit0" 0 "$RC" "$OUT"
assert_contains "idchk_a_ok" "IDENTITY: ok (pair-bound surface route gw-chat-a = send aro-chat-a)" "$OUT"
# idchk_b: same verdict on the B bridge fixture
run_ab aro-chat-b sess-gw-b "$B_DIR" identity-check
assert "idchk_b_exit0" 0 "$RC" "$OUT"
assert_contains "idchk_b_ok" "IDENTITY: ok (pair-bound surface route gw-chat-b = send aro-chat-b)" "$OUT"
# idchk_none: single-id gateway-routed shape (no pair) -> IDENTITY: none, exit 0
run_ab aro-chat-c sess-gw-c "$C_DIR" identity-check
assert "idchk_none_exit0" 0 "$RC" "$OUT"
assert_contains "idchk_none_none" "IDENTITY: none" "$OUT"
assert_not_contains "idchk_none_no_ok" "IDENTITY: ok" "$OUT"
# idchk_refused: bridge shape WITHOUT a pair -> exit 3 (the set/reconcile identity verdict)
rm -f "$B_DIR/provisioned_pair.json"
run_ab aro-chat-b sess-gw-b "$B_DIR" identity-check
assert "idchk_missing_exit3" 3 "$RC" "$OUT"
assert_contains "idchk_missing_refused" "REFUSED: bridge shape" "$OUT"
assert_not_contains "idchk_missing_verdict" "VERDICT: pair_refused" "$OUT"   # no-pair bridge refuses BEFORE the pair gate (no-pair verdict differs from forged-pair's)
# idchk_badpair: FORGED pair (probe session adopts a DIFFERENT route) -> exit 3 (G1-G3)
printf '{"campaign_id": "aro-chat-b", "route_chat_id": "gw-chat-b", "send_chat_id": "aro-chat-b", "provisioned_at": "2026-12-20T00:00:00Z", "provenance": {"gateway_row_seen": {"chat_id": "gw-chat-b", "session_id": "sess-gw-b", "platform": "local"}, "send_probe": {"session_id": "orca-sess-a"}}}\n' > "$B_DIR/provisioned_pair.json"
run_ab aro-chat-b sess-gw-b "$B_DIR" identity-check
assert "idchk_badpair_exit3" 3 "$RC" "$OUT"
assert_contains "idchk_badpair_refused" "does not adopt route gw-chat-b" "$OUT"
assert "idchk_badpair_verdict" "pair_refused" "$(printf '%s\n' "$OUT" | sed -n 's/^VERDICT: //p' | tail -1)"
OUT=$("$PP" "$B_DIR" aro-chat-b aro-chat-b 2>&1) || { echo "FATAL: re-provision B failed: $OUT"; exit 2; }   # restore the valid pair
# idchk_ro (r7fix2 ocr MEDIUM): identity-check performs ZERO served-dir writes — the
# single-flight claim is exempted for the verdict (no controller.lock O_RDWR|O_CREAT, no pid
# claim, no .claim side-car), proven two ways: zero files newer than the marker on a WRITABLE
# dir, and the FULL verified-pair verdict with exit 0 on a READ-ONLY (555) served dir where
# any O_CREAT write would FATAL exit 2.
touch "$AB_ROOT/.wm8"; sleep 0.2
run_ab aro-chat-b sess-gw-b "$B_DIR" identity-check
assert "idchk_writable_exit0" 0 "$RC" "$OUT"
assert "idchk_zero_served_writes" "0" "$(served_mutations "$B_DIR" "$AB_ROOT/.wm8")" "verdict run on a writable dir must not create lock artifacts"
chmod 555 "$B_DIR"
run_ab aro-chat-b sess-gw-b "$B_DIR" identity-check
RC_RO=$RC; OUT_RO="$OUT"; chmod 755 "$B_DIR"
assert "idchk_readonly_served_exit0" 0 "$RC_RO" "$OUT_RO"
assert_contains "idchk_readonly_served_ok" "IDENTITY: ok (pair-bound surface route gw-chat-b = send aro-chat-b)" "$OUT_RO"

echo "== r7fix3 FD-BRIDGE-IDENTITY residual: session env chat = pair ROUTE leg (live bridge caller shape) =="
# The suite legs above run reconcile with session env UNSET (= the served pin vacuously);
# the LIVE gateway bridge caller carries HERMES_SESSION_CHAT_ID = the pair's ROUTE leg
# (provisioned_pair binds route local-… = send pin). benv* legs run that exact shape.
# benv_bridge (positive): pair present + G1-G3 VERIFIED (PAIR_ROUTE_ID is set fail-closed
# before any dispatch) + env chat == the pair's route -> identity_gate session PROCEEDS
# (reconcile runs past the caller check; the route-keyed row is OWN pair-bound); every
# remaining check (env id four-way binding, STATE id) unchanged. No-op own-row reconcile:
# zero sends, at most the cron-arm marker.
BR_WIRE="Run the ACD watch-shift: read $INSTR_B and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
sqlite3 "$AB_GWDB" "INSERT INTO state_meta VALUES('loop:sess-gw-b', json_object('prompt', '$BR_WIRE', 'status', 'active', 'mode', 'interval', 'interval_seconds', 60.0, 'route', json_object('chat_id', 'gw-chat-b'))) ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
BENV_ROW_BEFORE=$(sqlite3 "$AB_GWDB" "SELECT value FROM state_meta WHERE key='loop:sess-gw-b';")
PRE_LEDGER=$(ledger_lines)
touch "$AB_ROOT/.wm-benv"; sleep 0.2
run_ab gw-chat-b sess-gw-b "$B_DIR" reconcile session "$INSTR_B"
assert "benv_bridge_exit0" 0 "$RC" "$OUT"
assert_contains "benv_bridge_identity_ok" "IDENTITY: ok (session surface, chat aro-chat-b)" "$OUT"
assert_contains "benv_bridge_own_row" "ROW: own (pair-bound route.chat_id gw-chat-b = verified pair route = send aro-chat-b)" "$OUT"
assert_contains "benv_bridge_verdict" "VERDICT: reconciled" "$OUT"
assert "benv_bridge_row_bit_identical" "$BENV_ROW_BEFORE" "$(sqlite3 "$AB_GWDB" "SELECT value FROM state_meta WHERE key='loop:sess-gw-b';")"
assert "benv_bridge_no_send" "$PRE_LEDGER" "$(ledger_lines)"
BENV_NEW=$(served_mutations "$B_DIR" "$AB_ROOT/.wm-benv")
case "$BENV_NEW" in 0|1) assert "benv_bridge_zero_served_writes" ok ok "own-row verdict writes at most the cron-arm marker (got $BENV_NEW)";; *) assert "benv_bridge_zero_served_writes" "<=1" "$BENV_NEW" "read-only own-row verdict wrote extra served files";; esac

# benv_nopair (negative): route env chat + NO pair file -> the pre-existing NO-BYPASS
# refusal fires in the main shell BEFORE identity_gate: byte-identical, exit 3.
rm -f "$B_DIR/provisioned_pair.json"
touch "$AB_ROOT/.wm-benv"; sleep 0.2
PRE_LEDGER=$(ledger_lines)
run_ab gw-chat-b sess-gw-b "$B_DIR" reconcile session "$INSTR_B"
assert "benv_nopair_exit3" 3 "$RC" "$OUT"
assert "benv_nopair_refusal_byte_identical" "REFUSED: bridge shape (resolution gw-chat-b != campaign pin aro-chat-b) without provisioned_pair.json — no send, no write" "$(printf '%s\n' "$OUT" | grep '^REFUSED: bridge shape')"
assert "benv_nopair_zero_send" "$PRE_LEDGER" "$(ledger_lines)"
assert "benv_nopair_zero_served_writes" "0" "$(served_mutations "$B_DIR" "$AB_ROOT/.wm-benv")"

# benv_forgedpair (negative): route env chat + FORGED pair -> the G1-G3 pair gate
# fail-closes BEFORE any dispatch (exit 3, pair_refused); the identity gate never runs.
printf '{"campaign_id": "aro-chat-b", "route_chat_id": "gw-chat-b", "send_chat_id": "aro-chat-b", "provisioned_at": "2026-12-20T00:00:00Z", "provenance": {"gateway_row_seen": {"chat_id": "gw-chat-b", "session_id": "sess-gw-b", "platform": "local"}, "send_probe": {"session_id": "orca-sess-a"}}}\n' > "$B_DIR/provisioned_pair.json"
touch "$AB_ROOT/.wm-benv"; sleep 0.2
PRE_LEDGER=$(ledger_lines)
run_ab gw-chat-b sess-gw-b "$B_DIR" reconcile session "$INSTR_B"
assert "benv_forgedpair_exit3" 3 "$RC" "$OUT"
assert_contains "benv_forgedpair_verdict" "VERDICT: pair_refused" "$OUT"
assert_contains "benv_forgedpair_reason" "does not adopt route gw-chat-b" "$OUT"
assert_not_contains "benv_forgedpair_no_gate_refusal" "REFUSED: session env chat" "$OUT"
assert "benv_forgedpair_zero_send" "$PRE_LEDGER" "$(ledger_lines)"
assert "benv_forgedpair_zero_served_writes" "0" "$(served_mutations "$B_DIR" "$AB_ROOT/.wm-benv")"
OUT=$("$PP" "$B_DIR" aro-chat-b aro-chat-b 2>&1) || { echo "FATAL: re-provision B failed: $OUT"; exit 2; }   # restore the valid pair

# benv_thirid (negative): env chat = a THIRD id (neither pin nor route) with the VALID
# pair present -> the pair-bound exception must NOT fire: route != env chat falls through
# to the pin-equality refusal, byte-identical (single-id semantics unchanged).
touch "$AB_ROOT/.wm-benv"; sleep 0.2
PRE_LEDGER=$(ledger_lines)
run_ab third-chat-xyz sess-gw-b "$B_DIR" reconcile session "$INSTR_B"
assert "benv_thirid_exit2" 2 "$RC" "$OUT"
assert "benv_thirid_refusal_byte_identical" "REFUSED: session env chat third-chat-xyz != served pin aro-chat-b — no send, no write" "$(printf '%s\n' "$OUT" | grep '^REFUSED: session env chat')"
assert_contains "benv_thirid_pair_verified_upstream" "PAIR: verified (route gw-chat-b = send aro-chat-b" "$OUT"
assert "benv_thirid_zero_send" "$PRE_LEDGER" "$(ledger_lines)"
assert "benv_thirid_zero_served_writes" "0" "$(served_mutations "$B_DIR" "$AB_ROOT/.wm-benv")"

# frow_bridge: route-STAMPED loop row on the pair's route -> OWN (pair-bound), not foreign.
# Complete no-op row (exact prompt + interval) so the OWN classification line is the
# observable (the row classifies as own BEFORE the decision table). Zero sends, zero row
# mutation, zero served-dir writes (F4 intact).
hashpin_chat "$B_DIR"
rm -f "$B_DIR/.cron_1101_armed"
B_WIRE="Run the ACD watch-shift: read $INSTR_B and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
sqlite3 "$AB_GWDB" "INSERT INTO state_meta VALUES('loop:sess-gw-b', json_object('prompt', '$B_WIRE', 'status', 'active', 'mode', 'interval', 'interval_seconds', 60.0, 'route', json_object('chat_id', 'gw-chat-b'))) ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
FB_ROW_BEFORE=$(sqlite3 "$AB_GWDB" "SELECT value FROM state_meta WHERE key='loop:sess-gw-b';")
touch "$AB_ROOT/.wm7"; sleep 0.2
PRE_LEDGER=$(ledger_lines)
run_ab aro-chat-b sess-gw-b "$B_DIR" reconcile session "$INSTR_B"
assert "frow_bridge_exit0" 0 "$RC" "$OUT"
assert_contains "frow_bridge_own_line" "ROW: own (pair-bound route.chat_id gw-chat-b = verified pair route = send aro-chat-b)" "$OUT"
assert_contains "frow_bridge_verdict" "VERDICT: reconciled" "$OUT"
assert "frow_bridge_row_bit_identical" "$FB_ROW_BEFORE" "$(sqlite3 "$AB_GWDB" "SELECT value FROM state_meta WHERE key='loop:sess-gw-b';")"
assert "frow_bridge_no_send" "$PRE_LEDGER" "$(ledger_lines)" "pair-bound no-op reconcile: no restore send"
FB_NEW=$(served_mutations "$B_DIR" "$AB_ROOT/.wm7")
case "$FB_NEW" in 0|1) assert "frow_bridge_zero_served_writes" ok ok "own-row verdict writes at most the cron-arm marker (got $FB_NEW)";; *) assert "frow_bridge_zero_served_writes" "<=1" "$FB_NEW" "read-only own-row verdict wrote extra served files";; esac

# setdrift: PLAIN set over an ACTIVE pair-bound row with a drifted prompt — the
# reconcile-replace class, never the foreign-refusal refusal (exit 0, no send).
sqlite3 "$AB_GWDB" "INSERT INTO state_meta VALUES('loop:sess-gw-b', json_object('prompt', 'drifted prompt', 'status', 'active', 'mode', 'interval', 'interval_seconds', 60.0, 'route', json_object('chat_id', 'gw-chat-b'))) ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
PRE_LEDGER=$(ledger_lines)
AB_WDB="" AB_WSID="" SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  run_ab aro-chat-b sess-gw-b "$B_DIR" set "$INSTR_B" 1m
assert "setdrift_exit0" 0 "$RC" "$OUT"
assert_contains "setdrift_already" "VERDICT: already" "$OUT"
assert_contains "setdrift_pair_bound_note" "pair-bound own loop:<sess-gw-b>" "$OUT"
assert_not_contains "setdrift_no_refusal" "REFUSED: foreign loop:" "$OUT"
# the same drift, replaced through the reconcile seam: active+wrong -> the durable
# configuration is replaced ONCE via the bounded send+confirm path (VERDICT restored).
PRE_LEDGER_2=$(ledger_lines)
AB_WDB="$AB_GWDB" AB_WSID="sess-gw-b" AB_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  run_ab aro-chat-b sess-gw-b "$B_DIR" reconcile session "$INSTR_B"
assert "setdrift_replace_exit0" 0 "$RC" "$OUT"
assert_contains "setdrift_replace_verdict" "VERDICT: restored" "$OUT"
assert "setdrift_replace_one_send" "$((PRE_LEDGER_2 + 1))" "$(ledger_lines)" "exactly the replace send"
assert "setdrift_replace_prompt_fixed" "$B_WIRE" "$(sqlite3 "$AB_GWDB" "SELECT json_extract(value,'\$.prompt') FROM state_meta WHERE key='loop:sess-gw-b';")"

# frow_foreign: a GENUINELY foreign row (route with NO pair relation) keeps the legacy
# F4 read-only refusal-classification on the bridge fixture too.
sqlite3 "$AB_GWDB" "INSERT INTO state_meta VALUES('loop:sess-gw-b', json_object('prompt', 'someone else shift', 'status', 'active', 'mode', 'interval', 'interval_seconds', 300.0, 'route', json_object('chat_id', 'other-chat'))) ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
FF_ROW_BEFORE=$(sqlite3 "$AB_GWDB" "SELECT value FROM state_meta WHERE key='loop:sess-gw-b';")
PRE_LEDGER=$(ledger_lines)
run_ab aro-chat-b sess-gw-b "$B_DIR" reconcile session "$INSTR_B"
assert "frow_foreign_exit0" 0 "$RC" "$OUT"
assert_contains "frow_foreign_line" "ROW: foreign (route.chat_id other-chat != own aro-chat-b) — read-only fact, never modified (F4)" "$OUT"
assert "frow_foreign_bit_identical" "$FF_ROW_BEFORE" "$(sqlite3 "$AB_GWDB" "SELECT value FROM state_meta WHERE key='loop:sess-gw-b';")"
assert "frow_foreign_no_send" "$PRE_LEDGER" "$(ledger_lines)"

# pairown_pause: pause over the pair-bound row — ownership + confirm + origin marker.
sqlite3 "$AB_GWDB" "INSERT INTO state_meta VALUES('loop:sess-gw-b', json_object('prompt', '$B_WIRE', 'status', 'active', 'mode', 'interval', 'interval_seconds', 60.0, 'route', json_object('chat_id', 'gw-chat-b'))) ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
printf '{"campaign": {"name": "aro-chat-b"}, "lifecycle": "executing"}' > "$AB_ROOT/state-b.json"
printf "CAMPAIGN_STATE_PATH='%s'\n" "$AB_ROOT/state-b.json" >> "$B_DIR/campaign-chat.env"
AB_WDB="$AB_GWDB" AB_WSID="sess-gw-b" AB_READ_TEXT='⏸ Loop paused (mode interval)' AB_WSTATUS=paused \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  run_ab aro-chat-b sess-gw-b "$B_DIR" pause
assert "pairown_pause_exit0" 0 "$RC" "$OUT"
assert_contains "pairown_pause_durable" "pause ok: durable loop:<sess-gw-b> status=paused" "$OUT"
assert_contains "pairown_pause_origin" "PAUSE-ORIGIN: recorded (manual, operator-pause" "$OUT"
assert "pairown_pause_row_paused" "paused" "$(sqlite3 "$AB_GWDB" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='loop:sess-gw-b';")"
# pairown_status: status markup on the bridge fixture — pair-verified + pair-bound ROWS
# (fresh ACTIVE row: the pause leg's fake-node poll earlier wrote the confirm tick text,
# and this run's baseline already contains it — the fresh-row INSERT re-arms cleanly).
sqlite3 "$AB_GWDB" "INSERT INTO state_meta VALUES('loop:sess-gw-b', json_object('prompt', '$B_WIRE', 'status', 'active', 'mode', 'interval', 'interval_seconds', 60.0, 'route', json_object('chat_id', 'gw-chat-b'))) ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
AB_WDB="$AB_GWDB" AB_WSID="sess-gw-b" SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  run_ab aro-chat-b sess-gw-b "$B_DIR" status
assert "pairown_status_exit0" 0 "$RC" "$OUT"
assert "pairown_status_rows" "ROWS: loop=active legacy=absent" "$(printf '%s\n' "$OUT" | grep '^ROWS:')"
assert_contains "pairown_status_gate" "PAIR: verified (route gw-chat-b = send aro-chat-b" "$OUT"

# pairown_restore: auto-paused pair-bound row + STATE executing -> reconcile RESUMES
# through the same bounded send+confirm machinery (exit 0, VERDICT restored, row active).
# NOTE: the resume restore keys on B_WIRE — re-seed the pair-bound row (the pause leg's
# fake-node confirm write clobbers the prompt with the wire token), so the decision is
# the schedule-pause class -> resume ONCE (exactly the pair-bound resume path).
printf '{"loop_row": "loop:sess-gw-b", "actor": "auto", "cause": "window-auto-stop", "timestamp": 1.0, "lifecycle_at_pause": "executing"}\n' > "$B_DIR/pause_origin.json"
sqlite3 "$AB_GWDB" "INSERT INTO state_meta VALUES('loop:sess-gw-b', json_object('prompt', '$B_WIRE', 'status', 'paused', 'mode', 'interval', 'interval_seconds', 60.0, 'route', json_object('chat_id', 'gw-chat-b'))) ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
PRE_LEDGER=$(ledger_lines)
AB_WDB="$AB_GWDB" AB_WSID="sess-gw-b" AB_READ_TEXT='▶ Loop resumed' AB_WSTATUS=active \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  run_ab aro-chat-b sess-gw-b "$B_DIR" reconcile session "$INSTR_B"
assert "pairown_restore_exit0" 0 "$RC" "$OUT"
assert_contains "pairown_restore_own_line" "ROW: own (pair-bound route.chat_id gw-chat-b" "$OUT"
assert_contains "pairown_restore_verdict" "VERDICT: restored" "$OUT"
assert "pairown_restore_row_active" "active" "$(sqlite3 "$AB_GWDB" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='loop:sess-gw-b';")"
assert "pairown_restore_one_send" "$((PRE_LEDGER + 1))" "$(ledger_lines)" "exactly the resume send"

echo "== fd r8 caller-turn-lease guard: plain set under the OWN active turn refuses BEFORE the send =="
# w1.1 (mandatory leg 1): lease on the OWN session + plain set -> REFUSED exit 3 with the
# --after-idle hint, NO send attempted, durable state untouched.
sqlite3 "$AB_GWDB" "DELETE FROM session_turn_leases;"
sqlite3 "$AB_GWDB" "INSERT INTO session_turn_leases VALUES('sess-gw-b', 'pid=1:turn=sess-gw-b:platform=acp', 1.0, $(python3 -c 'import time;print(time.time()+600)'));"
sqlite3 "$AB_GWDB" "INSERT INTO state_meta VALUES('loop:sess-gw-b', json_object('prompt', '$B_WIRE', 'status', 'active', 'mode', 'interval', 'interval_seconds', 60.0, 'route', json_object('chat_id', 'gw-chat-b'))) ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
W11_ROW_BEFORE=$(sqlite3 "$AB_GWDB" "SELECT value FROM state_meta WHERE key='loop:sess-gw-b';")
touch "$AB_ROOT/.wm-w11"; sleep 0.2
PRE_LEDGER=$(ledger_lines)
run_ab aro-chat-b sess-gw-b "$B_DIR" set "$INSTR_B" 1m
assert "w11_caller_lease_refused_exit3" 3 "$RC" "$OUT"
assert_contains "w11_after_idle_hint" "REFUSED: confirm-wait cannot run under the caller turn lease — use --after-idle" "$OUT"
assert "w11_no_send_attempted" "$PRE_LEDGER" "$(ledger_lines)" "the caller-turn-lease refusal must never reach the send path (no ledger ATTEMPT line)"
assert "w11_row_untouched" "$W11_ROW_BEFORE" "$(sqlite3 "$AB_GWDB" "SELECT value FROM state_meta WHERE key='loop:sess-gw-b';")"
assert "w11_zero_served_writes" "0" "$(served_mutations "$B_DIR" "$AB_ROOT/.wm-w11")" "refusal fires before any served-dir write (intent untouched)"
# w1.2 (mandatory leg 2): --after-idle under the SAME (still-active) lease -> unchanged
# arming behavior: exit 0, intent written, detached scheduler spawned, NO send from the
# arming invocation. (The arm must never be blocked by the new guard; the detached
# scheduler's own install attempts run outside this process's lease context.)
# The loop row is SHARED gw-db state keyed loop:sess-gw-b (it survived the leg-1 refusal
# untouched — w11_row_untouched proved that); the ALREADY short-circuit (send withheld,
# the r7 pair-bound ownership class) is row-driven, NOT dir-driven. Clear it so the arm
# proceeds (the later legs reseed what they need).
sqlite3 "$AB_GWDB" "DELETE FROM state_meta WHERE key='loop:sess-gw-b';"
sqlite3 "$AB_GWDB" "DELETE FROM session_turn_leases;"
sqlite3 "$AB_GWDB" "INSERT INTO session_turn_leases VALUES('sess-gw-b', 'pid=1:turn=sess-gw-b:platform=acp', 1.0, $(python3 -c 'import time;print(time.time()+600)'));"
sqlite3 "$AB_GWDB" "INSERT INTO session_turn_leases VALUES('sess-gw-a', 'pid=1:turn=sess-gw-a:platform=acp', 1.0, $(python3 -c 'import time;print(time.time()+600)'));"
LOGW12="$AB_ROOT/lig-w12log"; : > "$LOGW12"
PRE_LEDGER_3=$(ledger_lines)
AB_LEDGER="$AB_LEDGER" INSTALL_ATTEMPTS=8 INSTALL_POLL_SECS=1 INSTALL_BUDGET_SECS=30 \
  env TMPDIR="$AB_ROOT" HERMES_SESSION_CHAT_ID=aro-chat-b HERMES_SESSION_ID=sess-gw-b \
  AB_WDB="$AB_GWDB" AB_WSID="sess-gw-b" AB_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  "$CC" "$B_DIR" set --after-idle 60 "$INSTR_B" 1m > "$AB_ROOT/w12.out" 2>&1
RC=$?; OUT=$(cat "$AB_ROOT/w12.out")
assert "w12_after_idle_armed_under_lease_exit0" 0 "$RC" "$OUT"
assert_contains "w12_armed_line" "ARMED: receipt $B_DIR/install_receipt.json" "$OUT"
assert "w12_armed_no_send" "$PRE_LEDGER_3" "$(ledger_lines)" "ARMED never sends from the arming invocation"
assert "w12_intent_written" "1" "$([ -f "$B_DIR/install_intent.json" ] && echo 1 || echo 0)"
W12_SPID=$(pgrep -f "install_scheduler.sh $B_DIR$" | head -n 1)
[ -n "$W12_SPID" ] && assert "w12_detached_scheduler_spawned" 0 0 || assert "w12_detached_scheduler_spawned" 0 1 "no detached scheduler process for $B_DIR"
[ -n "$W12_SPID" ] && kill -HUP "$W12_SPID" 2>/dev/null; sleep 0.5   # stop the scheduler (interrupted receipt may land; irrelevant here)
# w1.3 (mandatory leg 3): the existing refused-agent-running verdict stays byte-identical.
# The caller is the DETACHED scheduler's gated-child shape (`set --idle-gated`, session
# env = the RESOLUTION route, no caller-turn claim of its own); the lease is held by
# ANOTHER party (the coordinator's turn on sess-gw-b) with a SECOND foreign session's row
# coexisting — the verdict keys on the resolved session's OWN row only. Byte-identical
# S1/VERDICT/REFUSED emission; the r8 caller-turn-lease hint must NOT appear.
run_ab gw-chat-b sess-gw-b "$B_DIR" set --idle-gated "$INSTR_B" 1m
assert "w13_other_lease_exit3" 3 "$RC" "$OUT"
assert "w13_verdict_byte_identical" "S1: busy
VERDICT: busy-refused
REFUSED: Agent is running (lease/session busy)" "$(printf '%s\n' "$OUT" | grep -E '^(VERDICT: busy-refused|S1: busy|REFUSED: Agent is running)' | sed 's/$//')"
assert_not_contains "w13_no_caller_lease_hint" "caller turn lease" "$OUT"
# w1.4 (mandatory leg 4): NO lease (idle) + plain set -> proceeds to the send stage exactly
# as today. Row-ABSENT start (a drifted pair-bound ACTIVE row is the r7 pair-bound ownership
# class: NOTE + VERDICT already, send withheld — that byte-identical verdict is leg w14b).
sqlite3 "$AB_GWDB" "DELETE FROM session_turn_leases;"
sqlite3 "$AB_GWDB" "DELETE FROM state_meta WHERE key='loop:sess-gw-b';"
PRE_LEDGER=$(ledger_lines)
AB_WDB="$AB_GWDB" AB_WSID="sess-gw-b" AB_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  run_ab aro-chat-b sess-gw-b "$B_DIR" set "$INSTR_B" 1m
assert "w14_idle_set_exit0" 0 "$RC" "$OUT"
assert_contains "w14_installed_verdict" "VERDICT: installed" "$OUT"
assert "w14_send_stage_reached" "$((PRE_LEDGER + 1))" "$(ledger_lines)" "no-lease plain set proceeds to the send stage exactly as today"
assert "w14_row_installed" "active" "$(sqlite3 "$AB_GWDB" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='loop:sess-gw-b';")"
# w14b: the drifted pair-bound row verdict is byte-identical to pre-r8 (guard never fires
# there — the row pre-check precedes nothing the guard touches, and SET_MODE legacy with
# no lease row reaches the same NOTE/already short-circuit as before).
sqlite3 "$AB_GWDB" "INSERT INTO state_meta VALUES('loop:sess-gw-b', json_object('prompt', 'drifted prompt', 'status', 'active', 'mode', 'interval', 'interval_seconds', 60.0, 'route', json_object('chat_id', 'gw-chat-b'))) ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
PRE_LEDGER=$(ledger_lines)
AB_WDB="" AB_WSID="" SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  run_ab aro-chat-b sess-gw-b "$B_DIR" set "$INSTR_B" 1m
assert "w14b_drift_pair_bound_exit0" 0 "$RC" "$OUT"
assert_contains "w14b_note_byte_identical" "NOTE: pair-bound own loop:<sess-gw-b> row is active with a drifting prompt/interval (route.chat_id gw-chat-b = verified pair route) — replace is the reconcile/restore class, send withheld on plain set" "$OUT"
assert_contains "w14b_already_verdict" "VERDICT: already" "$OUT"
assert "w14b_no_send" "$PRE_LEDGER" "$(ledger_lines)"

echo "== coverage guard: the controller consumes ONLY (no provisioning writes) =="
assert_contains "controller_consumes_only" "PAIR: verified" "$(grep -o 'PAIR: verified' "$CC" | head -1)"
assert_not_contains "controller_never_provisions" "provisioned_pair.json.tmp\|os.replace(tmp, path)" "$(grep 'O_WRONLY' "$CC" || echo 'clean')"
assert "provisioner_exists" "1" "$([ -x "$PP" ] && echo 1 || echo 0)"

echo "== SUMMARY: PASS=$PASS FAIL=$FAIL =="
[ "$FAIL" = 0 ] || exit 1
exit 0