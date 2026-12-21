#!/bin/bash
# test_frozen_checks.sh — aro cron-host-fix r5 phase B step 1: FROZEN CHECKS ONLY (no implementation).
# Contract: plans/autonomy-restore/aro_evidence/t1/r5_record_lifecycle_contract.md (frozen; the
# implementation-round writer may NOT alter these checks). Source of truth observed here:
# skills/acd/scripts/campaign_controller.sh (record path :570-600, verdict window :1095-1151).
#
# Check set FC1..FC6 (operator-confirmed 2026-12-19):
#   FC1 I4 exit-path: NO chf-list-rc.$$ record survives ANY normal reconcile exit, incl. FAULT.
#   FC2 rcpos fail-close: a self-owned REAL-$$-keyed UNREADABLE record (555 write-gate) must be
#       read through the ownership gate -> verdict names SURFACE FAULT, NO 11:01 arm, plant
#       survives the gated run byte-identical.
#   FC3 I6 sweep liveness (the d2a9bed DISCRIMINATOR): sweep eligibility needs a pid-liveness
#       probe — LIVE-pid plant STANDS, DEAD-pid plant swept, ambiguous (EPERM-class) plant
#       STANDS. RED on a28b471/d2a9bed (mtime-only sweep deletes a live-pid plant); keep red,
#       do not implement the probe here.
#   FC4 parallel controllers: two concurrently live controllers' records coexist mid-flight
#       (neither sweep touches the other's); after BOTH normal exits no records remain (I4).
#   FC5 deterministic gate-window: the install_scheduler.sh window checker probed at FIXED
#       times (now-seam, no host-clock/zoneinfo search) — in-window holds, outside/weekend/
#       11:01-edge clear, checker fault holds fail-closed.
#   FC6 coverage inventory: every d4aeb89 leg name (harness_run_d4aeb89_coordinator.log PASS
#       inventory; receipt t1fix_shas.txt GREEN 755/0/3 @ d2a9bed) still present in
#       test_campaign_controller.sh (source-level guard).
#
# Discovery mechanism (I4-vs-discovery resolution, operator-confirmed): TEST-ONLY EXEC WRAPPER —
# `echo $$ > discovery; exec controller` — captures the ACTUAL controller pid regardless of
# record survival. NO production change; never rely on a surviving record (I4 stands).
#
# Expected RED on a28b471 (implementation-round discriminators): fc3_live_plant_stands,
# fc3_ambiguous_plant_stands (no pid-liveness probe in the sweep yet). FC2 rides the same
# a28b471 caveat the suite records for the pid-fabricating exec sandbox: if this wrapper's pid
# is NOT faithfully preserved across exec, the pid-keyed plant is unaddressable — an honest
# SKIP (never a vacuous pass); on pid-preserving hosts the full leg runs.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)" || exit 2
CC="$SCRIPT_DIR/campaign_controller.sh"
SUITE="$SCRIPT_DIR/test_campaign_controller.sh"
[ -f "$CC" ] || { echo "FATAL: controller missing: $CC"; exit 2; }
[ -f "$SUITE" ] || { echo "FATAL: suite missing: $SUITE"; exit 2; }

# Session-env hygiene (coordinator validation of 3410217: the invoking harness exports
# HERMES_SESSION_*; the cron surface refuses ANY inherited session env — identity_gate
# 'cron surface must NOT carry session env', campaign_controller.sh :499 — so fc1..fc4
# controller legs all REFUSED, exit 2, red by artifact). CRON-surface identity here is
# served-file-borne ONLY (campaign-chat.env + ownership_stamp.json; cron wakes carry NO
# HERMES_SESSION_*), never env-borne: strip the session vars for EVERY controller
# invocation (suite fixture hygiene: fixtures reset their knob env at cell start).
sanitize_session_env() {
  unset HERMES_SESSION_CHAT_ID HERMES_SESSION_ID HERMES_SESSION_KEY \
    HERMES_SESSION_SOURCE HERMES_SESSION_SCOPE_ID HERMES_SESSION_PLATFORM 2>/dev/null || true
}
sanitize_session_env

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/chf-frozen.XXXXXXXX")" || exit 2
BIN="$ROOT/bin"; mkdir -p "$BIN"
REAL_PY="$(command -v python3)" || { echo "FATAL: python3 not found"; exit 2; }
command -v sqlite3 >/dev/null 2>&1 || { echo "FATAL: sqlite3 CLI not found"; exit 2; }

PASS=0; FAIL=0; SKIP=0; NOT_RUN=0
LIVE_PID=""; STUB_PID=""

cleanup() {
  [ -n "$LIVE_PID" ] && kill "$LIVE_PID" 2>/dev/null
  [ -n "$STUB_PID" ] && kill "$STUB_PID" 2>/dev/null
  rm -rf "$ROOT" 2>/dev/null || true
}
trap cleanup EXIT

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
skip() { SKIP=$((SKIP+1)); echo "SKIP $1: $2"; }
not_run() { NOT_RUN=$((NOT_RUN+1)); echo "NOT_RUN $1: $2"; }
results() { echo "FROZEN: PASS=$PASS FAIL=$FAIL SKIP=$SKIP NOT_RUN=$NOT_RUN"; }

ensure_live_pid() {
  if [ -z "$LIVE_PID" ] || ! kill -0 "$LIVE_PID" 2>/dev/null; then
    sleep 3600 </dev/null >/dev/null 2>&1 & LIVE_PID=$!
  fi
  if [ -z "$STUB_PID" ] || ! kill -0 "$STUB_PID" 2>/dev/null; then
    sleep 3600 </dev/null >/dev/null 2>&1 & STUB_PID=$!
  fi
}

# --- fake wire (patterns lifted verbatim from the suite's chf fixtures) ----------------
# fc_hermes <name> <mode> [armed-flag-path] — HOST-table dialect, one --json usage probe, modes:
#   healthy : clean empty table (clean parse, absent-arm path)
#   dead    : plain `cron list` fails rc 7 (class-2 SURFACE fault)
#   present : serves the OWN 11:01 one-shot on a FUTURE ISO schedule (survey exit :1086)
#   drift   : strict-opener-hostile table (class-1 format drift)
#   armstate: serves a FOREIGN row until the armed-flag exists, then the OWN 11:01 one-shot
#             (cron-expression schedule classifies fail-safe PRESENT — h1 legacy_future class)
fc_hermes() {
  local name="$1" mode="$2" armedflag="${3:-}" sleept="${4:-}"
  local sleepline=""
  [ -n "$sleept" ] && sleepline="    sleep $sleept   # fc4: hold THIS controller open across the peer's verdict-window sweep"
  local fut_when
  fut_when="$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=3)).isoformat())')"
  cat > "$BIN/$name" <<HE
#!/bin/bash
CALLS="$ROOT/fc-calls"
printf '%s\n' "\$*" >> "\$CALLS"
ARMED_FLAG="$armedflag"
case "\$*" in
  *"cron list --json"*)
    echo "usage: hermes [-h] [--version] [-z PROMPT] [--provider PROVIDER] [-t TOOLSETS] [--resume SESSION] [--cli] [--dev]" >&2
    exit 2;;
  *"cron list"*)
$sleepline
$( [ "$mode" = "healthy" ] && printf '    printf %s\\n '"'"'|  Scheduled Jobs (profile: default)'"'"'\n    exit 0;;\n' || true
  [ "$mode" = "present" ] && printf '    printf '"'"'  c2c2c2c2c2c2 [active]\\n    Name:      aro-test-chat-return-1101\\n    Schedule:  %s\\n    Next run:  None\\n'"'"' '"'"'$fut_when'"'"'\n    exit 0;;\n' "$fut_when" || true
  [ "$mode" = "dead" ] && printf '    echo "hermes: cron list backend unavailable" >&2\n    exit 7;;\n' || true
  [ "$mode" = "drift" ] && printf '    printf '"'"'  B4B4B4B4B4B4 [waiting]\\n    Name:      aro-test-chat-return-1101\\n    Schedule:  2026-01-01T20:00:00+00:00\\n    Next run:  None\\n'"'"'\n    exit 0;;\n' || true
  [ "$mode" = "armstate" ] && printf '%s\n' \
'    if [ -n "$ARMED_FLAG" ] && [ -f "$ARMED_FLAG" ]; then' \
'      printf '"'"'  d1d1d1d1d1d1 [active]\n    Name:      aro-test-chat-return-1101\n    Schedule:  30 5 19 12 *\n    Next run:  2026-12-19T05:30:00+01:00\n'"'"'' \
'    else' \
'      printf '"'"'  9f9f9f9f9f9f [active]\n    Name:      someone-elses-job\n    Schedule:  0 9 * * *\n    Next run:  2026-12-21T09:00:00+01:00\n'"'"'' \
'    fi' \
'    exit 0;;' || true
  )
  *"cron create"*) [ -n "\$ARMED_FLAG" ] && : > "\$ARMED_FLAG"; printf '{"result": "created"}\n'; exit 0;;
  *"cron remove"*) printf '{"result": "removed"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
HE
  chmod +x "$BIN/$name"
  bash -n "$BIN/$name" || { echo "FATAL: fake hermes-$name fails to parse"; exit 2; }
}

# fake orca CLI (identity: rid-test @ the live fixture pid; read: one-shot baseline tail).
cat > "$BIN/fc-orca" <<'FAKE'
#!/bin/bash
FK_PDIR="${ORCA_USER_DATA_PATH%/*}"   # suite pattern: one-shot counter lives beside the profile dir
case "$*" in
  *"agent show"*) printf '{"id": "x", "ok": true, "result": {"orcaSessionId": "c", "kind": "chat", "places": [{"orcaSessionId": "c", "kind": "chat", "agent": "hermes", "state": "done", "worktreeId": "w", "workspace": "ws", "repo": "r"}]}, "_meta": {"runtimeId": "rid-test"}}\n';;
  *"agent read"*)
    if [ -n "${FK_READ_TEXT:-}" ] && [ ! -f "$FK_PDIR/.oneshot" ]; then
      : > "$FK_PDIR/.oneshot"; printf '{"result": {"entries": [{"text": "baseline tail"}]}}\n'
    else
      printf '{"result": {"entries": [{"text": "%s"}]}}\n' "${FK_READ_TEXT:-baseline tail}"
    fi;;
  *) printf '{"result": {}}\n';;
esac
FAKE
# fake node (send seam): records the send; writes the durable loop row with the ACTUAL wire
# prompt (FK_MUTATE_DB pattern, send-time gateway emulation) — restore-class rows only.
cat > "$BIN/fc-node" <<'FAKE'
#!/bin/bash
SCRIPT="$1"; CHAT="$2"; TEXT="${3:-}"
printf '%s\t%s\n' "$CHAT" "$TEXT" >> "${FK_NODE_LOG:-/dev/null}"
[ "$CHAT" = "$CAMPAIGN_CHAT_ID" ] || { echo "REFUSED: target $CHAT != pinned $CAMPAIGN_CHAT_ID" >&2; exit 3; }
if [ -n "${FK_MUTATE_DB:-}" ] && [ -n "${FK_DB:-}" ]; then
  MKEY="${FK_MUTATE_DB%%|*}"; MREST="${FK_MUTATE_DB#*|}"; MFIELD="${MREST%%|*}"; MVAL="${MREST#*|}"
  if [ "$MFIELD" = "prompt" ] && [ "$MVAL" = "@WIRE_PROMPT" ]; then
    W="${TEXT#/loop }"; WIRE="${W#* }"; WIRE="${WIRE% --later --forever}"; WIRE="${WIRE% --forever}"; WESC="${WIRE//\'/\'\'}"   # f123 F3: restore template drops --later — strip "--later --forever" FIRST, then bare "--forever" (order matters: bare-first leaves a dangling --later)
    sqlite3 "$FK_DB" "INSERT INTO state_meta VALUES('$MKEY', json_object('prompt', '$WESC', 'status', '${FK_WIRE_STATUS:-active}', 'mode', 'interval', 'interval_seconds', 60.0, 'ticks_fired', 0, 'max_ticks', 0)) ON CONFLICT(key) DO UPDATE SET value = excluded.value;" 2>/dev/null
  fi
fi
echo "SENT ok: (fake)"
FAKE
chmod +x "$BIN/fc-orca" "$BIN/fc-node"

# --- fixture (new_fixture + m3-pin pattern: CRON surface = no session env, served stamp) --
FC_SCHEMA="CREATE TABLE sessions(...); ..."   # placeholder-replaced at build time
FC_SCHEMA="CREATE TABLE sessions(id TEXT PRIMARY KEY, chat_id TEXT, started_at REAL); CREATE TABLE state_meta(key TEXT PRIMARY KEY, value TEXT); CREATE TABLE messages(id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, role TEXT NOT NULL, content TEXT, timestamp REAL NOT NULL); CREATE TABLE session_turn_leases(conversation_id TEXT PRIMARY KEY, holder TEXT NOT NULL, acquired_at REAL NOT NULL, expires_at REAL NOT NULL); CREATE TABLE gateway_routing(scope TEXT NOT NULL DEFAULT '', session_key TEXT NOT NULL, entry_json TEXT NOT NULL, updated_at REAL NOT NULL, PRIMARY KEY (scope, session_key)); CREATE TABLE worker_executions(execution_id TEXT PRIMARY KEY, session_id TEXT NOT NULL, kind TEXT, owner_epoch INTEGER, generation INTEGER, updated_at REAL NOT NULL);"
WIRE_SUFFIX=" and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
S=""; FXSTATE=""
fixture() {  # fixture <hermes-abs-path> [pin_testmode] [instr-path-or-empty] — sets S, FXSTATE
  ensure_live_pid
  local hb="$1" pin="${2:-}" instr="${3:-}"
  local FXDIR; FXDIR="$(mktemp -d "$ROOT/fx.XXXXXXXX")" || { echo "FATAL: fixture mktemp failed"; exit 2; }
  mkdir -p "$FXDIR/served" "$FXDIR/profile"
  printf '{"runtimeId": "rid-test", "pid": "%d"}' "$LIVE_PID" > "$FXDIR/profile/orca-runtime.json"
  sqlite3 "$FXDIR/state.db" "$FC_SCHEMA"
  sqlite3 "$FXDIR/state.db" "INSERT INTO sessions(id, chat_id, started_at) VALUES('local-abc','test-chat',1);"
  if [ -n "$instr" ]; then
    # exact wire prompt for the reconcile instruction -> loop row active+correct (no-op leg)
    sqlite3 "$FXDIR/state.db" "INSERT INTO state_meta VALUES('loop:local-abc', json_object('prompt', 'Run the ACD watch-shift: read ${instr//\'/\'\'}${WIRE_SUFFIX}', 'status', 'active', 'mode', 'interval', 'interval_seconds', 60.0));"
  fi
  cat > "$FXDIR/served/campaign-chat.env" <<ENV
CAMPAIGN_CHAT_ID='test-chat'
ORCA_ASAR_DIR='$ROOT/no-asar'
CHAT_SEND_JS='$BIN/fc-node'
ORCA_USER_DATA_PATH='$FXDIR/profile'
ORCA_CLI_PATH='$BIN/fc-orca'
ORCA_RUNTIME_ID='rid-test'
HERMES_STATE_DB='$FXDIR/state.db'
CAMPAIGN_HERMES_BIN='$hb'
ENV
  [ "$pin" = "testmode" ] && printf "INSTALL_TEST_MODE='1'\n" >> "$FXDIR/served/campaign-chat.env"
  printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$FXDIR/served/ownership_stamp.json"
  printf '{"campaign_id": "test-chat"}' > "$FXDIR/served/cron_identity.json"
  S="$FXDIR/served"; FXSTATE="$FXDIR/state.db"
  "$CC" "$S" hash-pin >/dev/null 2>&1 || { echo "FATAL: fixture hash-pin failed"; exit 2; }
}
instr_for() { local f="$ROOT/instr-$1.md"; printf 'watch the thing\n' > "$f"; printf '%s' "$f"; }

# --- TEST-ONLY EXEC WRAPPER (operator-resolved discovery side-channel) -----------------
# `echo $$ > discovery; exec controller` — bash exec PRESERVES the pid, so WRAPPED_PID is the
# ACTUAL controller pid regardless of record survival (I4 stands unweakened). FK_* knobs are
# forwarded EXPLICITLY (recon_env pattern: function-prefix assignments are not exported).
WRAPPED_PID=""
wrap() {  # wrap <served> <sandbox-TMPDIR> <logfile> <instr>  (prefix env: FK_*, FC_ARM_555, PATH)
  local served="$1" sb="$2" log="$3" instr="$4" rc=0
  sanitize_session_env   # belt: re-strip session vars in case a caller re-exported them
  local disc="$ROOT/disc.$RANDOM.$RANDOM"
  rm -f "$disc"
  env FK_NODE_LOG="${FK_NODE_LOG:-}" FK_READ_TEXT="${FK_READ_TEXT:-}" FK_DB="${FK_DB:-}" \
    FK_MUTATE_DB="${FK_MUTATE_DB:-}" FK_WIRE_STATUS="${FK_WIRE_STATUS:-}" FC_ARM_555="${FC_ARM_555:-}" \
    FC_PLANT="${FC_PLANT:-}" \
    SET_CONFIRM_POLL_N="${SET_CONFIRM_POLL_N:-}" SET_CONFIRM_POLL_SECS="${SET_CONFIRM_POLL_SECS:-}" \
    TMPDIR="$sb" \
    bash -c 'printf "%s" "$$" > "$3"
[ -n "${FC_PLANT:-}" ] && printf "%s" "$FC_PLANT" > "$5/chf-list-rc.$$"
[ -n "${FC_ARM_555:-}" ] && chmod 555 "$FC_ARM_555"
exec "$1" "$2" reconcile cron "$4" 1m' _ "$CC" "$served" "$disc" "$instr" "$sb" > "$log" 2>&1 || rc=$?
  [ -n "${FC_ARM_555:-}" ] && chmod 755 "$FC_ARM_555" 2>/dev/null || true
  WRAPPED_PID="$(cat "$disc" 2>/dev/null || true)"
  return "$rc"
}
unset_recon_surfaces() { unset SCHED_TZ INSTALL_TEST_MODE ARO_RECONCILE_SKIP_CRON 2>/dev/null || true; }

# =======================================================================================
# FC1 — I4 exit-path: NO chf-list-rc.<WRAPPED_PID> survives ANY normal reconcile exit
# =======================================================================================
FC1_SB="$(mktemp -d "$ROOT/fc1-sb.XXXXXXXX")"
fc1_leg() {  # fc1_leg <tag> <hermes-mode> [pin_testmode] [verdict-needle]
  local tag="$1" mode="$2" pin="${3:-}" needle="${4:-}"
  unset_recon_surfaces
  fc_hermes "fc1-$tag" "$mode" ""
  local instr; instr="$(instr_for "fc1-$tag")"
  rm -rf "$FC1_SB"; mkdir -p "$FC1_SB"
  fixture "$BIN/fc1-$tag" "$pin" "$instr"   # seeded active+correct loop row -> ROW: no-op (NO send; the leg observes the CRON leg's exit path only)
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
    wrap "$S" "$FC1_SB" "$ROOT/fc1-$tag.out" "$instr"
  local rc=$?
  assert "fc1_${tag}_rc" "0" "$rc" "$(tail -n 3 "$ROOT/fc1-$tag.out")"
  [ -n "$needle" ] && assert_contains "fc1_${tag}_verdict" "$needle" "$(cat "$ROOT/fc1-$tag.out")"
  if [ -z "$WRAPPED_PID" ]; then
    not_run "fc1_${tag}_rc_absent" "wrapper discovery failed — no wrapped pid captured"
  else
    assert "fc1_${tag}_rc_absent" "1" "$([ -e "$FC1_SB/chf-list-rc.$WRAPPED_PID" ] && echo 0 || echo 1)" \
      "I4: NO chf-list-rc.<pid> record survives this normal exit (pid discovered via the test-only exec wrapper, never a surviving record)"
  fi
}
fc1_leg present present "" "11:01 return one-shot present"                  # survey exit (:1086)
fc1_leg fault_surface dead "" "SURFACE FAULT (listing fetch failed)"        # FAULT class 2 (:1095/:1104)
fc1_leg fault_drift drift "" "PARSE FAULT (format drift)"                   # FAULT class 1 (:1095/:1104)
fc1_leg testmode healthy testmode "test mode: arm recorded in served marker only"  # test-mode arm (:1126)
# leg 5: unparsable next-workday clock (:1131) — PATH-fronted python3 shim exits 3 ONLY on
# the window script (argv anchor: the -c script text carries applicable_workday); every other
# python3 call passes through (identity/row reads stay real). window_next_applicable_workday
# hardcodes Europe/Warsaw (no SCHED_TZ seam — do not invent one; frozen checks only).
mkdir -p "$BIN/shim"
cat > "$BIN/shim/python3" <<SHIM
#!/bin/bash
for a in "\$@"; do case "\$a" in *applicable_workday*|*"d.weekday()"*) exit 3;; esac; done
exec "$REAL_PY" "\$@"
SHIM
chmod +x "$BIN/shim/python3"
fc1_clock_leg() {
  unset_recon_surfaces
  fc_hermes "fc1-clock" healthy ""
  local instr; instr="$(instr_for fc1-clock)"
  rm -rf "$FC1_SB"; mkdir -p "$FC1_SB"
  # NO test-mode pin: the unparsable-clock exit (:1131) sits AFTER the test-mode return
  # (:1126) — under the pin it is unreachable (brief: "if injectable" — it is, WITHOUT the
  # pin; the seeded no-op row keeps the whole reconcile at rc 0)
  fixture "$BIN/fc1-clock" "" "$instr"
  PATH="$BIN/shim:$PATH" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
    wrap "$S" "$FC1_SB" "$ROOT/fc1-clock.out" "$instr"
  local rc=$?
  assert "fc1_clock_rc" "0" "$rc" "$(tail -n 3 "$ROOT/fc1-clock.out")"
  assert_contains "fc1_clock_verdict" "next-workday clock unparsable — arm SKIPPED (operator warning, dir 19)" "$(cat "$ROOT/fc1-clock.out")"
  if [ -z "$WRAPPED_PID" ]; then
    not_run "fc1_clock_rc_absent" "wrapper discovery failed — no wrapped pid captured"
  else
    assert "fc1_clock_rc_absent" "1" "$([ -e "$FC1_SB/chf-list-rc.$WRAPPED_PID" ] && echo 0 || echo 1)" \
      "I4: the unparsable-clock exit clears the probe record too (:1131)"
  fi
}
fc1_clock_leg
# leg 6: arm path (create + confirm, :1151) — LIVE arm, NO test mode (chf_leak_arm pattern:
# the fake serves a FOREIGN row until `cron create` fires, then the OWN one-shot on a
# cron-expression schedule — cron_arm_confirm classifies it fail-safe PRESENT -> confirmed)
fc1_arm_leg() {
  unset_recon_surfaces
  local armed="$ROOT/fc1-armed"; rm -f "$armed"
  fc_hermes "fc1-arm" armstate "$armed"
  local instr; instr="$(instr_for fc1-arm)"
  rm -rf "$FC1_SB"; mkdir -p "$FC1_SB"
  fixture "$BIN/fc1-arm" "" "$instr"
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
    wrap "$S" "$FC1_SB" "$ROOT/fc1-arm.out" "$instr"
  local rc=$?
  assert "fc1_arm_rc" "0" "$rc" "$(tail -n 3 "$ROOT/fc1-arm.out")"
  assert_contains "fc1_arm_verdict" "11:01 return one-shot ARMED + installation confirmed" "$(cat "$ROOT/fc1-arm.out")" \
    "the leg exercised the LIVE arm path (create + confirm fired — the post-sweep confirm fetch the :1151 clear owns)"
  if [ -z "$WRAPPED_PID" ]; then
    not_run "fc1_arm_rc_absent" "wrapper discovery failed — no wrapped pid captured"
  else
    assert "fc1_arm_rc_absent" "1" "$([ -e "$FC1_SB/chf-list-rc.$WRAPPED_PID" ] && echo 0 || echo 1)" \
      "I4: the arm-path confirm record is cleared at :1151 — no leak after a normal arm reconcile"
  fi
}
fc1_arm_leg

# =======================================================================================
# FC2 — rcpos fail-close: self-owned REAL-$$ unreadable plant (contract D3)
# =======================================================================================
FC2_SB="$(mktemp -d "$ROOT/fc2-sb.XXXXXXXX")"
fc2_leg() {
  unset_recon_surfaces
  fc_hermes "fc2" drift ""   # drift listing: the fetch's own class-1 write is blocked by the 555 gate -> the class is recovered from the PLANT (2)
  local instr; instr="$(instr_for fc2)"
  fixture "$BIN/fc2" "testmode" "$instr"   # seeded no-op row: NO restore send — the leg observes the cron-leg record path only
  rm -rf "$FC2_SB"; mkdir -p "$FC2_SB"
  # run 1 (writable discovery run): wrapper discovers the pid and execs the controller
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
    wrap "$S" "$FC2_SB" "$ROOT/fc2-1.out" "$instr"
  local rc1=$?
  assert "fc2_run1_rc" "0" "$rc1" "$(tail -n 3 "$ROOT/fc2-1.out")"
  if [ -z "$WRAPPED_PID" ]; then
    skip "fc2_plant_reads_through_gate" "wrapper discovery failed — the pid-keyed plant is unaddressable (honest SKIP, never a vacuous pass)"
    skip "fc2_no_arm" "-"
    skip "fc2_no_create" "-"
    skip "fc2_plant_survives_both" "-"
    return 0
  fi
  if [ "$(id -u)" = "0" ]; then
    skip "fc2_plant_reads_through_gate" "a root harness ignores the 555 record-write gate (the controller would STOMP the plant; the control would be vacuous)"
    skip "fc2_no_arm" "-"
    skip "fc2_no_create" "-"
    skip "fc2_plant_survives_both" "-"
    return 0
  fi
  rm -f "$ROOT/fc-calls" "$S/.cron_1101_armed"   # fresh ledger BEFORE the gated run: the no-create assert counts ONLY the gated run's calls
  # plant rides INSIDE the gated wrapper at the exec'd controller's OWN pid (the suite's
  # MEDIUM-r2 resolution of the fence's unaddressable cross-run plant: the pid-fabricating
  # exec sandbox cannot address a plant written by the harness at run N-1's pid)
  FC_ARM_555="$FC2_SB" FC_PLANT='2' FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
    wrap "$S" "$FC2_SB" "$ROOT/fc2-2.out" "$instr"
  local rc2=$? K
  K="$FC2_SB/chf-list-rc.$WRAPPED_PID"
  assert "fc2_run2_rc" "0" "$rc2" "$(tail -n 3 "$ROOT/fc2-2.out")"
  assert_contains "fc2_plant_reads_through_gate" "SURFACE FAULT (listing fetch failed)" "$(cat "$ROOT/fc2-2.out")" \
    "M-2 POSITIVE (D3): the self-owned REAL-\$\$-keyed unreadable plant MUST be read through the ownership gate — its class 2 must NAME the verdict a SURFACE fault (record unread -> the fetch's own drift class 1 would print PARSE FAULT instead)"
  assert "fc2_no_arm" "0" "$(grep -c 'test mode: arm recorded' "$ROOT/fc2-2.out" 2>/dev/null)" \
    "I1 fail-close: the planted surface class must SKIP the 11:01 arm (no marker, no cron create)"
  assert "fc2_no_create" "0" "$(grep -c 'cron create' "$ROOT/fc-calls" 2>/dev/null)" \
    "no cron create on a FAULTed survey (fail-closed, foreign jobs untouched)"
  assert "fc2_plant_survives_both" "present:2" \
    "$( [ -f "$K" ] && printf 'present' || printf 'absent' ):$( [ -f "$K" ] && cat "$K" || printf 'x' )" \
    "the plant survives the gated run byte-identical (content 2): unreadable records are never cleaned NOR overwritten"
}
fc2_leg

# =======================================================================================
# FC3 — I6 sweep liveness (EXPECTED RED on a28b471 — the discriminator; keep red)
# =======================================================================================
if [ "$(id -u)" = "0" ]; then
  skip "fc3_live_plant_stands" "fc3 runs rootless only (root cannot model the EPERM ambiguity)"
  skip "fc3_dead_plant_swept" "-"
  skip "fc3_ambiguous_plant_stands" "-"
else
FC3_SB="$(mktemp -d "$ROOT/fc3-sb.XXXXXXXX")"
fc3_leg() {
  unset_recon_surfaces
  fc_hermes "fc3" healthy ""
  local instr; instr="$(instr_for fc3)"
  rm -rf "$FC3_SB"; mkdir -p "$FC3_SB"
  fixture "$BIN/fc3" "testmode" "$instr"   # healthy verdict run (seeded no-op row): passes the verdict-window sweep line (:1114)
  ensure_live_pid
  local LP="$STUB_PID" DP AP
  DP=$(sh -c 'exit 0' & echo $!)     # DEAD plant: a finished (reaped) child
  local guard=0; while kill -0 "$DP" 2>/dev/null && [ "$guard" -lt 20 ]; do sleep 0.1; guard=$((guard+1)); done
  AP="$(ps -axo uid=,pid= 2>/dev/null | awk -v me="$(id -u)" '$1 != me { print $2; exit }')"  # AMBIGUOUS: another uid's pid -> kill -0 fails EPERM-class ("potentially live" under I6)
  printf '1' > "$FC3_SB/chf-list-rc.$LP"
  printf '1' > "$FC3_SB/chf-list-rc.$DP"
  [ -n "$AP" ] && printf '1' > "$FC3_SB/chf-list-rc.$AP"
  touch -t 2001010101 "$FC3_SB/chf-list-rc.$LP" "$FC3_SB/chf-list-rc.$DP"   # stale mtimes: eligibility (pre-I6) = mtime at-or-before the run's start
  [ -n "$AP" ] && touch -t 2001010101 "$FC3_SB/chf-list-rc.$AP"
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
    wrap "$S" "$FC3_SB" "$ROOT/fc3.out" "$instr"
  local rc=$?
  assert "fc3_rc" "0" "$rc" "$(tail -n 3 "$ROOT/fc3.out")"
  assert_contains "fc3_verdict_clean" "list parse: ok" "$(cat "$ROOT/fc3.out")" \
    "the run reached the verdict-window sweep line with all three plants in place (healthy empty table)"
  assert "fc3_live_plant_stands" "1" "$([ -e "$FC3_SB/chf-list-rc.$LP" ] && echo 1 || echo 0)" \
    "I6: a LIVE pid-named plant (chf-list-rc.<live-pid>) must NEVER be swept (mtime alone does not prove the owning controller exited) — EXPECTED RED on a28b471 (mtime-only sweep deletes it)"
  assert "fc3_dead_plant_swept" "0" "$([ -e "$FC3_SB/chf-list-rc.$DP" ] && echo 1 || echo 0)" \
    "a DEAD pid-named stale leak MUST be swept (the only sweep-eligible class)"
  if [ -n "$AP" ]; then
    assert "fc3_ambiguous_plant_stands" "1" "$([ -e "$FC3_SB/chf-list-rc.$AP" ] && echo 1 || echo 0)" \
      "I6 amendment: ANY liveness-probe ambiguity (EPERM-class kill -0) means POTENTIALLY LIVE — NEVER delete (current mtime-only sweep deletes: expected red)"
  else
    not_run "fc3_ambiguous_plant_stands" "no other-uid process found to model the EPERM ambiguity on this host"
  fi
}
fc3_leg
fi

# =======================================================================================
# FC4 — parallel controllers: coexistence mid-flight + I4 after both normal exits
# =======================================================================================
FC4_SB="$(mktemp -d "$ROOT/fc4-sb.XXXXXXXX")"
fc4_leg() {
  unset_recon_surfaces
  fc_hermes "fc4" dead "" ""
  fc_hermes "fc4-slow" dead "" "5"
  local instr; instr="$(instr_for fc4)"
  local SERVED1 SERVED2
  fixture "$BIN/fc4-slow" "testmode" "$instr"   # controller 1's served dir; SLOW fake (sleep 5 in cron list) holds it open across controller 2's verdict-window sweep. Two served dirs: the single-flight lock is PER SERVED DIR (a shared dir would FATAL the second controller)
  SERVED1="$S"
  fixture "$BIN/fc4" "testmode" "$instr"   # controller 2's served dir (fast fake)
  SERVED2="$S"
  rm -rf "$FC4_SB"; mkdir -p "$FC4_SB"
  local d1="$ROOT/fc4-disc1" d2="$ROOT/fc4-disc2"
  rm -f "$d1" "$d2" "$ROOT/fc4-1.out" "$ROOT/fc4-2.out" "$ROOT/fc4-1.rc" "$ROOT/fc4-2.rc"
  # two concurrent wrapped reconciles (~1s stagger), each with its OWN discovery file
  wrap_disc() {  # wrap_disc <disc> <served> <sb> <log> <instr>
    local disc="$1" served="$2" sb="$3" log="$4" instr="$5" rc=0
    sanitize_session_env   # belt: the FC4 leg runs in its own ( ... ) & subshell
    env FK_READ_TEXT="${FK_READ_TEXT:-}" SET_CONFIRM_POLL_N="${SET_CONFIRM_POLL_N:-}" SET_CONFIRM_POLL_SECS="${SET_CONFIRM_POLL_SECS:-}" TMPDIR="$sb" \
      bash -c 'printf "%s" "$$" > "$3"
exec "$1" "$2" reconcile cron "$4" 1m' _ "$CC" "$served" "$disc" "$instr" > "$log" 2>&1 || rc=$?
    return "$rc"
  }
  ( FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
      wrap_disc "$d1" "$SERVED1" "$FC4_SB" "$ROOT/fc4-1.out" "$instr"; echo $? > "$ROOT/fc4-1.rc" ) &
  local P1=$!
  sleep 1
  ( FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
      wrap_disc "$d2" "$SERVED2" "$FC4_SB" "$ROOT/fc4-2.out" "$instr"; echo $? > "$ROOT/fc4-2.rc" ) &
  local P2=$!
  # STALE LEAK at controller 1's pid (its $$ is knowable via its discovery file as soon as
  # it execs): controller 2 starts ~1s later and sweeps every owned chf-list-rc.* with an
  # mtime at-or-before ITS start (the r3b rule — the I6 probe must further require the owner
  # DEAD). A sweep that runs while controller 1 still lives is the mutation FC4 exposes.
  local i p1=0
  for i in $(seq 1 150); do
    p1="$(cat "$d1" 2>/dev/null || true)"
    [ -n "$p1" ] && break
    sleep 0.1
  done
  [ -n "$p1" ] && printf '1' > "$FC4_SB/chf-list-rc.$p1"
  # mid-flight sample: the stale plant must SURVIVE every sweep controller 2 performs while
  # controller 1 is STILL LIVE (post-hoc-visible proof of coexistence mid-flight); the
  # earliest instant BOTH controllers are live is sampled alongside for coverage.
  local both=0 planted=0
  for i in $(seq 1 150); do
    local p2
    p2="$(cat "$d2" 2>/dev/null || true)"
    if [ -n "$p1" ] && [ -n "$p2" ] && kill -0 "$p1" 2>/dev/null && kill -0 "$p2" 2>/dev/null; then
      both=1
      [ -e "$FC4_SB/chf-list-rc.$p1" ] && planted=1 && break
    fi
    kill -0 "$P1" 2>/dev/null || { [ -s "$ROOT/fc4-1.rc" ] && break; }
    kill -0 "$P2" 2>/dev/null || { [ -s "$ROOT/fc4-2.rc" ] && break; }
    sleep 0.1
  done
  wait "$P1" "$P2" 2>/dev/null || true
  local rc1 rc2; rc1="$(cat "$ROOT/fc4-1.rc" 2>/dev/null || echo 9)"; rc2="$(cat "$ROOT/fc4-2.rc" 2>/dev/null || echo 9)"
  assert "fc4_rc_both" "0:0" "$rc1:$rc2" "$(tail -n 2 "$ROOT/fc4-1.out"; tail -n 2 "$ROOT/fc4-2.out")"
  assert "fc4_records_coexist_midflight" "1" "$planted" \
    "I6: the stale chf-list-rc.<p1> plant survived every sweep controller 2 performed while controller 1 (pid p1, discovered via its exec wrapper) was STILL LIVE — the LIVE peer's record stands mid-flight"
  assert "fc4_no_records_after_both_exit" "0" \
    "$(find "$FC4_SB" -maxdepth 1 -name 'chf-list-rc.*' 2>/dev/null | wc -l | tr -d ' ')" \
    "I4 + I6 tail: after BOTH normal exits NO records remain (controller 2's post-exit sweep collects the stale leak once its owner is dead)"
}
fc4_leg

# =======================================================================================
# FC5 — deterministic gate-window: the scheduler's window checker at FIXED times
# (seam reuse: the checker is extracted verbatim from install_scheduler.sh window_hold; the
# ONLY test-side seams are SEAM_TZ — the suite's documented pin — and a now() override that
# monkeypatches datetime.datetime.now inside the probe subprocess. No host-clock search, no
# zoneinfo hunting, no production seam invented.)
# =======================================================================================
WIN_CHECKER="$ROOT/winchecker.py"
awk '/python3 - <<.PY./{f=1;next} f&&/^PY$/{exit} f{print}' "$SCRIPT_DIR/install_scheduler.sh" > "$WIN_CHECKER"
if [ -s "$WIN_CHECKER" ]; then
  export __FC_WIN="$WIN_CHECKER"
  fc5_run() {  # fc5_run <SEAM_TZ> <FAKE_NOW-ISO> -> checker stdout
    SEAM_TZ="$1" FAKE_NOW="$2" "$REAL_PY" - <<'PY' 2>&1
import os
_real_datetime = __import__("datetime").datetime
class _DT(_real_datetime):
    @classmethod
    def now(cls, tz=None):
        n = _real_datetime.fromisoformat(os.environ["FAKE_NOW"])
        return n.astimezone(tz) if tz else n
import datetime
datetime.datetime = _DT
exec(compile(open(os.environ["__FC_WIN"]).read(), "winchecker", "exec"))
PY
  }
  # anchors pinned to REAL calendar weekdays (2026-12-21 = Monday, 2026-12-19 = Saturday)
  assert_contains "fc5_inwindow_holds" "__INWINDOW__" "$(fc5_run "Europe/Warsaw" "2026-12-21T09:30:00+01:00")" \
    "Monday 09:30 inside the 07:00-11:01 window -> the gate HOLDS (fixed time, no zoneinfo search)"
  assert "fc5_outside_clears" "" "$(fc5_run "Europe/Warsaw" "2026-12-21T14:00:00+01:00")" \
    "Monday 14:00 outside the window -> clean empty output is the ONLY gate-clear (A9 contract)"
  assert "fc5_weekend_clears" "" "$(fc5_run "Europe/Warsaw" "2026-12-19T09:30:00+01:00")" \
    "Saturday 09:30 (inside clock range, non-weekday) -> gate-clear (weekday() < 5 required)"
  assert "fc5_window_edge_excluded" "" "$(fc5_run "Europe/Warsaw" "2026-12-21T11:01:00+01:00")" \
    "Monday 11:01 sharp = window END -> start <= now < end excludes the edge (gate-clear)"
  assert_contains "fc5_checker_fault_holds" "held: window (checker fault:" "$(fc5_run "/nonexistent/badtz" "2026-12-21T09:30:00+01:00")" \
    "A8 M1 fail-closed: an unresolvable zone key (ValueError) must HOLD with the reason named, never open the gate"
  unset __FC_WIN
else
  not_run "fc5_inwindow_holds" "window checker not extracted from install_scheduler.sh"
  not_run "fc5_outside_clears" "-"
  not_run "fc5_weekend_clears" "-"
  not_run "fc5_window_edge_excluded" "-"
  not_run "fc5_checker_fault_holds" "-"
fi

# =======================================================================================
# FC6 — coverage inventory: EVERY d4aeb89 leg name must remain in test_campaign_controller.sh
# (baseline copied EXACTLY from the d4aeb89 PASS inventory,
# plans/autonomy-restore/aro_evidence/t1/harness_run_d4aeb89_coordinator.log;
# green-receipt reference: t1fix_green_on_tip.txt = 755/0/3 @ d2a9bed. The a28b471 MEDIUM-r2
# rewrite RETIRED the rcpos asserts from the RUNTIME (honest SKIPs) — this inventory is the
# SOURCE-level guard: no removal/rename of any pinned leg name; grep runs on source text.)
# =======================================================================================
FC6_BASELINE="chf_rcpos_read_applied
chf_rcpos_no_arm
chf_rcpos_no_create
chf_rcpos_class_kept
chf_rcpos_record_stands
chf_rcpos_no_create_keep2
chf_rcneg_verdict_clean
chf_rcneg_arm_proceeds
chf_rcneg_no_create
chf_rcneg_dangling_stands
chf_rcneg_content_isolated
chf_rcneg_plant_survives_isolation
chf-rc-pos_harness
chf-rc-neg_harness
chf-rc-pos_rc
chf-rc-neg_rc
chf-rc-pos_keep2_rc
chf-rc-neg_isolated_rc
lig_gatewin_armed
lig_gatewin_hold_window
lig_gatewin_zero_sends
lig_gatewinbad_armed
lig_gatewinbad_hold_fault_named
lig_gatewinbad_zero_sends
lig_gatewinclr_armed
lig_gatewinclr_installs
lig_gatewinclr_send_happened"
while IFS= read -r n; do
  [ -n "$n" ] || continue
  if grep -qF -- "$n" "$SUITE"; then
    PASS=$((PASS+1)); echo "PASS fc6_${n}"
  else
    FAIL=$((FAIL+1)); echo "FAIL fc6_${n}: baseline leg name (d4aeb89 inventory) ABSENT from test_campaign_controller.sh — no removal/rename allowed"
  fi
done <<EOF6
$FC6_BASELINE
EOF6

# =======================================================================================
results
exit 0   # FC3 is EXPECTED red on a28b471 — the FROZEN summary line is the contract, never the exit code
