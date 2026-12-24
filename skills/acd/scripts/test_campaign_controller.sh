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

PASS=0; FAIL=0; SKIP=0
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
  # re-kill any detached scheduler left polling a deleted fixture served dir
  # (HUP is sufficient: the schedulers own no lock; ignore when none remain)
  pkill -HUP -f "install_scheduler.sh $ROOT" 2>/dev/null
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
    # lig t1 S2 cross-check knobs (ride the controller env like every FK_*):
    #   FK_SHOW_STATE      places[].state (default rid-test _meta behavior unchanged; idle probe = "done")
    #   FK_SHOW_UNSETTLED  journal.unsettled_items (default 0)
    #   FK_SHOW_TURNLAST   journal.latest_turn_lifecycle (default "completed" = positively idle)
    #   FK_SHOW_FAIL=1     the probe FAILS (non-zero exit / garbage) = unknown S2 = hold
    #   FK_SHOW_PLACERID   places[].runtimeId (default "rid-test" = pinned; "other-rid"
    #                      emulates a place from a FOREIGN runtime = hold, B6/OCR fix 4/A12:
    #                      a PRESENT-but-mismatched place runtimeId must never pass)
    # The DEFAULT (no knobs) keeps the legacy `_meta.runtimeId` shape byte-identical:
    # runtime-binding checks only read _meta, and s2_idle's default journal payload is
    # positively idle (state done, 0 unsettled, completed) — but legacy callers never
    # consult s2_idle, so nothing changes for them.
    # A12 FK_SHOW_REALSHAPE=1: the REAL live host shape — envelope _meta at the TOP level,
    # places with NO runtimeId key at all, NO journal key at all (s2_idle must pin on the
    # envelope and fall back to the hermes state.db for the journal facts).
    # A12 FK_SHOW_NOJOURNAL=1: legacy _meta-in-result shape but WITHOUT the journal key
    # (journal fallback fires; per-place runtimeId pin still enforced).
    if [ -n "${FK_SHOW_FAIL:-}" ]; then echo "probe failure: simulated orca outage" >&2; exit 1; fi
    # A9 FK_SHOW_OKFALSE=1: the REAL error envelope captured live (evidence runtimeid-invest/):
    # the CLI exits 1 with an ok:false envelope; identity evidence is the PARSED
    # _meta.runtimeId, so the rc/ok flag never vetoes it (t1-fix matrix below, cell 34a).
    if [ -n "${FK_SHOW_OKFALSE:-}" ]; then
      # t1-fix: when _meta.runtimeId == pin the gate PROCEEDS (cell 34a); absent/null
      # runtimeId refuses fail-closed ((34)/(34n) below). The gate decides on the PARSED
      # runtimeId only.
      printf '{"id": "5a66c278-7c7f-441f-b220-f4d35e868349", "ok": false, "error": {"code": "agent_provider_id", "message": "local-0f79553c is the agent OWN conversation id, not its Orca session ID. Address it as orca_session_id:185a0c5a-d3da-46f2-8f76-91210c372b87."}, "_meta": {"runtimeId": "%s"}}\n' "${FK_SHOW_RUNTIME:-rid-test}"
      exit 1
    fi
    # t1-fix FK_SHOW_NORIDENV=1: ok:false envelope with NO runtimeId KEY at all (absent
    # evidence = unconfirmed -> REFUSED 3).
    if [ -n "${FK_SHOW_NORIDENV:-}" ]; then
      printf '{"id": "5a66c278-7c7f-441f-b220-f4d35e868349", "ok": false, "error": {"code": "agent_provider_id", "message": "local-0f79553c is the agent OWN conversation id, not its Orca session ID. Address it as orca_session_id:185a0c5a-d3da-46f2-8f76-91210c372b87."}, "_meta": {}}\n'
      exit 1
    fi
    # t1-fix FK_SHOW_NULLRID=1: ok:false envelope whose _meta.runtimeId is NULL (no evidence).
    if [ -n "${FK_SHOW_NULLRID:-}" ]; then
      printf '{"id": "5a66c278-7c7f-441f-b220-f4d35e868349", "ok": false, "error": {"code": "agent_provider_id", "message": "local-0f79553c is the agent OWN conversation id, not its Orca session ID. Address it as orca_session_id:185a0c5a-d3da-46f2-8f76-91210c372b87."}, "_meta": {"runtimeId": null}}\n'
      exit 1
    fi
    # t1-fix FK_SHOW_GARBAGE=1: rc=1 with NON-JSON stdout (no parsable evidence).
    if [ -n "${FK_SHOW_GARBAGE:-}" ]; then
      echo "orca: agent show failed (provider-id addressing error, human-readable text)"
      exit 1
    fi
    # FK_SHOW_NORID=1: the place carries NO runtimeId key at all (legacy shape, B6/OCR fix 4
    # missing case = hold there); FK_SHOW_PLACERID overrides the place's runtimeId value.
    if [ -n "${FK_SHOW_REALSHAPE:-}" ]; then
      printf '{"id": "x", "ok": true, "result": {"orcaSessionId": "c", "kind": "chat", "places": [{"orcaSessionId": "c", "kind": "chat", "agent": "hermes", "state": "%s", "worktreeId": "w", "workspace": "ws", "repo": "r"}]}, "_meta": {"runtimeId": "%s"}}\n' \
        "${FK_SHOW_STATE:-done}" "${FK_SHOW_RUNTIME:-rid-test}"
    elif [ -n "${FK_SHOW_NOJOURNAL:-}" ]; then
      printf '{"result": {"_meta": {"runtimeId": "%s"}, "places": [{"state": "%s", "runtimeId": "%s"}]}}\n' \
        "${FK_SHOW_RUNTIME:-rid-test}" "${FK_SHOW_STATE:-done}" "${FK_SHOW_PLACERID:-rid-test}"
    elif [ -n "${FK_SHOW_NORID:-}" ]; then
      printf '{"result": {"_meta": {"runtimeId": "%s"}, "places": [{"state": "%s"}], "journal": {"unsettled_items": %s, "latest_turn_lifecycle": "%s"}}}\n' \
        "${FK_SHOW_RUNTIME:-rid-test}" "${FK_SHOW_STATE:-done}" "${FK_SHOW_UNSETTLED:-0}" "${FK_SHOW_TURNLAST:-completed}"
    else
      printf '{"result": {"_meta": {"runtimeId": "%s"}, "places": [{"state": "%s", "runtimeId": "%s"}], "journal": {"unsettled_items": %s, "latest_turn_lifecycle": "%s"}}}\n' \
        "${FK_SHOW_RUNTIME:-rid-test}" "${FK_SHOW_STATE:-done}" "${FK_SHOW_PLACERID:-rid-test}" "${FK_SHOW_UNSETTLED:-0}" "${FK_SHOW_TURNLAST:-completed}"
    fi;;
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
    if [ -n "${FK_MUTATE_DB:-}" ] && [ -n "${FK_DB:-}" ] && [ "${FK_NODE_MUTATE:-0}" != "1" ]; then
      # FK_NODE_MUTATE=1 (aro t1 A5): defer the mutation to the fake NODE (send-time) — the
      # fixture needs the row UNCHANGED until the controller's pre-send revalidation, then the
      # gateway-emulating node applies it, so the post-send confirm poll exercises the real tiebreak.
      KEY="${FK_MUTATE_DB%%|*}"; REST="${FK_MUTATE_DB#*|}"
      FIELD="${REST%%|*}"; VAL="${REST#*|}"
      # lig t1 A4 bugfix: "@WIRE_PROMPT" is a fake-NODE marker (writes the row with the
      # actual sent prompt at send time); fake-orca must NOT write it (it only sees chat tails).
      [ "$FIELD" = "prompt" ] && [ "$VAL" = "@WIRE_PROMPT" ] && { printf '{"result": {"entries": []}}\n'; exit 0; }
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
    fi
    # FK_MESSAGES "<session>|<ts-offset-secs-from-now>|<content>[|<role>]": append rows to the
    # `messages` table on EVERY read (B6/OCR fix 5 fixtures: durable opener/reply rows). Default
    # role = user; the settled tail usually contains the same text.
    if [ -n "${FK_MESSAGES:-}" ] && [ -n "${FK_DB:-}" ]; then
      M_SESS="${FK_MESSAGES%%|*}"; M_REST="${FK_MESSAGES#*|}"
      M_TS="${M_REST%%|*}"; M_MID="${M_REST#*|}"
      M_CONTENT="${M_MID%%|*}"; M_ROLE="user"
      case "$M_MID" in *"|"*) M_ROLE="${M_MID#*|}";; esac
      sqlite3 "$FK_DB" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('$M_SESS', '$M_ROLE', '$M_CONTENT', $(python3 -c "import time;print(time.time()+$M_TS)"));" 2>/dev/null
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
# FK_MUTATE_DB "@WIRE_PROMPT" (lig t1 A4 bugfix): the REAL gateway writes the durable loop
# row AT SEND TIME with the exact sent wire prompt (interval token + flags stripped). The
# scheduler's gated child sends a MATERIALIZED temp instruction file, so a fixture that
# pins the original path can never match — the marker tells the fake node to write the
# row with the ACTUAL sent prompt instead. fake-orca skips FK_MUTATE_DB for the marker.
if [ -n "${FK_MUTATE_DB:-}" ] && [ -n "${FK_DB:-}" ]; then
  MKEY="${FK_MUTATE_DB%%|*}"; MREST="${FK_MUTATE_DB#*|}"; MFIELD="${MREST%%|*}"; MVAL="${MREST#*|}"
  if [ "$MFIELD" = "prompt" ] && [ "$MVAL" = "@WIRE_PROMPT" ]; then
    W="${TEXT#/loop }"; WIRE="${W#* }"; WIRE="${WIRE% --later --forever}"; WIRE="${WIRE% --forever}"   # f123 F3: the restore template drops --later (immediate first tick) — strip "--later --forever" FIRST, then bare "--forever" (order matters: bare-first leaves a dangling --later)
    WESC="${WIRE//\'/\'\'}"   # SQL literal escaping (single quotes doubled)
    # M1/M3 (ocr r2): the write carries the ACTUAL wire interval (the first token of the
    # remainder IS the interval; convert m/h/s forms to seconds like parse_interval_secs) —
    # fixtures asserting durable-interval re-arms must see the real value, not a hardcoded 60.
    # f123 F3: W strips the flags BEFORE the WINT token check, so the interval token still
    # validates identically for --later and --later-less sends (the F3 flag change is
    # invisible here by construction).
    # ocr r3 low: validate the token — unhandled forms (compound/fractional/plain-seconds/
    # unknown unit) fail the fixture LOUDLY instead of asserting a wrong interval_seconds.
    # FIX-ROUND-2 r2 LOW: FK_WIRE_SECS overrides the parsed seconds — a fractional explicit
    # interval ("1.5m") cannot ride the <num><unit> arithmetic (bash has no float math);
    # pass the BARE number ("90", NOT "90.0" — the SQL build below appends ".0" itself) and
    # the row carries the gateway's fractional shape exactly (defaults untouched).
    if [ -n "${FK_WIRE_SECS:-}" ]; then
      WSECS="$FK_WIRE_SECS"
    else
    WINT="${W%% *}"; case "$WINT" in
      [0-9]*[hms]) case "$WINT" in
        *[!0-9hms]*|*[hms][0-9hms]*|0[hms]|0[0-9]*) echo "FATAL: fixture WINT '$WINT' not a plain nonzero <num><h|m|s> token (A8 low: 0s/0m writes a meaningless 0.0 row; a leading zero hits bash octal arithmetic)" >&2; exit 2;;
      esac;;
      *) echo "FATAL: fixture WINT '$WINT' not a plain nonzero <num><h|m|s> token" >&2; exit 2;;
    esac
    case "$WINT" in
      *h) WSECS=$(( ${WINT%h} * 3600 ));;
      *m) WSECS=$(( ${WINT%m} * 60 ));;
      *s) WSECS=$(( ${WINT%s} ));;
    esac
    fi
    # aro t1: FK_WIRE_STATUS emulates the gateway writing the row FRESH at send time — a restore
    # re-arm REPLACES the old row wholesale (M1, ocr r2: the old ON CONFLICT json_set merge kept
    # stale ticks_fired/max_ticks/paused_reason from the seeded row, so a controller regression
    # that forgot to reset the tick budget was untestable — the fixture itself preserved it).
    # The gateway's re-arm write carries max_ticks=0 (`set --forever`) — modeled here exactly.
    # ocr r2 low: FK_WIRE_STATUS validated (a typo must fail the fixture loudly, not no-op) and
    # sqlite3's stderr surfaces with a rc check. A8 low (ocr r5): ONE printf seam — the tick
    # fields differ per branch, the SQL construction/rc-check are shared (no copy-paste drift).
    case "${FK_WIRE_STATUS:-}" in active|paused|cleared|done|"") ;; *) echo "FATAL: bad FK_WIRE_STATUS '$FK_WIRE_STATUS'" >&2; exit 2;; esac
    MKEYESC="${MKEY//\'/\'\'}"   # ocr r3 low: quote-double key like WESC
    EXTRA=""; [ -n "${FK_WIRE_STATUS:-}" ] && EXTRA=", 'ticks_fired', 0, 'max_ticks', 0"
    printf -v MSQL "INSERT INTO state_meta VALUES(%s, json_object('prompt', %s, 'status', '%s', 'mode', 'interval', 'interval_seconds', %s%s)) ON CONFLICT(key) DO UPDATE SET value = excluded.value;" "'$MKEYESC'" "'$WESC'" "${FK_WIRE_STATUS:-active}" "${WSECS}.0" "$EXTRA"
    sqlite3 "$FK_DB" "$MSQL" || { echo "FATAL: fixture wire write failed (sqlite3 rc $?) — SQL was: $MSQL" >&2; exit 2; }
  elif [ -n "${FK_DB:-}" ] && [ "${FK_NODE_MUTATE:-0}" = "1" ]; then
    # aro t1 A5: generic send-time mutation (gateway emulation for resume/stop shapes) — the row
    # must stay UNCHANGED through the controller's pre-send revalidation, then flip here.
    NKEY="${FK_MUTATE_DB%%|*}"; NREST="${FK_MUTATE_DB#*|}"; NFIELD="${NREST%%|*}"; NVAL="${NREST#*|}"
    NKEYESC="${NKEY//\'/\'\'}"; NVALESC="${NVAL//\'/\'\'}"   # ocr r3 low: quote-double like WESC
    if [ "$NFIELD" = "status" ]; then
      printf -v NSQL "UPDATE state_meta SET value = json_set(value, '\$.%s', json_quote('%s')) WHERE key = %s;" "$NFIELD" "$NVALESC" "'$NKEYESC'"
    else
      printf -v NSQL "INSERT INTO state_meta VALUES('%s', json('{\"prompt\": \"\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 60.0}')) ON CONFLICT(key) DO UPDATE SET value = json_set(value, '\$.%s', json_quote('%s'));" "$NKEYESC" "$NFIELD" "$NVALESC"
    fi
    sqlite3 "$FK_DB" "$NSQL" || { echo "FATAL: fixture node mutation failed (sqlite3 rc $?)" >&2; exit 2; }
  fi
fi
  echo "SENT ok: (fake)"
FAKE
chmod +x "$FAKE_NODE"

# A8 M3 knob: FK_EXIT1_NOTOKEN <n> — exit 1 WITHOUT any VERDICT token on the first n sends
# (the controller's unclassified send-fault path); later sends succeed normally. 0/unset
# never fires. One counter per test root; the fixture resets it by deleting the counter.
cat >> "$FAKE_NODE" <<'FAKE'
N=$(($(cat "$A8_ROOT/.sendn" 2>/dev/null || echo 0) + 1)); printf '%s' "$N" > "$A8_ROOT/.sendn"
if [ -n "${FK_EXIT1_NOTOKEN:-}" ] && [ "$N" -le "$FK_EXIT1_NOTOKEN" ]; then
  echo "FATAL: simulated send fault (no VERDICT token)" >&2
  exit 1
fi
FAKE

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

# A6: resolve a REAL node PATH-independently — the harness may be invoked from a shell whose
# PATH already fronts a fake/stub node (probe sessions do); command -v would find the stub
# and the M1 chat-send cases would test the stub, not the JS. Order: absolute Homebrew/int
# prefixes, then the caller's node IF it reports a real version (v-prefixed; the fake echoes
# "SENT ok"), else skip (documented SKIP path).
REAL_NODE=""
for CAND in /opt/homebrew/bin/node /usr/local/bin/node; do
  [ -x "$CAND" ] && REAL_NODE="$CAND" && break
done
if [ -z "$REAL_NODE" ]; then
  RCAND="$(command -v node 2>/dev/null || true)"
  [ -n "$RCAND" ] && [ "$("$RCAND" --version 2>/dev/null | head -c1)" = "v" ] && REAL_NODE="$RCAND"
fi
export PATH="$BIN:$PATH"

# A8 M2 (ocr r5): the controller FAILS CLOSED on an unpinned hermes binary now (the ambient
# PATH fallback is gone), so EVERY fixture must carry the pin through the SERVED channel.
# This loud-fatal fake is the default pin, written once here and appended to campaign-chat.env
# by new_fixture; cron-arm fixtures that need a LISTING fake override the pin AFTER new_fixture
# (a sourced env file applies assignments in order — last one wins).
cat > "$BIN/fake-hermes" <<'FH'
#!/bin/bash
echo "FATAL: live hermes call in test mode" >&2
exit 2
FH
chmod +x "$BIN/fake-hermes"

# --- fd r6 round2: ROOT-wide fixture orca store + bridge-pair planter ----------------
# Bridge-shape fixture cells (HERMES_CHAT_ID pinned != CAMPAIGN_CHAT_ID) need the same
# live-verified same-chat chain the controller's pair gate re-checks (G1): an orca
# agent_session_records row whose GENERATED adopted_native_id == the resolution pin.
# One shared store under $ROOT, opened READ-ONLY by the controller — no live store touched.
FXORCA="$ROOT/agent-session-domain.db"
sqlite3 "$FXORCA" "CREATE TABLE agent_session_records (session_id TEXT PRIMARY KEY, record_json TEXT NOT NULL, adopted_native_id TEXT GENERATED ALWAYS AS (CASE WHEN json_valid(record_json) THEN COALESCE(json_extract(record_json,'\$.providerHandleChain[#-1].handle.nativeId'), json_extract(record_json,'\$.providerHandleChain[#-1].handle.sessionId'), json_extract(record_json,'\$.providerHandleChain[#-1].handle.threadId')) END) VIRTUAL);" \
  "INSERT INTO agent_session_records VALUES('orca-sess-xyz', '{\"providerHandleChain\": [{\"handle\": {\"nativeId\": \"local-xyz\"}}]}');" \
  "INSERT INTO agent_session_records VALUES('orca-sess-nomatch', '{\"providerHandleChain\": [{\"handle\": {\"nativeId\": \"local-nomatch\"}}]}');"

# hermes_pair_for <resolution-id> — plant a VALID provisioned_pair.json in $S for the
# CURRENT fixture: route = resolution pin, send = the served CAMPAIGN_CHAT_ID (the gate's
# T4), probe = the wrapper record whose adopted_native_id == route (G1), provenance =
# the fixture's gateway row (G3). Harness-only provisioning: the controller stays
# consume-only (test_pair_ab.sh's controller_consumes_only guard keeps that contract).
hermes_pair_for() {  # hermes_pair_for <resolution_id>
  local route="$1" campaign gw_row probe
  campaign="$(sed -n "s/^CAMPAIGN_CHAT_ID='\(.*\)'\$/\1/p" "$S/campaign-chat.env")"
  gw_row=$(printf ".param init\n.param set :chat '%s'\nSELECT id FROM sessions WHERE chat_id = :chat ORDER BY started_at DESC LIMIT 1;\n" "$route" \
    | sqlite3 "$FXSTATE" 2>/dev/null) || { echo "FATAL: hermes_pair_for: gateway sessions read failed" >&2; exit 2; }
  probe=$(printf ".param init\n.param set :route '%s'\nSELECT session_id FROM agent_session_records WHERE adopted_native_id = :route;\n" "$route" \
    | sqlite3 "$FXORCA" 2>/dev/null) || { echo "FATAL: hermes_pair_for: orca records read failed" >&2; exit 2; }
  gw_row="$(printf '%s' "$gw_row" | tail -n 1)"
  [ -n "$gw_row" ] || { echo "FATAL: hermes_pair_for: no gateway sessions row for chat_id $route" >&2; exit 2; }
  [ -n "$probe" ] || { echo "FATAL: hermes_pair_for: no orca record adopts $route" >&2; exit 2; }
  # r6 round3 Class 1: the controller unsets ambient ORCA_SESSION_DB before sourcing and
  # defaults the pin to the LIVE orca store (campaign_controller.sh ~:217) — the gate's G1
  # then re-verifies the probe record against the WRONG store and refuses ("orca session
  # orca-sess-xyz does not adopt route local-xyz"). Pin THIS fixture's ROOT-wide store
  # into the served env (idempotent; new_fixture rewrites the file each fixture, the grep
  # guard keeps repeat calls append-free), so provisioning and the gate read the same records.
  grep -q '^ORCA_SESSION_DB=' "$S/campaign-chat.env" || printf "ORCA_SESSION_DB='%s'\n" "$FXORCA" >> "$S/campaign-chat.env"
  printf '{"campaign_id": "%s", "route_chat_id": "%s", "send_chat_id": "%s", "provisioned_at": "2026-12-19T00:00:00Z", "provenance": {"gateway_row_seen": {"chat_id": "%s", "session_id": "%s", "platform": "local"}, "send_probe": {"session_id": "%s"}}}\n' \
    "$campaign" "$route" "$campaign" "$route" "$gw_row" "$probe" > "$S/provisioned_pair.json"
}

OUT=""; RC=""; FXSTATE=""; S=""; FKSTATE_SNAPSHOT=""

run_cc() {  # run_cc <served> <args...> -> sets globals RC (exit code) and OUT (output).
  # Env assignments prefixed on the run_cc CALL (FK_* knobs, PATH, SEND_TIMEOUT_SECS,
  # SET_CONFIRM_*) must reach the controller subprocess. bash keeps function-call
  # prefixed assignments alive AFTER the call, so EVERY knob var is forwarded on
  # EVERY call (empty = unset-equivalent: the controller's ${VAR:-default} and the
  # fake CLI's -n guards treat "" exactly like unset — no state leaks between tests).
  # r4 M4: INSTALL_TEST_MODE is EXEMPT from this ambient forwarding — the controller
  # unsets it before sourcing campaign-chat.env (ambient must never steer a trust anchor),
  # so an ambient pass is silently dropped and the detached scheduler never sees it.
  # The served channel is the env FILE: fixtures needing test-mode arms append
  # `INSTALL_TEST_MODE='1'` to $S/campaign-chat.env (pin_install_test_mode).
  local served="$1"; shift
  OUT=$(eval "SET_CONFIRM_POLL_N=\"\${SET_CONFIRM_POLL_N:-}\" SET_CONFIRM_POLL_SECS=\"\${SET_CONFIRM_POLL_SECS:-}\" \
    SEND_TIMEOUT_SECS=\"\${SEND_TIMEOUT_SECS:-}\" FK_READ_TEXT=\"\${FK_READ_TEXT:-}\" FK_FIRST_TEXT=\"\${FK_FIRST_TEXT:-}\" \
    FK_NODE_LOG=\"\${FK_NODE_LOG:-}\" FK_POLL_LOG=\"\${FK_POLL_LOG:-}\" FK_DB=\"\${FK_DB:-}\" FK_MUTATE_DB=\"\${FK_MUTATE_DB:-}\" \
    FK_DEL_LOOP_AFTER=\"\${FK_DEL_LOOP_AFTER:-}\" FK_SHOW_RUNTIME=\"\${FK_SHOW_RUNTIME:-}\" FK_FLIP_BACK_AT=\"\${FK_FLIP_BACK_AT:-}\" \
    FK_MESSAGES=\"\${FK_MESSAGES:-}\" \
    FK_SHOW_STATE=\"\${FK_SHOW_STATE:-}\" FK_SHOW_UNSETTLED=\"\${FK_SHOW_UNSETTLED:-}\" FK_SHOW_TURNLAST=\"\${FK_SHOW_TURNLAST:-}\" \
    FK_SHOW_PLACERID=\"\${FK_SHOW_PLACERID:-}\" FK_SHOW_NORID=\"\${FK_SHOW_NORID:-}\" \
    FK_SHOW_REALSHAPE=\"\${FK_SHOW_REALSHAPE:-}\" FK_SHOW_NOJOURNAL=\"\${FK_SHOW_NOJOURNAL:-}\" \
    FK_SHOW_OKFALSE=\"\${FK_SHOW_OKFALSE:-}\" FK_SHOW_NORIDENV=\"\${FK_SHOW_NORIDENV:-}\" FK_SHOW_NULLRID=\"\${FK_SHOW_NULLRID:-}\" FK_SHOW_GARBAGE=\"\${FK_SHOW_GARBAGE:-}\" \
    FK_SHOW_FAIL=\"\${FK_SHOW_FAIL:-}\" INSTALL_ATTEMPTS=\"\${INSTALL_ATTEMPTS:-}\" \
    INSTALL_BUDGET_SECS=\"\${INSTALL_BUDGET_SECS:-}\" INSTALL_POLL_SECS=\"\${INSTALL_POLL_SECS:-}\" PATH=\"\$PATH\" \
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
  # lig t1: sessions + state_meta + messages (structural NATIVE rule) + session_turn_leases
  # (S1 idle gate) — empty by default: every pre-existing case stays byte-identical.
  # A12: gateway_routing + worker_executions (the s2_idle journal fallback's two durable
  # legs) — created but EMPTY by default: legacy journal fixtures never reach the fallback,
  # and A12 real-shape cases seed rows explicitly.
  sqlite3 "$FXDIR/state.db" "CREATE TABLE sessions(id TEXT PRIMARY KEY, chat_id TEXT, started_at REAL); CREATE TABLE state_meta(key TEXT PRIMARY KEY, value TEXT); CREATE TABLE messages(id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, role TEXT NOT NULL, content TEXT, timestamp REAL NOT NULL); CREATE TABLE session_turn_leases(conversation_id TEXT PRIMARY KEY, holder TEXT NOT NULL, acquired_at REAL NOT NULL, expires_at REAL NOT NULL); CREATE TABLE gateway_routing(scope TEXT NOT NULL DEFAULT '', session_key TEXT NOT NULL, entry_json TEXT NOT NULL, updated_at REAL NOT NULL, PRIMARY KEY (scope, session_key)); CREATE TABLE worker_executions(execution_id TEXT PRIMARY KEY, session_id TEXT NOT NULL, kind TEXT, owner_epoch INTEGER, generation INTEGER, status TEXT, adoption_digest TEXT, last_sequence INTEGER DEFAULT 0); INSERT INTO sessions VALUES('local-abc', 'test-chat', 1.0);"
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
CAMPAIGN_HERMES_BIN='$BIN/fake-hermes'
ENV
  S="$FXDIR/served"
  FXSTATE="$FXDIR/state.db"
  # content snapshot for the state_db_content_untouched assertion (new_fixture runs in
  # the caller's shell — a plain call, so the variable survives)
  FKSTATE_SNAPSHOT=$(sqlite3 "$FXSTATE" "SELECT key||'='||value FROM state_meta ORDER BY key;")
}

pin_install_test_mode() {  # append INSTALL_TEST_MODE='1' to THIS fixture's served env file
  # r4 M4: the test-mode designation is a SERVED PIN, never an ambient pass — the controller
  # unsets ambient INSTALL_TEST_MODE before sourcing campaign-chat.env, and it exports the
  # SOURCED value only to the detached scheduler. A fresh new_fixture writes a clean env file,
  # so every test-mode fixture re-pins at its start (same seam as a8_pin_sched_tz).
  # A8 low (ocr r5): EVERY controller-arming call site must use this helper — an ambient
  # INSTALL_TEST_MODE=1 prefix on a direct "$CC" call is inert (the lig-atomlog cell was the
  # last one doing that and now pins like every other converted fixture).
  printf "INSTALL_TEST_MODE='1'\n" >> "$S/campaign-chat.env"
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
----
$haystack
----";;
  esac
}

# r6 round4: structural JSON field read — parse <json>, extract <field>'s value.
# Format-agnostic BY CONSTRUCTION (the VALUE is compared, never a text needle):
# spaced and compact JSON both parse; unparseable JSON or a missing field prints
# nothing, so the caller's assert mismatches and FAILS (parse failure -> empty).
json_field_eq() {  # json_field_eq <json> <field> -> field value on stdout ("" = fail path)
  local json="$1" field="$2"
  python3 - "$json" "$field" <<'PY' 2>/dev/null
import json, sys
try:
    print(json.loads(sys.argv[1])[sys.argv[2]])
except Exception:
    pass
PY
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
# fd r6: HERMES_CHAT_ID pin = bridge shape -> the controller now REQUIRES a valid
# provisioned_pair.json (round-2 alignment: a REAL bridge pair — route = resolution pin
# local-xyz, send = the CAMPAIGN pin test-chat, probe = the wrapper record adopting
# local-xyz in the ROOT-wide fixture orca store; a single-id pair fails the gate's T4).
hermes_pair_for local-xyz
run_cc "$S" status
assert "hermes_chat_id_resolves_session" 0 "$RC" "$OUT"
assert "hermes_chat_id_rows_loop_active" "ROWS: loop=active legacy=absent" "$(printf '%s' "$OUT" | grep '^ROWS:')"
assert_contains "hermes_chat_id_pair_verified" "PAIR: verified (route local-xyz = send test-chat" "$OUT"

# fd r6 NO-BYPASS (operator rule), in-suite negative leg (mirror of test_pair_ab.sh's
# nobypass case): the SAME bridge shape WITHOUT provisioned_pair.json must REFUSE
# (exit 3) before any read-path work — zero sends, zero durable writes.
new_fixture "" ""
sed -i '' "s/CAMPAIGN_CHAT_ID='test-chat'/CAMPAIGN_CHAT_ID='test-chat'\nHERMES_CHAT_ID='local-xyz'/" "$S/campaign-chat.env"
sqlite3 "$FXSTATE" "INSERT INTO sessions VALUES('local-xyz', 'local-xyz', 1.0);" \
  "INSERT INTO state_meta VALUES('loop:local-xyz', '{\"prompt\": \"p\", \"status\": \"active\", \"interval_seconds\": 60}');"
# r6 round3 Class 2: re-snapshot AFTER this cell's seeded rows — the guard asserts the
# REFUSAL mutates nothing, so its baseline must include everything seeded pre-run (the
# new_fixture-time snapshot pre-dated the INSERTs and made the delta a harness artifact).
FKSTATE_SNAPSHOT=$(sqlite3 "$FXSTATE" "SELECT key||'='||value FROM state_meta ORDER BY key;")
LOG="$ROOT/nobypass-log"; rm -f "$LOG"
FK_NODE_LOG="$LOG" run_cc "$S" status
assert "nobypass_no_pair_refused_exit3" 3 "$RC" "$OUT"
assert_contains "nobypass_no_pair_reason" "bridge shape" "$OUT"
assert "nobypass_no_pair_zero_send" "1" "$(send_logged "$LOG")"
assert "nobypass_no_pair_state_untouched" "same" \
  "$([ "$(sqlite3 "$FXSTATE" "SELECT key||'='||value FROM state_meta ORDER BY key;")" = "$FKSTATE_SNAPSHOT" ] && echo same || echo changed)"

# MEDIUM-2 regression: the no-row refusal must name the id ACTUALLY searched —
# the RESOLUTION id (HERMES_CHAT_ID), never the campaign pin.
new_fixture "" ""
sed -i '' "s/CAMPAIGN_CHAT_ID='test-chat'/CAMPAIGN_CHAT_ID='test-chat'\nHERMES_CHAT_ID='local-xyz'/" "$S/campaign-chat.env"
sqlite3 "$FXSTATE" "DELETE FROM sessions WHERE chat_id = 'local-xyz';"
run_cc "$S" status
assert "hermes_chat_id_no_row_refused" 3 "$RC" "$OUT"
assert_contains "refusal_names_resolution_id" "resolution local-xyz" "$OUT"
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

# NATIVE verbatim (lig t1: the structural rule needs a post-send opener row PLUS the
# matching assistant reply after it (A6 fix 5b precedence); without them the rule prints
# NATIVE: none, never the raw tail)
new_fixture "" ""
NOWP=$(python3 -c 'import time;print(time.time()+120)')   # opener row lands AFTER the status send (structural rule (b): timestamp > SEND_T0)
sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'user', '/loop status', $NOWP);"
sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'assistant', '↻ Loop (active, every 30m, no limit, next in 29m): p', $(python3 -c 'import time;print(time.time()+125)'));"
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
NOWP=$(python3 -c 'import time;print(time.time()+120)')   # opener row lands AFTER the status send (structural rule (b): timestamp > SEND_T0)
sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'user', '/loop status', $NOWP);"
sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'assistant', 'loop: status fresh after lag', $(python3 -c 'import time;print(time.time()+125)'));"   # the matching assistant reply (A6 fix 5b precedence)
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
# the OBSERVABLE state — the process is GONE (kill -0 fails after the reap) — and accept any
# exit status. A6/OCR: (1) bash DEFERS a trapped TERM until the in-flight `sleep` (up to
# POLL_SECS) returns — the retransmit loop keeps delivering so the run cannot outlive a
# delivered TERM; (2) `wait` happens BEFORE the kill -0 verdict — a zombie (exited but not
# yet reaped) still answers kill -0 and would false-alarm.
( sleep 6; kill -KILL "$RB2" 2>/dev/null ) & RB2_KILLER=$!
TERM_T0=$SECONDS
while kill -0 "$RB2" 2>/dev/null && [ $((SECONDS - TERM_T0)) -lt 3 ]; do kill -TERM "$RB2" 2>/dev/null; sleep 0.2; done
wait "$RB2" 2>/dev/null; RB2_RC=$?
kill "$RB2_KILLER" 2>/dev/null; wait "$RB2_KILLER" 2>/dev/null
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

# reset run_cc forwarded knobs so no lig knob leaks into the scheduler section helpers
FK_SHOW_STATE="" FK_SHOW_UNSETTLED="" FK_SHOW_TURNLAST="" FK_SHOW_PLACERID="" FK_SHOW_NORID="" FK_SHOW_FAIL="" FK_SHOW_REALSHAPE="" FK_SHOW_NOJOURNAL="" INSTALL_TEST_MODE=""

# ============================== lig t1: deferred-install protocol ==============================
# Contracts (lig_PLAN § Shared contracts, BINDING): `set --after-idle [BUDGET_SECS]` arms
# (intent + detached scheduler, NO send, exit 0 ARMED); `set --idle-gated` applies the
# idle decision table (busy ⇒ REFUSED exit 3 BEFORE any send; unknown S2 ⇒ hold, no send;
# S1 read failure ⇒ exit 2); scheduler install_scheduler.sh <served> retries bounded
# (INSTALL_ATTEMPTS / INSTALL_BUDGET_SECS / INSTALL_POLL_SECS) and writes the ATOMIC
# (tmp+rename, 0600) receipt; holds are PER-ATTEMPT records, never a terminal status;
# status applies the structural NATIVE rule (opener row in `messages`, else `NATIVE: none`).
echo "== lig t1: idle-gated decision table =="

# --- helpers for the lig section ---
NOW_PLUS() { python3 -c "import time;print(time.time()+$1)"; }
seed_lease() {  # seed_lease <expires_in_secs> — S1 fixture row for local-abc
  sqlite3 "$FXSTATE" "INSERT INTO session_turn_leases VALUES('local-abc', 'pid=1:turn=local-abc:platform=acp', $(NOW_PLUS -10), $(NOW_PLUS "$1"));"
}
seed_opener() {  # seed_opener — durable messages row OPENED by the scanning invocation's OWN send
  # (structural rule (a): the opener must carry the EXACT text THIS status invocation sent —
  # '/loop status'; rule (b): timestamp AFTER that send, +120 = robust to settle-loop lag) —
  # plus the matching ASSISTANT reply after it (A6/OCR fix 5b: opener-precedes-reply).
  local ts; ts=$(python3 -c 'import time;print(time.time()+120)')
  sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'user', '/loop status', $ts);"
  sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'assistant', 'assistant reply to the status send', $(python3 -c 'import time;print(time.time()+125)'));"
}
seed_opener_suffixed() {  # seed_opener_suffixed <suffix> — opener with a gateway-annotated
  # content: PREFIX matching (A6/OCR fix 5a) must still qualify it; the matching ASSISTANT
  # reply is seeded after it (A6/OCR fix 5b precedence).
  local ts; ts=$(python3 -c 'import time;print(time.time()+120)')
  sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'user', '/loop status$1', $ts);"
  sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'assistant', 'assistant reply to the status send', $(python3 -c 'import time;print(time.time()+125)'));"
}
set_idle_fixture() {  # positively idle S2 + no lease
  FK_SHOW_STATE="" FK_SHOW_UNSETTLED="" FK_SHOW_TURNLAST="" FK_SHOW_PLACERID="" FK_SHOW_NORID="" FK_SHOW_FAIL="" FK_SHOW_REALSHAPE="" FK_SHOW_NOJOURNAL=""
}

INSTR=$(instr_for idlebusy)
new_fixture "" ""
seed_lease 600
LOG="$ROOT/lig-busylog"; rm -f "$LOG"
set_idle_fixture
FK_NODE_LOG="$LOG" FK_READ_TEXT='baseline tail' run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_busy_idle_gated_exit3" 3 "$RC" "$OUT"
assert_contains "lig_busy_refused_line" "REFUSED: Agent is running (lease/session busy)" "$OUT"
assert "lig_busy_no_send" 1 "$(send_logged "$LOG")" "busy session must NEVER send from a single invocation"
# A6/OCR fix 8: the documented VERDICT token lines are CONTRACT — the child must EMIT them
# (the scheduler keys its hold-vs-refusal classification on the token).
assert "lig_busy_verdict_token_emitted" "VERDICT: busy-refused" "$(printf '%s' "$OUT" | grep '^VERDICT: ')"

# expired lease + S2 activity (state != done) = BUSY (both legs must be positive)
# A12: exercised on the REAL live host shape (envelope _meta, no place runtimeId, no journal)
INSTR=$(instr_for idleexpact)
new_fixture "" ""
seed_lease -30
LOG="$ROOT/lig-expactlog"; rm -f "$LOG"
FK_SHOW_REALSHAPE=1 FK_SHOW_STATE="running" FK_NODE_LOG="$LOG" FK_READ_TEXT='baseline tail' run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_expired_lease_s2_activity_exit3" 3 "$RC" "$OUT"
assert "lig_expired_lease_s2_activity_no_send" 1 "$(send_logged "$LOG")"

# expired lease + journal unsettled items = BUSY
INSTR=$(instr_for idleunset)
new_fixture "" ""
seed_lease -30
LOG="$ROOT/lig-unsetlog"; rm -f "$LOG"
FK_SHOW_UNSETTLED="2" FK_NODE_LOG="$LOG" run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_expired_lease_unsettled_exit3" 3 "$RC" "$OUT"
assert "lig_expired_lease_unsettled_no_send" 1 "$(send_logged "$LOG")"

# expired lease + UNKNOWN S2 (foreign/unknown state value) = HOLD, no send (operator
# directive 2: простой не подтверждён — anything that is not POSITIVE idle is unknown)
INSTR=$(instr_for idlenk)
new_fixture "" ""
seed_lease -30
LOG="$ROOT/lig-unknownlog"; rm -f "$LOG"
FK_SHOW_STATE="mystery-unknown-state" FK_NODE_LOG="$LOG" run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_unknown_s2_hold_exit3" 3 "$RC" "$OUT"
assert_contains "lig_unknown_s2_hold_line" "REFUSED: Agent is running" "$OUT"
assert "lig_unknown_s2_no_send" 1 "$(send_logged "$LOG")"
assert "lig_unknown_s2_verdict_token_emitted" "VERDICT: unknown-s2" "$(printf '%s' "$OUT" | grep '^VERDICT: ')"

# full orca outage (probe exit 1): the runtime-binding check refuses exit 3 first — still no send
INSTR=$(instr_for idlenk2)
new_fixture "" ""
seed_lease -30
LOG="$ROOT/lig-outagelog"; rm -f "$LOG"
FK_SHOW_FAIL="1" FK_NODE_LOG="$LOG" run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_orca_outage_exit3" 3 "$RC" "$OUT"
assert "lig_orca_outage_no_send" 1 "$(send_logged "$LOG")"

# A6/OCR fix 4 regression (A12-updated): a place from a FOREIGN runtime — a runtimeId key
# PRESENT on the place but != the pin — must be UNKNOWN (hold), never idle. B6/OCR fix 4's
# original "missing place runtimeId = hold" assertion is SUPERSEDED by A12: the frozen
# contract does NOT require a per-place runtimeId (the live host's places carry none), and
# the probe is already pinned via the envelope _meta check; the missing case is now the
# POSITIVE lig_realshape_* block below.
INSTR=$(instr_for idlenk4)
new_fixture "" ""
seed_lease -30
LOG="$ROOT/lig-placerid2-log"; rm -f "$LOG"
FK_SHOW_PLACERID="other-rid" FK_NODE_LOG="$LOG" run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_place_foreign_rid_hold_exit3" 3 "$RC" "$OUT"
assert "lig_place_foreign_rid_no_send" 1 "$(send_logged "$LOG")" "foreign place runtimeId = unknown = hold"

# S1 READ failure = exit 2 EVERYWHERE (never "idle", never 3)
INSTR=$(instr_for idledb)
new_fixture "" ""
sqlite3 "$FXSTATE" "DROP TABLE session_turn_leases;"   # SELECT fails -> S1 fault
LOG="$ROOT/lig-dblog"; rm -f "$LOG"
FK_NODE_LOG="$LOG" run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_s1_read_failure_exit2" 2 "$RC" "$OUT"
assert "lig_s1_read_failure_no_send" 1 "$(send_logged "$LOG")"

# A6/OCR LOW regression: a MALFORMED lease row (expires_at NOT numeric — e.g. a corrupted or
# schema-drifted writer rendering '' / 'not-a-number') must fail-closed exit 2, never read as
# idle via an awk mis-parse. The production schema has expires_at REAL NOT NULL, so the
# malformed shape is emulated with the non-numeric string sqlite3 stores verbatim.
INSTR=$(instr_for idlenk5)
new_fixture "" ""
sqlite3 "$FXSTATE" "INSERT INTO session_turn_leases(conversation_id, holder, acquired_at, expires_at) VALUES('local-abc', 'pid=1:turn=local-abc:platform=acp', $(NOW_PLUS -10), 'not-a-number');"
LOG="$ROOT/lig-nulllease-log"; rm -f "$LOG"
FK_NODE_LOG="$LOG" run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_lease_null_expires_exit2" 2 "$RC" "$OUT"
assert "lig_lease_null_no_send" 1 "$(send_logged "$LOG")" "malformed lease shape = environment fault, never idle"

# IDLE fixture (no lease + S2 positively idle): the send + durable confirm EXACTLY as today
INSTR=$(instr_for idleok)
new_fixture "" ""
LOG="$ROOT/lig-oklog"; rm -f "$LOG"
set_idle_fixture
FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" \
FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_idle_send_exit0" 0 "$RC" "$OUT"
assert_contains "lig_idle_set_ok_line" "SET ok: durable loop:<local-abc> verified" "$OUT"
assert "lig_idle_send_happened" 0 "$(send_logged "$LOG")"
assert "lig_idle_row_active" active "$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='loop:local-abc';")"

# ============================== lig t1 A12: REAL live host shape ==============================
# The live host's `orca agent show` output: {"id","ok","result":{...places...}}, "_meta" at
# the ENVELOPE top level, places carry NO runtimeId, NO journal key. s2_idle must pin the
# runtime on the ENVELOPE, accept the missing place runtimeId (probe already pinned), and
# get the journal facts from the hermes state.db fallback (gateway_routing active-turn leg +
# worker_executions unsettled-work leg). Seeded row: one gateway_routing row with NULL
# active-turn fields (the live shape; session_key CONTAINS the hermes session id), no
# worker_executions rows.
seed_route_row() {  # seed_route_row [active_turn_started_at_json] — gateway_routing leg; default NULL = no active turn
  sqlite3 "$FXSTATE" "INSERT INTO gateway_routing(scope, session_key, entry_json, updated_at) VALUES('', 'agent:main:local:dm:${HERMES_SEED_ID:-local-abc}', '{\"active_turn_started_at\": ${1:-null}, \"active_turn_token\": null, \"chat_type\": \"dm\"}', 1.0);"
}
seed_worker_row() {  # seed_worker_row <status> — non-terminal row = unsettled background work
  sqlite3 "$FXSTATE" "INSERT INTO worker_executions(execution_id, session_id, kind, owner_epoch, generation, status, adoption_digest, last_sequence) VALUES('wx1', '${HERMES_SEED_ID:-local-abc}', 'kanban', 1, 1, '$1', 'd', 0);"
}

# THE blocker case: real shape, idle chat, journal-less — state.db fallback must positively
# confirm (routing row NULL active-turn + no workers) => SEND (exit 0, durable row active).
INSTR=$(instr_for a12real)
new_fixture "" ""
LOG="$ROOT/lig-a12-reallog"; rm -f "$LOG"
seed_route_row
set_idle_fixture
FK_SHOW_REALSHAPE=1 FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" \
FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_realshape_idle_send_exit0" 0 "$RC" "$OUT"
assert_contains "lig_realshape_idle_set_ok_line" "SET ok: durable loop:<local-abc> verified" "$OUT"
assert "lig_realshape_idle_send_happened" 0 "$(send_logged "$LOG")" "real host shape (no journal, no place runtimeId) + NULL active-turn fallback MUST send, not hold"
assert "lig_realshape_row_active" active "$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='loop:local-abc';")"

# real shape + ACTIVE turn in the routing row (both gateway scopes) = BUSY (leg 1 negative)
INSTR=$(instr_for a12act)
new_fixture "" ""
seed_lease -30
LOG="$ROOT/lig-a12-actlog"; rm -f "$LOG"
seed_route_row '"2026-12-15T21:53:35"'
set_idle_fixture
FK_SHOW_REALSHAPE=1 FK_NODE_LOG="$LOG" run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_realshape_active_turn_hold_exit3" 3 "$RC" "$OUT"
assert "lig_realshape_active_turn_verdict" "VERDICT: unknown-s2" "$(printf '%s' "$OUT" | grep '^VERDICT: ')"
assert "lig_realshape_active_turn_no_send" 1 "$(send_logged "$LOG")"

# real shape + unsettled background work (non-terminal worker_execution) = BUSY (leg 2 negative)
INSTR=$(instr_for a12wrk)
new_fixture "" ""
seed_lease -30
LOG="$ROOT/lig-a12-wrklog"; rm -f "$LOG"
seed_route_row
seed_worker_row "running"
set_idle_fixture
FK_SHOW_REALSHAPE=1 FK_NODE_LOG="$LOG" run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_realshape_unsettled_worker_hold_exit3" 3 "$RC" "$OUT"
assert "lig_realshape_unsettled_worker_no_send" 1 "$(send_logged "$LOG")"

# terminal worker rows are SETTLED: with the routing leg NULL, real shape stays idle => send
INSTR=$(instr_for a12term)
new_fixture "" ""
LOG="$ROOT/lig-a12-termlog"; rm -f "$LOG"
seed_route_row
seed_worker_row "terminal"
set_idle_fixture
FK_SHOW_REALSHAPE=1 FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" \
FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_realshape_terminal_worker_idle_exit0" 0 "$RC" "$OUT"
assert "lig_realshape_terminal_worker_send_happened" 0 "$(send_logged "$LOG")"

# FAIL-CLOSED: routing row absent entirely (turn state unreadable) = hold unknown-S2, no send
INSTR=$(instr_for a12nrow)
new_fixture "" ""
seed_lease -30
LOG="$ROOT/lig-a12-nrowlog"; rm -f "$LOG"
set_idle_fixture
FK_SHOW_REALSHAPE=1 FK_NODE_LOG="$LOG" run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_realshape_no_route_row_hold_exit3" 3 "$RC" "$OUT"
assert "lig_realshape_no_route_row_verdict" "VERDICT: unknown-s2" "$(printf '%s' "$OUT" | grep '^VERDICT: ')"
assert "lig_realshape_no_route_row_no_send" 1 "$(send_logged "$LOG")"

# FAIL-CLOSED: missing gateway_routing TABLE = unreadable turn state = hold unknown-S2,
# no send (python exit 2 -> s2_idle false -> the decision-table HOLD, exit 3 — the same
# surface verdict as every other unknown-S2 case)
INSTR=$(instr_for a12notbl)
new_fixture "" ""
seed_lease -30
LOG="$ROOT/lig-a12-notbllog"; rm -f "$LOG"
sqlite3 "$FXSTATE" "DROP TABLE gateway_routing;"
set_idle_fixture
FK_SHOW_REALSHAPE=1 FK_NODE_LOG="$LOG" run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_realshape_missing_table_hold_exit3" 3 "$RC" "$OUT"
assert "lig_realshape_missing_table_verdict" "VERDICT: unknown-s2" "$(printf '%s' "$OUT" | grep '^VERDICT: ')"
assert "lig_realshape_missing_table_no_send" 1 "$(send_logged "$LOG")"

# FAIL-CLOSED: malformed entry_json (unparsable) = json_extract errors = unreadable = hold
INSTR=$(instr_for a12bad)
new_fixture "" ""
seed_lease -30
LOG="$ROOT/lig-a12-badlog"; rm -f "$LOG"
sqlite3 "$FXSTATE" "INSERT INTO gateway_routing(scope, session_key, entry_json, updated_at) VALUES('', 'agent:main:local:dm:local-abc', '{bad json', 1.0);"
set_idle_fixture
FK_SHOW_REALSHAPE=1 FK_NODE_LOG="$LOG" run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_realshape_malformed_entry_hold_exit3" 3 "$RC" "$OUT"
assert "lig_realshape_malformed_entry_verdict" "VERDICT: unknown-s2" "$(printf '%s' "$OUT" | grep '^VERDICT: ')"
assert "lig_realshape_malformed_entry_no_send" 1 "$(send_logged "$LOG")"

# FAIL-CLOSED: envelope _meta missing/unpinned on the real shape = exit 2 hold (runtime pin)
INSTR=$(instr_for a12meta)
new_fixture "" ""
seed_lease -30
LOG="$ROOT/lig-a12-metalog"; rm -f "$LOG"
seed_route_row
set_idle_fixture
FK_SHOW_REALSHAPE=1 FK_SHOW_RUNTIME="other-runtime" FK_NODE_LOG="$LOG" run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_realshape_envelope_rid_mismatch_hold_exit3" 3 "$RC" "$OUT"
assert "lig_realshape_envelope_rid_no_send" 1 "$(send_logged "$LOG")" "unpinned ENVELOPE runtimeId = unknown = hold"

# hermes-id resolution: the fallback MUST key on HERMES_CHAT_ID (the gateway's local id),
# not the campaign pin — route row under local-xyz session_key; probe legacy-journal-less
# shape without per-place runtimeId. Idle on both legs => send; row verified under local-xyz.
INSTR=$(instr_for a12herm)
new_fixture "" ""
LOG="$ROOT/lig-a12-hermlog"; rm -f "$LOG"
sed -i '' "s/CAMPAIGN_CHAT_ID='test-chat'/CAMPAIGN_CHAT_ID='test-chat'\nHERMES_CHAT_ID='local-xyz'/" "$S/campaign-chat.env"
sqlite3 "$FXSTATE" "INSERT INTO sessions VALUES('local-xyz', 'local-xyz', 1.0);" "INSERT INTO gateway_routing(scope, session_key, entry_json, updated_at) VALUES('', 'agent:main:local:dm:local-xyz', '{\"active_turn_started_at\": null, \"active_turn_token\": null}', 1.0);"
# fd r6: bridge shape requires the pair (round-2: VALID bridge pair via hermes_pair_for —
# route = local-xyz, send = the campaign pin, probe = the adopting orca wrapper record).
hermes_pair_for local-xyz
set_idle_fixture
FK_SHOW_NOJOURNAL=1 FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" \
FK_MUTATE_DB="loop:local-xyz|prompt|@WIRE_PROMPT" \
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_realshape_hermes_id_fallback_send_exit0" 0 "$RC" "$OUT"
assert "lig_realshape_hermes_id_send_happened" 0 "$(send_logged "$LOG")"
assert "lig_realshape_hermes_id_row_active" active "$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='loop:local-xyz';")"

# fd r6 NO-BYPASS (operator rule) on the ARming path: the same bridge fixture with the
# pair file removed -> REFUSED exit 3 BEFORE any send or durable write (in-suite mirror
# of test_pair_ab.sh's nobypass case; the valid pair above is the positive control).
rm -f "$S/provisioned_pair.json"
NSEND_BEFORE=$(wc -l < "$LOG" 2>/dev/null || echo 0)
FK_SHOW_NOJOURNAL=1 FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" \
FK_MUTATE_DB="loop:local-xyz|prompt|@WIRE_PROMPT" \
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
run_cc "$S" set --idle-gated "$INSTR" 1m
assert "nobypass_arm_refused_exit3" 3 "$RC" "$OUT"
assert_contains "nobypass_arm_refused_reason" "bridge shape" "$OUT"
assert "nobypass_arm_no_new_send" "$NSEND_BEFORE" "$(wc -l < "$LOG" 2>/dev/null || echo 0)"
# r6 round4: structural check (was a '"status": "active"' substring needle that only
# matched spaced JSON; the controller writes compact JSON — round-3 log proved the row
# intact). json_field_eq parses state_meta's value and extracts .status, so the VALUE
# assertion is format-agnostic; wrong/missing/unparseable still FAIL.
assert "nobypass_arm_row_untouched" active "$(json_field_eq "$(sqlite3 "$FXSTATE" "SELECT value FROM state_meta WHERE key='loop:local-xyz';")" status)"

# micro block: the SAME parser, five fixture rows — value/field/format outcomes, judged
# through ONE decision wrapper that reproduces the main check's rule verbatim
# ( [ "$(json_field_eq "$ROW" status)" = "active" ] ). The three negative legs assert
# `refused`: a passing refusal assertion proves the validator refuses — counted
# normally by the suite (no exclusion, no masking).
json_row() { sqlite3 "$FXSTATE" "SELECT '$1'"; }
validation_decision() {  # validation_decision <json> -> accepted | refused
  [ "$(json_field_eq "$1" status)" = "active" ] && echo accepted || echo refused
}
assert "json_field_eq_spaced_active_accept" accepted "$(validation_decision "$(json_row '{ "prompt": "p", "status": "active", "interval_seconds": 60 }')")"
assert "json_field_eq_compact_active_accept" accepted "$(validation_decision "$(json_row '{"prompt":"p","status":"active","interval_seconds":60}')")"
assert "json_field_eq_status_paused_mismatch" refused "$(validation_decision "$(json_row '{"prompt":"p","status":"paused","interval_seconds":60}')")"
assert "json_field_eq_no_status_field_fails" refused "$(validation_decision "$(json_row '{"prompt":"p","interval_seconds":60}')")"
assert "json_field_eq_invalid_json_fails" refused "$(validation_decision "$(json_row 'not-json{')")"

# ... and WITHOUT the local row the fallback must stay a hold (needle matched nothing)
INSTR=$(instr_for a12herm2)
new_fixture "" ""
seed_lease -30
LOG="$ROOT/lig-a12-herm2log"; rm -f "$LOG"
sed -i '' "s/CAMPAIGN_CHAT_ID='test-chat'/CAMPAIGN_CHAT_ID='test-chat'\nHERMES_CHAT_ID='local-nomatch'/" "$S/campaign-chat.env"
sqlite3 "$FXSTATE" "INSERT INTO sessions VALUES('local-nomatch', 'local-nomatch', 1.0);"
# fd r6: bridge shape requires the pair (round-2: VALID bridge pair for THIS cell's pin —
# route = local-nomatch, send = the campaign pin, probe = the record adopting it). The
# cell's intent — S2 fallback hold when the routing row needle matches nothing — stays
# intact past the pair gate.
hermes_pair_for local-nomatch
seed_route_row   # row exists ONLY for local-abc — local-nomatch has none
set_idle_fixture
FK_SHOW_REALSHAPE=1 FK_NODE_LOG="$LOG" run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_realshape_hermes_id_no_row_hold_exit3" 3 "$RC" "$OUT"
assert "lig_realshape_hermes_id_no_row_no_send" 1 "$(send_logged "$LOG")"

# FK_SHOW_NOJOURNAL legacy-meta shape: fallback fires, per-place runtimeId pin still enforced
# (place carries the pin here; the foreign-place case above already covers the mismatch)
INSTR=$(instr_for a12noj)
new_fixture "" ""
LOG="$ROOT/lig-a12-nojlog"; rm -f "$LOG"
seed_route_row
set_idle_fixture
FK_SHOW_NOJOURNAL=1 FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" \
FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_nojournal_fallback_send_exit0" 0 "$RC" "$OUT"
assert "lig_nojournal_fallback_send_happened" 0 "$(send_logged "$LOG")"

# --after-idle end-to-end on the REAL shape: arm busy, lease expires mid-budget, the detached
# scheduler's gated child installs EXACTLY once through envelope-pin + fallback-idle S2.
INSTR=$(instr_for a12arm)
new_fixture "" ""
seed_lease 4
LOG="$ROOT/lig-a12-armlog"; rm -f "$LOG"
seed_route_row
set_idle_fixture
pin_install_test_mode
FK_SHOW_REALSHAPE=1 FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" \
FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
INSTALL_ATTEMPTS=8 INSTALL_POLL_SECS=1 INSTALL_BUDGET_SECS=30 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
assert "lig_realshape_armed_exit0" 0 "$RC" "$OUT"
S_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - S_T0)) -ge 45 ]; do sleep 0.5; done
RECEIPT_STATUS=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["status"])' "$S/install_receipt.json" 2>/dev/null)
assert "lig_realshape_receipt_installed" "installed" "$RECEIPT_STATUS"
LS_SENDS=$(grep -c "	/loop 1m Run the ACD watch-shift: read " "$LOG" || true)
assert "lig_realshape_exactly_one_send" 0 "$(( LS_SENDS - 1 ))" "exactly ONE send through the real-shape idle path"

# busy + idle-gated poll budget: refusal must be IMMEDIATE (≪ confirm budget; no poll rounds)
INSTR=$(instr_for idlerapid)
new_fixture "" ""
seed_lease 600
# B6/OCR fix 1 (BLOCKING): the zero-poll assertion previously ran AFTER `: > "$PLOG"`
# truncated the log — wc -l was 0 unconditionally (tautology). The log file is created
# EMPTY BEFORE the run, never truncated after: the count below now asserts REAL reads,
# so a refusal that polls (any `agent read`) fails this case.
PLOG="$ROOT/lig-rapidpoll"; : > "$PLOG"
set_idle_fixture
SET_CONFIRM_POLL_N=12 SET_CONFIRM_POLL_SECS=2 FK_POLL_LOG="$PLOG" run_cc "$S" set --idle-gated "$INSTR" 1m
assert "lig_busy_refuse_immediate_rc" 3 "$RC" "$OUT"
assert "lig_busy_zero_poll_rounds" "0" "$(wc -l < "$PLOG" | tr -d ' ')" "a refusal that polls (any agent read line) must fail here"

echo "== lig t1: after-idle arming =="
# fixture with a residual scheduler receipt dir? no: every case re-arms into a FRESH served dir.
# common runner: arms with --after-idle and asserts the observable single-invocation outcomes.
arm_and_check() {  # arm_and_check <instr> [extra FK env set by caller]
  LOG="$ROOT/lig-armlog"; rm -f "$LOG"
  # bounded test-mode knobs (A3 bugfix): unset knobs forwarded production mode + default
  # poll/budget — the receipt then lands at budget end (>=60s), outside every wait window,
  # and the missing-pin hold fires instead of the asserted busy refusal.
  INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=4 \
    FK_NODE_LOG="$LOG" run_cc "$S" set --after-idle 60 "$1" 1m
}
INSTR=$(instr_for armbusy)
new_fixture "" ""
seed_lease 600
set_idle_fixture
pin_install_test_mode
arm_and_check "$INSTR"
assert "lig_armed_exit0" 0 "$RC" "$OUT"
assert_contains "lig_armed_line" "ARMED: receipt $S/install_receipt.json" "$OUT"
assert "lig_armed_no_send" 1 "$(send_logged "$LOG")" "ARMED must NEVER send from the arming invocation"
LS_ROWS=$(sqlite3 "$FXSTATE" "SELECT count(*) FROM state_meta WHERE key LIKE 'loop:%';" | tr -d ' ')
assert "lig_armed_no_loop_row" 0 "$LS_ROWS" "a busy session can never get a timer row from the ARMING invocation"
[ -f "$S/install_intent.json" ] && assert "lig_armed_intent_written" 0 0 || assert "lig_armed_intent_written" 0 1 "install_intent.json missing after arm"
INTENT_OK=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print("ok" if d.get("session_id")=="local-abc" and str(d.get("interval_secs"))=="60" and str(d.get("budget_secs"))=="60" else "bad: %s" % d)' "$S/install_intent.json" 2>/dev/null)
assert "lig_armed_intent_fields" "ok" "$INTENT_OK"
INTENT_PERM=$(python3 -c 'import os,sys;print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$S/install_intent.json" 2>/dev/null)   # A6/OCR LOW: portable perms check (BSD-only `stat -f %Lp` replaced)
assert "lig_armed_intent_0600" "600" "$INTENT_PERM"
# the detached scheduler exists and is bounded; wait for its receipt (busy throughout => refused-agent-running)
S_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - S_T0)) -ge 30 ]; do sleep 0.2; done
[ -f "$S/install_receipt.json" ] && assert "lig_armed_receipt_lands" 0 0 || assert "lig_armed_receipt_lands" 0 1 "no receipt within 30s"
RECEIPT_STATUS=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["status"])' "$S/install_receipt.json" 2>/dev/null)
assert "lig_busy_receipt_refused_agent_running" "refused-agent-running" "$RECEIPT_STATUS"
RECEIPT_ATTEMPTS=$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["attempts"]))' "$S/install_receipt.json" 2>/dev/null)
assert "lig_busy_receipt_has_attempts" "1" "$RECEIPT_ATTEMPTS"
LS_ROWS2=$(sqlite3 "$FXSTATE" "SELECT count(*) FROM state_meta WHERE key LIKE 'loop:%';" | tr -d ' ')
assert "lig_busy_receipt_zero_rows_total" 0 "$LS_ROWS2" "scheduler attempts on a busy session must never produce a row"
LS_SENDS=$(grep -c '/loop 1m' "$LOG" || true)
assert "lig_busy_zero_sends_total" 1 "$(( LS_SENDS + 1 ))" "no /loop send line may appear anywhere (count+1==1)"

# ALREADY via --after-idle on a suitable row: reuse, exit 0, NO intent, NO scheduler spawn
INSTR=$(instr_for armalready)
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
new_fixture "$ROW" ""
LOG="$ROOT/lig-armalready"; rm -f "$LOG"
set_idle_fixture
FK_NODE_LOG="$LOG" run_cc "$S" set --after-idle 60 "$INSTR" 1m
assert "lig_already_after_idle_exit0" 0 "$RC" "$OUT"
assert_contains "lig_already_after_idle_line" "ALREADY: own suitable loop" "$OUT"
assert "lig_already_after_idle_no_send" 1 "$(send_logged "$LOG")"
# A5/OCR fix 12 regression: the ALREADY path never sends/scans — it must print NO NATIVE line at
# all (the A4-era fabricated `NATIVE: none` on this path is gone).
assert "lig_already_after_idle_no_native_line" "0" "$(printf '%s' "$OUT" | grep -c '^NATIVE:')"
[ -f "$S/install_intent.json" ] && assert "lig_already_no_intent" 0 1 "ALREADY must not arm anything" || assert "lig_already_no_intent" 0 0

# A6/OCR LOW regression: OVERLAPPING ARM — an intent WITHOUT a receipt (a scheduler already
# armed, not yet concluded) must refuse the second arm with exit 3, naming both files; the
# first scheduler must stay alive (the fixture keeps it busy on an unexpired lease).
INSTR=$(instr_for armover)
new_fixture "" ""
seed_lease 600
set_idle_fixture
pin_install_test_mode
LOG="$ROOT/lig-armover"; rm -f "$LOG"
FK_NODE_LOG="$LOG" INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=6 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
assert "lig_armover_first_armed" 0 "$RC" "$OUT"
[ -f "$S/install_intent.json" ] || { assert "lig_armover_intent_exists" 0 1 "first arm must write the intent"; }
LOG2="$ROOT/lig-armover2"; rm -f "$LOG2"
FK_NODE_LOG="$LOG2" INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=6 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
assert "lig_armover_second_refused" 3 "$RC" "$OUT"
assert_contains "lig_armover_names_intent" "install already armed" "$OUT"
assert_contains "lig_armover_names_receipt" "no install_receipt.json yet" "$OUT"
assert "lig_armover_second_no_send" 1 "$(send_logged "$LOG2")" "the overlapping arm must never send"
SPID=$(pgrep -f "install_scheduler.sh $S$" | head -n 1)
[ -n "$SPID" ] && kill -HUP "$SPID" 2>/dev/null; sleep 0.5   # stop the first scheduler (its interrupted receipt may land; irrelevant here)

# --after-idle foreign-timer refusal unchanged (exit 3 before any arm)
OTHER_INSTR="$ROOT/instr-other-foreign.md"; printf 'other instr\n' > "$OTHER_INSTR"
ROW2=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$OTHER_INSTR}
new_fixture "$ROW2" ""
INSTR=$(instr_for armforeign)
LOG="$ROOT/lig-armforeign"; rm -f "$LOG"
FK_NODE_LOG="$LOG" run_cc "$S" set --after-idle 60 "$INSTR" 1m
assert "lig_after_idle_foreign_refused" 3 "$RC" "$OUT"
assert "lig_after_idle_foreign_no_send" 1 "$(send_logged "$LOG")"

# --after-idle WITHOUT a budget: instruction at position 4 (A6/OCR fix 12: position 4 was
# unconditionally consumed as BUDGET_SECS, making this arm shape unrepresentable — exit 2
# from the budget validator). The arm must succeed with the 1800 default budget.
INSTR=$(instr_for armdflt)
new_fixture "" ""
seed_lease 600
set_idle_fixture
pin_install_test_mode
LOG="$ROOT/lig-armdflt"; rm -f "$LOG"
FK_NODE_LOG="$LOG" INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=4 \
  run_cc "$S" set --after-idle "$INSTR" 1m
assert "lig_after_idle_nobudget_arm_ok" 0 "$RC" "$OUT"
assert_contains "lig_after_idle_nobudget_armed_line" "ARMED: receipt" "$OUT"
INTENT_OK=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print("ok" if d.get("instruction_path")=="'"$INSTR"'" and d.get("budget_secs")=="1800" else "bad: %s" % d)' "$S/install_intent.json" 2>/dev/null)
assert "lig_after_idle_nobudget_default_budget" "ok" "$INTENT_OK"

# --after-idle budget knob validation (exit 2, raw-string discipline). A6/OCR: '12x' rides
# at the BUDGET position by the sniff contract (bare integers AND integer-ish junk are budget
# values); the instruction moves to position 5 explicitly.
INSTR=$(instr_for armbad)
new_fixture "" ""
set_idle_fixture
LOG="$ROOT/lig-armbad"; rm -f "$LOG"
FK_NODE_LOG="$LOG" run_cc "$S" set --after-idle 12x "$INSTR" 1m
assert "lig_after_idle_bad_budget_exit2" 2 "$RC" "$OUT"
assert_contains "lig_after_idle_bad_budget_msg" "BUDGET_SECS must be a bare positive integer" "$OUT"
assert "lig_after_idle_bad_budget_no_send" 1 "$(send_logged "$LOG")"

echo "== lig t1: scheduler busy→idle transition (AC3) =="
# busy at arm time; the lease is RELEASED mid-budget; the next attempt must install EXACTLY once.
INSTR=$(instr_for busy2idle)
new_fixture "" ""
seed_lease 4            # expires in 4s; INSTALL_POLL_SECS=1 keeps the retry cadence inside the budget
LOG="$ROOT/lig-b2ilog"; rm -f "$LOG"
set_idle_fixture
pin_install_test_mode
FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" \
FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
INSTALL_ATTEMPTS=8 INSTALL_POLL_SECS=1 INSTALL_BUDGET_SECS=30 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
assert "lig_b2i_armed_exit0" 0 "$RC" "$OUT"
S_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - S_T0)) -ge 45 ]; do sleep 0.5; done
RECEIPT_STATUS=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["status"])' "$S/install_receipt.json" 2>/dev/null)
assert "lig_b2i_receipt_installed" "installed" "$RECEIPT_STATUS"
LS_SENDS=$(grep -c "	/loop 1m Run the ACD watch-shift: read " "$LOG" || true)
assert "lig_b2i_exactly_one_send" 0 "$(( LS_SENDS - 1 ))" "exactly ONE send in the busy→idle transition"
LS_ROWS3=$(sqlite3 "$FXSTATE" "SELECT count(*) FROM state_meta WHERE key='loop:local-abc' AND json_extract(value,'\$.status')='active';" | tr -d ' ')
assert "lig_b2i_row_active_once" 1 "$LS_ROWS3"
RECEIPT_FULL=$(python3 -c '
import json,sys
d=json.load(open(sys.argv[1]))
req=["status","attempts","session_id","prompt_sha256","instruction_path","interval","started_at","ended_at","test_mode"]
print("ok" if all(k in d for k in req) and d["attempts"] and all("at" in a and "exit_code" in a and "verdict_line" in a and "holds" in a for a in d["attempts"]) else "bad")' "$S/install_receipt.json" 2>/dev/null)
assert "lig_b2i_receipt_all_fields" "ok" "$RECEIPT_FULL"

# INSTALL_ATTEMPTS=1 + busy throughout: ONE refused attempt, no third send, receipt refused
INSTR=$(instr_for attone)
new_fixture "" ""
seed_lease 600
LOG="$ROOT/lig-att1log"; rm -f "$LOG"
set_idle_fixture
pin_install_test_mode
FK_NODE_LOG="$LOG" INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=4 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
assert "lig_att1_armed" 0 "$RC" "$OUT"
S_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - S_T0)) -ge 30 ]; do sleep 0.5; done
RECEIPT_STATUS=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["status"])' "$S/install_receipt.json" 2>/dev/null)
RECEIPT_ATTEMPTS=$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["attempts"]))' "$S/install_receipt.json" 2>/dev/null)
assert "lig_att1_receipt_refused" "refused-agent-running" "$RECEIPT_STATUS"
assert "lig_att1_exactly_one_attempt" "1" "$RECEIPT_ATTEMPTS"
LS_SENDS=$(grep -c '/loop 1m' "$LOG" || true)
assert "lig_att1_zero_sends" 1 "$(( LS_SENDS + 1 ))" "refused attempts never send"

echo "== lig t1: pre-send gate (directives 4+6) =="
# (a) missing CAMPAIGN_STATE_PATH pin in PRODUCTION mode ⇒ held: campaign-state-pin, zero sends
INSTR=$(instr_for gatemiss)
new_fixture "" ""
seed_lease -30     # S1 idle, S2 idle: the ONLY hold source must be the missing pin
LOG="$ROOT/lig-gmiss"; rm -f "$LOG"
set_idle_fixture
FK_NODE_LOG="$LOG" INSTALL_TEST_MODE="" INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=4 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
assert "lig_gatemiss_armed" 0 "$RC" "$OUT"
S_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - S_T0)) -ge 30 ]; do sleep 0.5; done
GATE_HOLDS=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));a=d["attempts"];print(";".join(x["verdict_line"] for x in a if x.get("holds")))' "$S/install_receipt.json" 2>/dev/null)
assert_contains "lig_gatemiss_hold_campaign_state_pin" "held: campaign-state-pin" "$GATE_HOLDS"
assert "lig_gatemiss_zero_sends" 1 "$(send_logged "$LOG")" "fail-closed: missing pin must NEVER send"

# (b) operator pause in the pinned STATE ⇒ held: operator-paused, never self-released
INSTR=$(instr_for gatepause)
new_fixture "" ""
STJSON="$ROOT/lig-state-paused.json"
printf '{"lifecycle": "executing", "pause": {"active": true, "reason": "operator", "actor": "operator", "paused_tasks": []}}' > "$STJSON"
sed -i '' "s|HERMES_STATE_DB=|CAMPAIGN_STATE_PATH='$STJSON'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"
LOG="$ROOT/lig-gpause"; rm -f "$LOG"
set_idle_fixture
FK_NODE_LOG="$LOG" INSTALL_TEST_MODE="" INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=4 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
S_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - S_T0)) -ge 30 ]; do sleep 0.5; done
GATE_HOLDS=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));a=d["attempts"];print(";".join(x["verdict_line"] for x in a if x.get("holds")))' "$S/install_receipt.json" 2>/dev/null)
assert_contains "lig_gatepause_hold_operator_paused" "held: operator-paused" "$GATE_HOLDS"
assert "lig_gatepause_zero_sends" 1 "$(send_logged "$LOG")" "manual pause is NEVER self-released"
STL=$(sqlite3 "$FXSTATE" "SELECT count(*) FROM state_meta WHERE key LIKE 'loop:%';" | tr -d ' ')
assert "lig_gatepause_no_row" 0 "$STL"

# (c) lifecycle paused ⇒ held (lifecycle value preserved per A8 LOW-268)
INSTR=$(instr_for gatelifec)
new_fixture "" ""
STJSON="$ROOT/lig-state-lifecycle.json"
printf '{"lifecycle": "paused", "pause": {"active": false, "actor": null, "paused_tasks": []}}' > "$STJSON"
sed -i '' "s|HERMES_STATE_DB=|CAMPAIGN_STATE_PATH='$STJSON'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"
LOG="$ROOT/lig-glife"; rm -f "$LOG"
set_idle_fixture
FK_NODE_LOG="$LOG" INSTALL_TEST_MODE="" INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=4 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
S_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - S_T0)) -ge 30 ]; do sleep 0.5; done
GATE_HOLDS=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));a=d["attempts"];print(";".join(x["verdict_line"] for x in a if x.get("holds")))' "$S/install_receipt.json" 2>/dev/null)
assert_contains "lig_gatelifec_hold_paused_lifecycle" "held: lifecycle=paused" "$GATE_HOLDS"
assert "lig_gatelifec_zero_sends" 1 "$(send_logged "$LOG")"

# (d) malformed STATE content ⇒ hold with logged reason, never a send
INSTR=$(instr_for gatembad)
new_fixture "" ""
STJSON="$ROOT/lig-state-malformed.json"
printf 'not-json{{{ broken' > "$STJSON"
sed -i '' "s|HERMES_STATE_DB=|CAMPAIGN_STATE_PATH='$STJSON'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"
LOG="$ROOT/lig-gbad"; rm -f "$LOG"
set_idle_fixture
FK_NODE_LOG="$LOG" INSTALL_TEST_MODE="" INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=4 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
S_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - S_T0)) -ge 30 ]; do sleep 0.5; done
GATE_HOLDS=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));a=d["attempts"];print(";".join(x["verdict_line"] for x in a if x.get("holds")))' "$S/install_receipt.json" 2>/dev/null)
assert_contains "lig_gatemalformed_hold_named_reason" "malformed/unreadable STATE" "$GATE_HOLDS"
assert "lig_gatemalformed_zero_sends" 1 "$(send_logged "$LOG")"

# (e) window hold: A5/OCR fix 5 made SCHED_TZ TEST-MODE-ONLY (production window is ALWAYS
# Europe/Warsaw — a fixture cannot fake the real clock). The window-hold mechanics are therefore
# exercised in the explicitly designated isolated test mode (the seam's only purpose), with the
# STATE pin present (otherwise the pin hold fires first).
INSTR=$(instr_for gatewin)
new_fixture "" ""
STJSON="$ROOT/lig-state-clear.json"
printf '{"lifecycle": "executing", "pause": {"active": false, "reason": null, "actor": null, "paused_tasks": []}}' > "$STJSON"
sed -i '' "s|HERMES_STATE_DB=|CAMPAIGN_STATE_PATH='$STJSON'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"
seed_lease -30
LOG="$ROOT/lig-gwin"; rm -f "$LOG"
set_idle_fixture
# compute a REAL zone whose LOCAL time lands inside the window regardless of the host clock
# (the fixture-clock seam is the SCHED_TZ pin, appended to campaign-chat.env — a read-only sed
# add of an env line; the production pin contract is untouched).
WINTZ=$(python3 -c '
import datetime, zoneinfo
now = datetime.datetime.now(datetime.timezone.utc)
for name in sorted(zoneinfo.available_timezones()):
    if "/" not in name:
        continue
    w = now.astimezone(zoneinfo.ZoneInfo(name))
    if w.weekday() < 5 and 7 <= w.hour < 11:
        print(name); break
else:
    print("")')
if [ -z "$WINTZ" ]; then
  echo "SKIP lig_gatewin_*: no inside-window zone exists right now (host clock edge)"
  SKIP=$((SKIP+1))
else
sed -i '' "s|HERMES_STATE_DB=|SCHED_TZ='$WINTZ'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"
pin_install_test_mode
LOG="$ROOT/lig-gwin"; rm -f "$LOG"
FK_NODE_LOG="$LOG" INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=4 \
  "$CC" "$S" set --after-idle 60 "$INSTR" 1m >"$ROOT/lig-gwin-arm.log" 2>&1; ARM_RC=$?
assert "lig_gatewin_armed" 0 "$ARM_RC" "$(cat "$ROOT/lig-gwin-arm.log")"
W_SCHED_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - W_SCHED_T0)) -ge 30 ]; do sleep 0.5; done
GATE_HOLDS=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));a=d["attempts"];print(";".join(x["verdict_line"] for x in a if x.get("holds")))' "$S/install_receipt.json" 2>/dev/null)
assert_contains "lig_gatewin_hold_window" "held: window" "$GATE_HOLDS"
assert "lig_gatewin_zero_sends" 1 "$(send_logged "$LOG")" "inside weekday 07:00-11:01 the scheduler holds, never sends"
fi

# (g) A8 M1: window-checker FAULT must FAIL-CLOSED (hold, reason named) — the old shape
# exited non-zero = "no hold", silently bypassing the ALWAYS-ON window. A zone key that
# cannot resolve rides the test-mode seam; the scheduler must HOLD, never send.
INSTR=$(instr_for gatewinbad)
new_fixture "" ""
STJSON="$ROOT/lig-state-clear2.json"
printf '{"lifecycle": "executing", "pause": {"active": false, "reason": null, "actor": null, "paused_tasks": []}}' > "$STJSON"
sed -i '' "s|HERMES_STATE_DB=|CAMPAIGN_STATE_PATH='$STJSON'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"
seed_lease -30
LOG="$ROOT/lig-gwinbad"; rm -f "$LOG"
set_idle_fixture
sed -i '' "s|HERMES_STATE_DB=|SCHED_TZ='/nonexistent/badtz'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"
pin_install_test_mode
FK_NODE_LOG="$LOG" INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=4 \
  "$CC" "$S" set --after-idle 60 "$INSTR" 1m >"$ROOT/lig-gwinbad-arm.log" 2>&1; ARM_RC=$?
assert "lig_gatewinbad_armed" 0 "$ARM_RC" "$(cat "$ROOT/lig-gwinbad-arm.log")"
WB_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - WB_T0)) -ge 30 ]; do sleep 0.5; done
GATE_HOLDS=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));a=d["attempts"];print(";".join(x["verdict_line"] for x in a if x.get("holds")))' "$S/install_receipt.json" 2>/dev/null)
# an unresolvable zone key raises ValueError ("keys may not be absolute paths") — the reason
# is recorded, the gate HOLDS: fail-closed.
assert_contains "lig_gatewinbad_hold_fault_named" "held: window (checker fault:" "$GATE_HOLDS"
assert "lig_gatewinbad_zero_sends" 1 "$(send_logged "$LOG")" "fail-closed: a broken window checker must NEVER open the gate"

# (h) A8 M1 positive control: a clean out-of-window verdict CLEARS the gate (the new
# __INWINDOW__ protocol must not hold forever — a real install lands).
INSTR=$(instr_for gatewinclr)
new_fixture "" ""
STJSON="$ROOT/lig-state-clear3.json"
printf '{"lifecycle": "executing", "pause": {"active": false, "reason": null, "actor": null, "paused_tasks": []}}' > "$STJSON"
sed -i '' "s|HERMES_STATE_DB=|CAMPAIGN_STATE_PATH='$STJSON'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"
seed_lease -30
LOG="$ROOT/lig-gwinclr"; rm -f "$LOG"
set_idle_fixture
WOUTTZ=$(python3 -c '
import datetime, zoneinfo
now = datetime.datetime.now(datetime.timezone.utc)
for name in sorted(zoneinfo.available_timezones()):
    if "/" not in name:
        continue
    w = now.astimezone(zoneinfo.ZoneInfo(name))
    if w.weekday() < 5 and w.hour >= 11:
        print(name); break
else:
    print("")')
if [ -z "$WOUTTZ" ]; then
  echo "SKIP lig_gatewinclr_*: no outside-window zone exists right now (host clock edge)"
  SKIP=$((SKIP+1))
else
sed -i '' "s|HERMES_STATE_DB=|SCHED_TZ='$WOUTTZ'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"
pin_install_test_mode
FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=20 \
  "$CC" "$S" set --after-idle 20 "$INSTR" 1m >"$ROOT/lig-gwinclr-arm.log" 2>&1; ARM_RC=$?
assert "lig_gatewinclr_armed" 0 "$ARM_RC" "$(cat "$ROOT/lig-gwinclr-arm.log")"
WC_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - WC_T0)) -ge 30 ]; do sleep 0.5; done
CLRSTAT=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["status"])' "$S/install_receipt.json" 2>/dev/null)
assert "lig_gatewinclr_installs" "installed" "$CLRSTAT"
assert "lig_gatewinclr_send_happened" 0 "$(send_logged "$LOG")" "a clean out-of-window verdict clears the gate"
fi

# (i) A9 (re-opened A8): a clean zero-exit with UNRECOGNIZED output (stray stdout e.g.
# sitecustomize/pth prints, a polluted __INWINDOW__) must HOLD — the A8 wildcard cleared
# the gate on it (fail-open). Seam: a PYTHONPATH dir with a sitecustomize.py that prints
# one stray line — inherited ONLY by this fixture's probe subprocesses (sitecustomize is
# imported by every fresh python in the arm chain, so the scheduler's window probe emits
# the noise; unrelated probes run without it).
INSTR=$(instr_for gatepollute)
new_fixture "" ""
# deliberately NO CAMPAIGN_STATE_PATH pin: in TEST mode the pin gate skips, so the WINDOW
# probe is the deciding gate (a pinned STATE would let the state python's noise-prefixed
# capture hold first with a state verdict instead of the window reason — the mini repro
# showed exactly that: verdict lines 'noise\n__CLEAR__' recorded as holds).
seed_lease -30
LOG="$ROOT/lig-gpoll"; rm -f "$LOG"
set_idle_fixture
# the shared WOUTTZ2 lives in the later A8-probe block; this gate-section probe needs its
# own zone hunt (same predicate: weekday, LOCAL hour >= 11 => outside 07:00-11:01).
GPTZ=$(python3 -c '
import datetime, zoneinfo
now = datetime.datetime.now(datetime.timezone.utc)
for name in sorted(zoneinfo.available_timezones()):
    if "/" not in name:
        continue
    w = now.astimezone(zoneinfo.ZoneInfo(name))
    if w.weekday() < 5 and w.hour >= 11:
        print(name); break
else:
    print("")')
if [ -z "$GPTZ" ]; then
  echo "SKIP lig_gatepollute_*: no outside-window zone exists right now (host clock edge)"
  SKIP=$((SKIP+1))
else
POLDIR="$ROOT/pollute"; mkdir -p "$POLDIR"
printf 'print("__INWINDOW__ STRAY (sitecustomize noise)")\n' > "$POLDIR/sitecustomize.py"
sed -i '' "s|HERMES_STATE_DB=|SCHED_TZ='$GPTZ'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"
# DIRECT scheduler launch (the A8-probe shape): PYTHONPATH must NOT ride the arm — the
# controller's own LRPID python captures would swallow the stray line and the arm would
# refuse (pid capture poisoned). Write the intent in-place, launch install_scheduler.sh
# with PYTHONPATH set: only the scheduler's probe subprocesses see the noise.
write_a8_intent_probe() {  # minimal VALID intent; duplicate of the A8-block helper (defined later there)
  INSTR="$1" SERVED="$S" python3 - <<'PY'
import base64, hashlib, json, os
instr = os.environ["INSTR"]
wire = "Run the ACD watch-shift: read " + instr + " and follow it exactly"
d = {"armed_at": 0.0, "budget_secs": "60", "interval_secs": "60", "interval_token": "1m",
     "instruction_path": instr, "instruction_b64": base64.b64encode(open(instr, "rb").read()).decode(),
     "prompt": wire, "prompt_sha256": hashlib.sha256(wire.encode()).hexdigest(),
     "session_id": "local-abc", "served_dir": os.environ["SERVED"]}
with open(os.path.join(os.environ["SERVED"], "install_intent.json"), "w") as f:
    json.dump(d, f)
PY
}
write_a8_intent_probe "$INSTR"
LOG="$ROOT/lig-gpoll"; rm -f "$LOG"
PYTHONPATH="$POLDIR" SCHED_TZ="$GPTZ" FK_NODE_LOG="$LOG" INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=4 \
  bash "$HERE/install_scheduler.sh" "$S" >"$ROOT/lig-gpoll-sched.log" 2>&1
GPSTAT=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));a=d["attempts"];print(";".join(x["verdict_line"] for x in a if x.get("holds")) or d["status"])' "$S/install_receipt.json" 2>/dev/null)
assert_contains "lig_gatepollute_hold_unrecognized" "held: window (unrecognized checker output" "$GPSTAT"
assert "lig_gatepollute_zero_sends" 1 "$(send_logged "$LOG")" "fail-closed: stray probe output must NEVER open the gate"
PYTHONPATH=""
fi
FK_MUTATE_DB="" FK_DB="" FK_READ_TEXT="" FK_FIRST_TEXT=""

# (f) INSTALL_TEST_MODE=1 skips the pin gate (recorded in the receipt; the ONLY skip exception)
INSTR=$(instr_for gatetest)
new_fixture "" ""
seed_lease -30
LOG="$ROOT/lig-gtest"; rm -f "$LOG"
set_idle_fixture
pin_install_test_mode
FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" \
FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=20 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
S_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - S_T0)) -ge 30 ]; do sleep 0.5; done
RECEIPT_STATUS=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["status"])' "$S/install_receipt.json" 2>/dev/null)
assert "lig_testmode_installs" "installed" "$RECEIPT_STATUS"
assert "lig_testmode_recorded_true" "True" "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["test_mode"])' "$S/install_receipt.json" 2>/dev/null)"

echo "== lig t1: scheduler-level unknown-S2 hold (A5/OCR fix 8: full scheduler pass) =="
# expired lease + S2 UNKNOWN (foreign state value): the FULL scheduler (not just the gated child)
# must record `held: unknown-S2` in the receipt WITHOUT consuming attempts — the fixture keeps
# S2 unknown for the whole budget, so the receipt shows N hold records and ZERO consumed attempts.
INSTR=$(instr_for schedunk)
new_fixture "" ""
seed_lease -30     # S1 idle
LOG="$ROOT/lig-sunklog"; rm -f "$LOG"
set_idle_fixture
FK_SHOW_STATE="mystery-unknown-state"   # S2 unknown for EVERY attempt
pin_install_test_mode
FK_NODE_LOG="$LOG" INSTALL_ATTEMPTS=3 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=6 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
assert "lig_sched_unknown_armed" 0 "$RC" "$OUT"
S_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - S_T0)) -ge 30 ]; do sleep 0.5; done
SUNK=$(python3 - <<PYEOF
import json, sys
d = json.load(open("$S/install_receipt.json"))
attempts = d["attempts"]
holds = [a for a in attempts if a.get("holds")]
consumed = [a for a in attempts if a.get("exit_code") is not None]
unk = [a for a in holds if any("unknown-S2" in h for h in a["holds"])]
print("ok" if d["status"] == "budget-exhausted" and len(unk) >= 1 and len(consumed) == 0 and len(attempts) == len(holds) else "bad: status=%s attempts=%d holds=%d consumed=%d" % (d["status"], len(attempts), len(holds), len(consumed)))
PYEOF
) 2>/dev/null
assert "lig_sched_unknown_hold_not_attempt" "ok" "$SUNK"
assert "lig_sched_unknown_zero_sends" 1 "$(send_logged "$LOG")" "unknown-S2 holds must NEVER send"

# scheduler-level BUSY refusal counter-case: consumed attempt, no hold record
INSTR=$(instr_for schedbusy)
new_fixture "" ""
seed_lease 600     # S1 busy throughout
LOG="$ROOT/lig-sbusylog"; rm -f "$LOG"
set_idle_fixture
pin_install_test_mode
FK_NODE_LOG="$LOG" INSTALL_ATTEMPTS=2 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=6 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
assert "lig_schedbusy_armed" 0 "$RC" "$OUT"
S_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - S_T0)) -ge 30 ]; do sleep 0.5; done
SBUSY=$(python3 - <<PYEOF
import json, sys
d = json.load(open("$S/install_receipt.json"))
consumed = [a for a in d["attempts"] if a.get("exit_code") is not None]
holds = [a for a in d["attempts"] if a.get("holds")]
print("ok" if d["status"] == "refused-agent-running" and len(consumed) == 2 and len(holds) == 0 else "bad: status=%s consumed=%d holds=%d" % (d["status"], len(consumed), len(holds)))
PYEOF
) 2>/dev/null
assert "lig_schedbusy_consumed_no_hold" "ok" "$SBUSY"

echo "== lig t1: scheduler ALREADY classification (A5/OCR fix 3) =="
# The row must appear AFTER arming (a pre-seeded suitable row makes the CONTROLLER exit ALREADY
# at step 0 — no scheduler ever runs). Shape: arm on an idle fixture with NO row; the first
# attempt refuses busy (lease seeded), the row lands mid-budget (external install), the NEXT
# attempt's gated child exits 0 ALREADY; the scheduler must classify it as installed (goal
# achieved), never env-error, attempt verdict recorded.
INSTR=$(instr_for schedalr)
new_fixture "" ""
seed_lease 3     # A6/OCR LOW: widened margins (was 2) — the row must land while attempts are
                 # still refused, and the first idle attempt must come AFTER the row: lease to
                 # ~3s, row seeded at ~0.6s (inside the refused phase), attempts at 0.5/1.0/…/2.5s
                 # refuse, the first post-lease attempt (≥3s) finds idle+row -> ALREADY (never a send)
set_idle_fixture
pin_install_test_mode
LOG="$ROOT/lig-salrlog"; rm -f "$LOG"
FK_NODE_LOG="$LOG" INSTALL_ATTEMPTS=6 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=10 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
assert "lig_schedalr_armed" 0 "$RC" "$OUT"
ROW=${LOOP_ACTIVE_60/INSTR_PLACEHOLDER/$INSTR}
sleep 0.6   # row lands WHILE attempts are still being refused (lease to ~3s; the A5-era 1.2s
            # blind sleep raced the lease and the scheduler wait with no sync at all)
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', '$ROW');"
S_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - S_T0)) -ge 30 ]; do sleep 0.5; done
SALR=$(python3 - <<PYEOF
import json, sys
d = json.load(open("$S/install_receipt.json"))
consumed = [a for a in d["attempts"] if a.get("exit_code") is not None]
v = consumed[-1]["verdict_line"] if consumed else ""
print("ok" if d["status"] == "installed" and len(consumed) >= 1 and "ALREADY" in v else "bad: status=%s verdicts=%s" % (d["status"], [a["verdict_line"] for a in d["attempts"]]))
PYEOF
) 2>/dev/null
assert "lig_schedalr_already_installed" "ok" "$SALR"
assert "lig_schedalr_no_send" 1 "$(send_logged "$LOG")" "ALREADY reuse must never send"

echo "== lig t1: receipt attempts cap (A6/OCR fix 2: attempts_capped reachable) =="
# A hold-loop fixture (missing CAMPAIGN_STATE_PATH pin, production mode => held forever,
# zero sends). A7: the cap is driven DETERMINISTICALLY via INSTALL_MAX_ATTEMPT_RECORDS=10
# (default 200 unchanged) — the A6 shape relied on wall-clock budget to accumulate >200
# holds, which host timing made flaky (121 accumulated on one host: cap never fired, the
# fixture FAILED). At MAXR=10 the cap fires on the 11th hold record, far inside even a
# slow host's budget. The receipt must record the cap honestly — attempts_capped=true,
# attempts_total = the UNBOUNDED count, and a BOUNDED attempts payload (the dict's
# records array, 10 = first-half + second-half split of MAXR). This is also the E2BIG
# regression (A6/OCR fix 3): with the carrier file the over-cap array materializes ONCE
# at receipt time — no env hop can ever carry it (MAX_ARG_STRLEN).
INSTR=$(instr_for capped)
new_fixture "" ""
LOG="$ROOT/lig-cappedlog"; rm -f "$LOG"
set_idle_fixture
FK_NODE_LOG="$LOG" INSTALL_ATTEMPTS=2 INSTALL_POLL_SECS=0.2 INSTALL_BUDGET_SECS=60 \
  INSTALL_MAX_ATTEMPT_RECORDS=10 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
assert "lig_capped_armed" 0 "$RC" "$OUT"
S_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - S_T0)) -ge 90 ]; do sleep 0.5; done
CAPPED=$(python3 - <<PYEOF
import json, sys
d = json.load(open("$S/install_receipt.json"))
att = d["attempts"]
ok = d["status"] == "budget-exhausted" and d.get("attempts_capped") is True \
     and isinstance(att, dict) and att.get("__capped__", 0) >= 11 \
     and isinstance(att.get("records"), list) and len(att["records"]) == 10 \
     and d.get("attempts_total") == att["__capped__"]
print("ok" if ok else "bad: capped=%s total=%s status=%s records=%s" % (d.get("attempts_capped"), d.get("attempts_total"), d["status"], len(att.get("records", [])) if isinstance(att, dict) else len(att)))
PYEOF
) 2>/dev/null
assert "lig_capped_receipt_pin" "ok" "$CAPPED"
assert "lig_capped_zero_sends" 1 "$(send_logged "$LOG")" "a hold loop must NEVER send"

echo "== lig t1: receipt atomicity (scenario 2) =="
# kill the scheduler MID-WRITE: seed a receipt that the writer would replace, then SIGKILL the
# scheduler while it sits in the writer's python (TMP file present) — previous receipt intact,
# no partial JSON at the receipt path. Deterministic seam: run the scheduler against a served
# dir whose intent is fine but whose ATTEMPT exits env-error immediately, so the writer runs at
# once; we SIGKILL it in a tight window only if the tmp file is observable, else the receipt
# lands and we assert the normal integrity invariants (no partial JSON either way).
INSTR=$(instr_for atomic)
new_fixture "" ""
seed_lease 600
set_idle_fixture
LOG="$ROOT/lig-atomlog"; rm -f "$LOG"
pin_install_test_mode   # A8 low (ocr r5): served pin — an ambient INSTALL_TEST_MODE prefix is inert on "$CC" calls (r4 M4 unset-before-source)
FK_NODE_LOG="$LOG" INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.2 INSTALL_BUDGET_SECS=3 \
  "$CC" "$S" set --after-idle 60 "$INSTR" 1m >/dev/null 2>&1 &
ATOM_ARM=$!
S_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - S_T0)) -ge 20 ]; do
  # SIGKILL the scheduler the INSTANT the receipt tmp file appears (mid-write window)
  TMPTMP=$(ls "$S"/.install_receipt.* 2>/dev/null | head -n 1)
  if [ -n "$TMPTMP" ]; then
    SPID=$(pgrep -f "install_scheduler.sh $S$" | head -n 1)
    [ -n "$SPID" ] && kill -KILL "$SPID" 2>/dev/null
    break
  fi
  sleep 0.05
done
wait "$ATOM_ARM" 2>/dev/null
REC="$S/install_receipt.json"
if [ -f "$REC" ]; then
  PARSE=$(python3 -c 'import json,sys;json.load(open(sys.argv[1]));print("ok")' "$REC" 2>/dev/null)
  assert "lig_atomic_receipt_valid_json" "ok" "$PARSE"
  MODE=$(python3 -c 'import os,sys;print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$REC" 2>/dev/null)   # A6/OCR LOW: portable perms check
  assert "lig_atomic_receipt_0600" "600" "$MODE"
  LEFT_TMP=$(ls "$S"/.install_receipt.* 2>/dev/null | wc -l | tr -d ' ')
  assert "lig_atomic_no_tmp_left" 0 "$(( LEFT_TMP > 0 ? 1 : 0 ))" "tmp files are cleaned even on the kill path"
else
  # killed mid-write BEFORE the rename: receipt absent (never partial) — tmp leftover allowed,
  # the receipt JSON itself must NOT exist (A6/OCR fix 6: the else-branch previously re-tested
  # its own -f condition; this pins the actual claim).
  assert "lig_atomic_killed_no_partial_receipt" 0 "$([ -f "$REC" ] && echo 1 || echo 0)" "no partial JSON at the receipt path after SIGKILL"
fi

echo "== lig t1: A6/OCR fix 9 regression: corrupt intent at scheduler start =="
# A corrupted/changed install_intent.json (partial JSON) must be an EXPLICIT env-error at
# scheduler startup (exit 2 FATAL), never partial assignments feeding the loop under set -u.
INSTR=$(instr_for corruptintent)
new_fixture "" ""
seed_lease 600
set_idle_fixture
# A6/OCR fix 9 regression: a corrupted/changed intent (partial JSON) must be an EXPLICIT
# env-error at SCHEDULER startup (exit 2 + named FATAL), never partial assignments under
# set -u/e. Probed DIRECTLY (no arm): the arming invocation's overlap guard (intent without
# receipt => REFUSED 3) is a different contract and would mask the scheduler startup verdict.
printf '{"budget_secs": "60", "interval_se' > "$S/install_intent.json"   # shrunk mid-write file
DLOG=$(INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=2 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=6 \
  bash "$HERE/install_scheduler.sh" "$S" 2>&1); SCH_RC=$?
assert "lig_corrupt_scheduler_exit2" 2 "$SCH_RC" "$DLOG"
assert_contains "lig_corrupt_intent_named" "install intent unusable" "$DLOG"
[ -f "$S/install_receipt.json" ] && assert "lig_corrupt_no_receipt" 0 1 "no receipt before intent validation" || assert "lig_corrupt_no_receipt" 0 0

echo "== lig t1: A8 M2: TERM kills the in-flight gated child (no orphaned sender) =="
# The gated child must never outlive the scheduler: on TERM the handler TERM+KILLs the
# tracked child BEFORE finalizing the interrupted receipt. Fixture: scheduler in TEST mode
# with the window pinned OPEN (clean gate), attempt 1 launches the child, whose fake node
# (TERM-immune stub) waits on a marker file; the scheduler gets TERM as soon as the send
# is observable; the child must be GONE (killed) and exactly one receipt ('interrupted')
# must land. The stub proves the point: a TERM-IGNORING node can only die via the
# handler's KILL escalation.
INSTR=$(instr_for a8m2)
new_fixture "" ""
seed_lease -30
set_idle_fixture
STJSON="$ROOT/lig-state-clear4.json"
printf '{"lifecycle": "executing", "pause": {"active": false, "reason": null, "actor": null, "paused_tasks": []}}' > "$STJSON"
sed -i '' "s|HERMES_STATE_DB=|CAMPAIGN_STATE_PATH='$STJSON'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"
# A8 direct-scheduler probes: compute the window-seam zones ONCE (inside + outside; the
# fixture-clock seam rides the scheduler's ENVIRONMENT in TEST mode — campaign-chat.env
# sourcing does not export, and these probes invoke install_scheduler.sh DIRECTLY). Each
# probe's served dir also gets a minimal VALID intent written directly (the gated child
# must find a runnable controller; M4 covers the fallback-materialization path explicitly).
write_a8_intent() {  # write_a8_intent <instr> — minimal VALID install_intent.json in $S
  INSTR="$1" SERVED="$S" python3 - <<'PY'
import base64, hashlib, json, os
instr = os.environ["INSTR"]
wire = "Run the ACD watch-shift: read " + instr + " and follow it exactly"
d = {"armed_at": 0.0, "budget_secs": "60", "interval_secs": "60", "interval_token": "1m",
     "instruction_path": instr, "instruction_b64": base64.b64encode(open(instr, "rb").read()).decode(),
     "prompt": wire, "prompt_sha256": hashlib.sha256(wire.encode()).hexdigest(),
     "session_id": "local-abc", "served_dir": os.environ["SERVED"]}
with open(os.path.join(os.environ["SERVED"], "install_intent.json"), "w") as f:
    json.dump(d, f)
PY
}
WOUTTZ2=$(python3 -c '
import datetime, zoneinfo
now = datetime.datetime.now(datetime.timezone.utc)
for name in sorted(zoneinfo.available_timezones()):
    if "/" not in name:
        continue
    w = now.astimezone(zoneinfo.ZoneInfo(name))
    if w.weekday() < 5 and w.hour >= 11:
        print(name); break
else:
    print("")')
if [ -z "$WOUTTZ2" ]; then
  echo "SKIP a8m2_/a8m3_/a8m4_/a8m5_*: no outside-window zone exists right now (host clock edge)"
  SKIP=$((SKIP+4))
else
# A7 M4: the unset-before-sourcing hygiene list covers SCHED_TZ — the fixture clock seam rides
# EACH fixture's env file via a8_pin_sched_tz (a fresh new_fixture drops the pin until the
# helper re-appends it), never the ambient environment — for CONTROLLER-ARMED fixtures the
# controller re-exports its SOURCED value to the detached scheduler. The A8-block DIRECT
# scheduler probes (install_scheduler.sh launched without the controller) read SCHED_TZ from
# their own environment, so the helper ALSO exports it ambient; the scheduler honors a
# pinned SCHED_TZ only in TEST_MODE, so the export is inert outside these probes.
a8_pin_sched_tz() { sed -i '' "s|HERMES_STATE_DB=|SCHED_TZ='$WOUTTZ2'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"; export SCHED_TZ="$WOUTTZ2"; }
a8_pin_sched_tz
# A8 M2 TERM-kill fixture: the send stub touches the STARTED marker, then hangs on a
# RELEASE file that never appears — the child can only be ended by the scheduler's signal
# handler (the send watchdog is the backstop). M2ORIG: the original $BIN/node is swapped
# for the stub (guarded swap/restore); the M3 probes below need the REAL fake node back.
cat > "$BIN/a8m2-stub" <<'STUB'
#!/bin/bash
: > "$A8M2_MARKER"    # visible: the send STARTED
i=0
while [ "$i" -lt 240 ]; do [ -f "$A8M2_RELEASE" ] && break; sleep 0.5; i=$((i+1)); done
exit 0
STUB
chmod +x "$BIN/a8m2-stub"
swap_node_to "$BIN/a8m2-stub" a8m2bak
export A8M2_MARKER="$ROOT/a8m2-started" A8M2_RELEASE="$ROOT/a8m2-release-never"
LOG="$ROOT/a8m2-log"; rm -f "$LOG" "$A8M2_MARKER"
write_a8_intent "$(instr_for a8m2)"
INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=25 \
  bash "$HERE/install_scheduler.sh" "$S" >"$ROOT/a8m2-sched.log" 2>&1 &
A8M2_SCHED=$!
M2_T0=$SECONDS
until [ -f "$A8M2_MARKER" ] || [ $((SECONDS - M2_T0)) -ge 30 ]; do sleep 0.1; done
[ -f "$A8M2_MARKER" ] || { echo "FAIL a8m2_send_started_sync: child never reached the send"; FAIL=$((FAIL+1)); }
kill -TERM "$A8M2_SCHED" 2>/dev/null
M2_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - M2_T0)) -ge 20 ]; do sleep 0.1; done
wait "$A8M2_SCHED" 2>/dev/null
M2STAT=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["status"])' "$S/install_receipt.json" 2>/dev/null)
assert "a8m2_interrupted_receipt" "interrupted" "$M2STAT"
sleep 0.4
# reap-before-verdict (the run-5 lesson): the kill is a chain (controller TERM-trap waits on
# its node stub) — wait BOUNDED (5s) for convergence, then assert; a real orphan persists
# forever and still fails the case.
K_T0=$SECONDS
until [ -z "$(pgrep -f "campaign_controller.sh $S set --idle-gated" | head -n 1)" ] || [ $((SECONDS - K_T0)) -ge 5 ]; do sleep 0.1; done
M2_ALIVE=$(pgrep -f "campaign_controller.sh $S set --idle-gated" | head -n 1)
assert "a8m2_child_killed" "" "${M2_ALIVE:-}" "in-flight gated child (incl. its send-stub/watchdog subshells) must not survive the scheduler's TERM"
restore_node a8m2bak
unset A8M2_MARKER A8M2_RELEASE
fi

echo "== lig t1: A8 M3: exit 1 WITHOUT a VERDICT token = env-error, retryable =="
# exit 1 + 'VERDICT: no-confirmation' stays budget-exhausted (fail-fast); exit 1 without a
# token (the controller's unclassified send-fault path) must be env-error and RETRYABLE:
# attempt 2 runs when the fault clears and installs. FK_EXIT1_NOTOKEN=1 (fake-node knob).
if [ -z "$WOUTTZ2" ]; then
  echo "SKIP a8m3_*: no outside-window zone exists right now (host clock edge)"
  SKIP=$((SKIP+1))
else
a8_pin_sched_tz   # A7 M4: re-pin the seam into THIS fixture's env file (not ambient)
INSTR=$(instr_for a8m3)
new_fixture "" ""
seed_lease -30
set_idle_fixture
STJSON="$ROOT/lig-state-clear5.json"
printf '{"lifecycle": "executing", "pause": {"active": false, "reason": null, "actor": null, "paused_tasks": []}}' > "$STJSON"
sed -i '' "s|HERMES_STATE_DB=|CAMPAIGN_STATE_PATH='$STJSON'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"
write_a8_intent "$INSTR"
LOG="$ROOT/a8m3-log"; rm -f "$LOG" "$ROOT/.sendn"
FK_EXIT1_NOTOKEN=1 FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=2 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=25 \
  bash "$HERE/install_scheduler.sh" "$S" >"$ROOT/a8m3-sched.log" 2>&1
M3STAT=$(python3 - <<PYEOF
import json, sys
d = json.load(open("$S/install_receipt.json"))
att = [a for a in d["attempts"] if a.get("exit_code") is not None]
ok = d["status"] == "installed" and len(att) == 2 and att[0]["exit_code"] == 1 and att[1]["exit_code"] == 0
print("ok" if ok else "bad: status=%s attempts=%s" % (d["status"], [(a["exit_code"], a["verdict_line"][:40]) for a in att]))
PYEOF
) 2>/dev/null
assert "a8m3_exit1_notoken_retries_then_installs" "ok" "$M3STAT"
# exactly ONE send line: attempt 1's (faulting) send wrote the durable row via @WIRE_PROMPT;
# attempt 2 must ALREADY-reuse (exit 0, no resend) — a second line would be a re-send bug.
assert "a8m3_send_then_reuse" 1 "$(grep -c '^test-chat' "$LOG" | tr -d ' ')" "attempt 2 must reuse, never re-send"

echo "== lig t1: A8 M3b: exit 1 WITH no-confirmation token stays budget-exhausted =="
# S1 idle + S2 idle => the child SENDS, then burns its confirm budget instantly
# (SET_CONFIRM 1x0, no durable row): exit 1 WITH the token => budget-exhausted => fail-fast
# (attempt 2 must NEVER run, even though INSTALL_ATTEMPTS=2).
new_fixture "" ""
a8_pin_sched_tz   # A7 M4: re-pin the seam into THIS fixture's env file (not ambient)
seed_lease -30
set_idle_fixture
STJSON="$ROOT/lig-state-clear6.json"
printf '{"lifecycle": "executing", "pause": {"active": false, "reason": null, "actor": null, "paused_tasks": []}}' > "$STJSON"
sed -i '' "s|HERMES_STATE_DB=|CAMPAIGN_STATE_PATH='$STJSON'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"
write_a8_intent "$(instr_for a8m3b)"
LOG="$ROOT/a8m3b-log"; rm -f "$LOG" "$ROOT/.sendn"
SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 FK_EXIT1_NOTOKEN="" FK_NODE_LOG="$LOG" \
  INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=2 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=15 \
  bash "$HERE/install_scheduler.sh" "$S" >"$ROOT/a8m3b-sched.log" 2>&1
M3BSTAT=$(python3 - <<PYEOF
import json, sys
d = json.load(open("$S/install_receipt.json"))
att = [a for a in d["attempts"] if a.get("exit_code") is not None]
ok = d["status"] == "budget-exhausted" and len(att) == 1
print("ok" if ok else "bad: status=%s attempts=%s" % (d["status"], len(att)))
PYEOF
) 2>/dev/null
assert "a8m3b_notoken_budget_failfast" "ok" "$M3BSTAT"

echo "== lig t1: A8 M4: fallback instruction PATH is STABLE per served dir =="
# With the original instruction file deleted, the materialized fallback must live at ONE
# stable path (<served>/.lig-instr-fallback.md) across arms, so the durable row (written
# with the sent path at send time) can ALREADY-match on the next arm. Probe: arm 1 DIRECT
# with the instruction file already deleted (the child sends the fallback path; @WIRE_PROMPT
# pins the row to the SENT prompt, which embeds that path), then arm 2 DIRECT on the same
# served dir: the own-timer reuse check must see the row as its OWN => ALREADY, zero sends.
INSTR=$(instr_for a8m4)
new_fixture "" ""
a8_pin_sched_tz   # A7 M4: re-pin the seam into THIS fixture's env file (not ambient)
seed_lease -30
set_idle_fixture
STJSON="$ROOT/lig-state-clear7.json"
printf '{"lifecycle": "executing", "pause": {"active": false, "reason": null, "actor": null, "paused_tasks": []}}' > "$STJSON"
sed -i '' "s|HERMES_STATE_DB=|CAMPAIGN_STATE_PATH='$STJSON'\nHERMES_STATE_DB=|" "$S/campaign-chat.env"
write_a8_intent "$INSTR"
LOG="$ROOT/a8m4-log"; rm -f "$LOG" "$ROOT/.sendn"
rm -f "$INSTR"   # arm 1 must fall back to the materialized path
FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=25 \
  bash "$HERE/install_scheduler.sh" "$S" >"$ROOT/a8m4-sched1.log" 2>&1
M4A=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["status"])' "$S/install_receipt.json" 2>/dev/null)
assert "a8m4_arm1_installs" "installed" "$M4A"
assert "a8m4_arm1_sent" 0 "$(send_logged "$LOG")"
rm -f "$S/install_receipt.json"
LOG2="$ROOT/a8m4-log2"; rm -f "$LOG2"
FK_NODE_LOG="$LOG2" FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.5 INSTALL_BUDGET_SECS=25 \
  bash "$HERE/install_scheduler.sh" "$S" >"$ROOT/a8m4-sched2.log" 2>&1
M4STAT=$(python3 - <<PYEOF
import json, sys
d = json.load(open("$S/install_receipt.json"))
att = [a for a in d["attempts"] if a.get("exit_code") is not None]
v = att[-1]["verdict_line"] if att else ""
ok = d["status"] == "installed" and "ALREADY" in v
print("ok" if ok else "bad: status=%s verdict=%s" % (d["status"], v))
PYEOF
) 2>/dev/null
assert "a8m4_second_arm_already" "ok" "$M4STAT"
assert "a8m4_second_arm_no_send" 1 "$(send_logged "$LOG2")" "the stable fallback path lets the durable row ALREADY-match"

echo "== lig t1: A8 M5: INSTALL_MAX_ATTEMPT_RECORDS survives the detached exec =="
# A pinned cap knob must REACH the detached scheduler (campaign-chat.env sourcing does not
# export; the detached exec drops non-exported vars). Fixture: arm through the controller
# with INSTALL_MAX_ATTEMPT_RECORDS=3 while the session is BUSY (lease held): every attempt
# is a busy refusal (exit 3), the loop retries (attempts set high), hold records ACCUMULATE
# one per poll, the budget expires — the receipt must be capped at 3 with the honest total.
INSTR=$(instr_for a8m5)
new_fixture "" ""
a8_pin_sched_tz   # A7 M4: re-pin the seam into THIS fixture's env file (not ambient)
pin_install_test_mode
seed_lease 600
set_idle_fixture
LOG="$ROOT/a8m5-log"; rm -f "$LOG" "$ROOT/.sendn"
FK_EXIT1_NOTOKEN="" FK_NODE_LOG="$LOG" INSTALL_MAX_ATTEMPT_RECORDS=3 \
  INSTALL_ATTEMPTS=40 INSTALL_POLL_SECS=0.3 INSTALL_BUDGET_SECS=10 \
  run_cc "$S" set --after-idle 20 "$INSTR" 1m
assert "a8m5_armed" 0 "$RC" "$OUT"
M5_T0=$SECONDS
until [ -f "$S/install_receipt.json" ] || [ $((SECONDS - M5_T0)) -ge 30 ]; do sleep 0.5; done
M5STAT=$(python3 - <<PYEOF
import json, sys
d = json.load(open("$S/install_receipt.json"))
att = d["attempts"]
ok = d.get("attempts_capped") is True and isinstance(att, dict) \
     and att.get("__capped__", 0) >= 4 and isinstance(att.get("records"), list) \
     and len(att["records"]) == 3 and d.get("attempts_total") == att["__capped__"] \
     and d["status"] == "refused-agent-running"
print("ok" if ok else "bad: capped=%s total=%s records=%s status=%s" % (d.get("attempts_capped"), d.get("attempts_total"), len(att.get("records", [])) if isinstance(att, dict) else "?", d["status"]))
PYEOF
) 2>/dev/null
assert "a8m5_cap_reached_scheduler" "ok" "$M5STAT" "the pinned cap (3) must bound the detached scheduler's receipt"
assert "a8m5_zero_sends" 1 "$(send_logged "$LOG")" "busy session must never send"
FK_EXIT1_NOTOKEN="" FK_MUTATE_DB="" FK_DB="" FK_READ_TEXT="" FK_NODE_LOG=""
fi

echo "== lig t1: scheduler hygiene =="
# AC7: the scheduler holds NO lock while sleeping and inherits NO gate fds — overlapping
# pause/stop must SUCCEED while a scheduler sleeps between attempts.
INSTR=$(instr_for hygiene)
new_fixture "" "$HB_ACTIVE_60"
seed_lease 600
set_idle_fixture
pin_install_test_mode
LOG="$ROOT/lig-hyglog"; rm -f "$LOG"
FK_NODE_LOG="$LOG" INSTALL_ATTEMPTS=2 INSTALL_POLL_SECS=5 INSTALL_BUDGET_SECS=30 \
  run_cc "$S" set --after-idle 60 "$INSTR" 1m
assert "lig_hyg_armed" 0 "$RC" "$OUT"
# while the scheduler is sleeping (receipt not yet final), a pause must NOT be refused by the
# lock AND must SUCCEED: the fixture seeds an ACTIVE legacy heartbeat so the pause tiebreak
# lands on heartbeat:<sid> (loop absent), and the fake gateway flips that row on the poll read.
OUTP=$(SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 FK_READ_TEXT='⏸ Loop paused: hyg' FK_DB="$FXSTATE" FK_MUTATE_DB="heartbeat:local-abc|status|paused" "$CC" "$S" pause 2>&1); RC_P=$?
case "$OUTP" in *"another controller invocation holds"*) assert "lig_hyg_pause_not_lock_blocked" 0 1 "scheduler holds the lock while sleeping: $OUTP";; *) assert "lig_hyg_pause_not_lock_blocked" 0 0;; esac
assert "lig_hyg_pause_succeeded" 0 "$RC_P" "pause must SUCCEED while a scheduler sleeps (no lock refusal)" "$OUTP"
assert_contains "lig_hyg_pause_ok_line" "pause ok: durable heartbeat:<local-abc> status=paused" "$OUTP"
HBS_HYG=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='heartbeat:local-abc';")
assert "lig_hyg_heartbeat_flipped_paused" "paused" "$HBS_HYG"
# and no gate fd leaks: a scheduler-running arming invocation leaves NO controller.lock claim side-car
[ -e "$S/controller.lock.claim" ] && assert "lig_hyg_no_lock_sidecar" 0 1 "side-car present outside a controller run" || assert "lig_hyg_no_lock_sidecar" 0 0

echo "== lig t1: status structural NATIVE rule (AC5) =="
# (a) restatement-only tail (no post-send opener row) => NATIVE: none (no post-send /loop turn found)
INSTR=$(instr_for natrest)
new_fixture "" ""
set_idle_fixture
FK_READ_TEXT='the loop is installed and ticks every minute (coordinator prose)' run_cc "$S" status
assert "lig_status_restatement_rc" 0 "$RC" "$OUT"
assert "lig_status_restatement_native_none" "NATIVE: none (no post-send /loop turn found)" "$(printf '%s' "$OUT" | grep '^NATIVE:')"
ROWS_OUT=$(printf '%s' "$OUT" | grep '^ROWS:')
assert "lig_status_restatement_rows_unchanged" 1 "$([ -n "$ROWS_OUT" ] && echo 1 || echo 0)" "ROWS line still printed"

# (b) genuine post-send opener row => NATIVE prints the tail
INSTR=$(instr_for natopen)
new_fixture "" ""
seed_opener
set_idle_fixture
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' run_cc "$S" status
assert "lig_status_opener_rc" 0 "$RC" "$OUT"
assert "lig_status_opener_native_line" "NATIVE: ↻ Loop set (every 1m): Run the ACD watch-shift" "$(printf '%s' "$OUT" | grep '^NATIVE:')"
assert "lig_status_opener_rows" "ROWS: loop=absent legacy=absent" "$(printf '%s' "$OUT" | grep '^ROWS:')"

# (c) opener row for a DIFFERENT (older) send — timestamp before the run's baseline => none
INSTR=$(instr_for natold)
new_fixture "" ""
sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'user', '/loop 30m old send text', 1.0);"
set_idle_fixture
FK_READ_TEXT='restatement again' run_cc "$S" status
assert "lig_status_old_opener_still_none" "NATIVE: none (no post-send /loop turn found)" "$(printf '%s' "$OUT" | grep '^NATIVE:')"

# (d) messages table read failure => exit 2 (fail-closed everywhere)
INSTR=$(instr_for natfault)
new_fixture "" ""
sqlite3 "$FXSTATE" "DROP TABLE messages;"
set_idle_fixture
FK_READ_TEXT='x' run_cc "$S" status
assert "lig_status_opener_fault_exit2" 2 "$RC" "$OUT"

# (e) no messages rows at all (opener scan returns 0) => NATIVE none
INSTR=$(instr_for natempty)
new_fixture "" ""
set_idle_fixture
FK_READ_TEXT='prose only' run_cc "$S" status
assert "lig_status_no_openers_none" "NATIVE: none (no post-send /loop turn found)" "$(printf '%s' "$OUT" | grep '^NATIVE:')"

# (f) B6/OCR fix 5a: PREFIX matching is the frozen rule — an opener row carrying the exact
# sent text PLUS a gateway suffix (e.g. '(edited)') must still qualify (pre-fix the pattern
# lacked the trailing % => EXACT equality => NATIVE none).
INSTR=$(instr_for natprefix)
new_fixture "" ""
seed_opener_suffixed ' (annotated by the gateway)'
set_idle_fixture
FK_READ_TEXT='↻ Loop set (every 1m): annotated run' run_cc "$S" status
assert "lig_status_prefix_suffix_opener_qualifies" "NATIVE: ↻ Loop set (every 1m): annotated run" "$(printf '%s' "$OUT" | grep '^NATIVE:')"

# (g) B6/OCR fix 5b: a fresh opener row WITHOUT a following assistant reply must NOT leak
# the stale pre-send tail — NATIVE: none (BINDING: no fresh reply after the opener = no
# native claim), even though the settled tail differs from the baseline.
INSTR=$(instr_for natstale)
new_fixture "" ""
sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'assistant', 'stale reply from before the send', $(python3 -c 'import time;print(time.time()-30)'));"
sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'user', '/loop status', $(python3 -c 'import time;print(time.time()+10)'));"
set_idle_fixture
FK_FIRST_TEXT='stale reply from before the send' FK_READ_TEXT='stale reply from before the send' run_cc "$S" status
assert "lig_status_stale_tail_fresh_opener_rc" 0 "$RC" "$OUT"
assert "lig_status_fresh_opener_no_reply_none" "NATIVE: none (no post-send /loop turn found)" "$(printf '%s' "$OUT" | grep '^NATIVE:')"

# (g2) the stale-tail misattribution is BLOCKED when the opener row is itself stale (landed
# BEFORE this send, timestamp <= SEND_T0, and no fresh qualifier follows): the pre-send
# tail must yield NATIVE: none, never the stale reply.
INSTR=$(instr_for natstale2)
new_fixture "" ""
sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'assistant', 'stale reply from before the send', $(python3 -c 'import time;print(time.time()-30)'));"
sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'user', '/loop status', $(python3 -c 'import time;print(time.time()-40)'));"
set_idle_fixture
FK_FIRST_TEXT='stale reply from before the send' FK_READ_TEXT='stale reply from before the send' run_cc "$S" status
assert "lig_status_stale_opener_stale_tail_none" "NATIVE: none (no post-send /loop turn found)" "$(printf '%s' "$OUT" | grep '^NATIVE:')"

# (g3) positive precedence control: a stale assistant reply BEFORE the opener + the FRESH
# reply AFTER it — the opener PRECEDES its reply, so the rule qualifies and NATIVE is the
# settled fresh tail (the stale pre-send tail is never leaked).
INSTR=$(instr_for natpair)
new_fixture "" ""
sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'assistant', 'stale reply from before the send', $(python3 -c 'import time;print(time.time()-30)'));"
sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'user', '/loop status', $(python3 -c 'import time;print(time.time()+10)'));"
sqlite3 "$FXSTATE" "INSERT INTO messages(session_id, role, content, timestamp) VALUES('local-abc', 'assistant', 'fresh reply after the opener', $(python3 -c 'import time;print(time.time()+15)'));"
set_idle_fixture
FK_FIRST_TEXT='stale reply from before the send' FK_READ_TEXT='fresh reply after the opener' run_cc "$S" status
assert "lig_status_pair_precedence_rc" 0 "$RC" "$OUT"
assert "lig_status_pair_precedence_native" "NATIVE: fresh reply after the opener" "$(printf '%s' "$OUT" | grep '^NATIVE:')"

# (h) fix 11 regression: an apostrophe in the SENT TEXT (here: a set whose instruction path
# carries one) must not corrupt the .param binding — the scan still answers, exit 0.
INSTR="$ROOT/it's-quoted-instr.md"; printf 'watch the thing\n' > "$INSTR"
new_fixture "" ""
seed_opener_suffixed ' (annotated by the gateway)'
set_idle_fixture
FK_READ_TEXT='↻ Loop set (every 1m): quoted path' run_cc "$S" status
assert "lig_status_apostrophe_text_scan_ok" 0 "$RC" "$OUT"
case "$OUT" in
  *"FATAL: durable read failed (opener scan)"*) FAIL=$((FAIL+1)); echo "FAIL lig_status_apostrophe_no_scan_fault: apostrophe corrupted the binding";;
  *) PASS=$((PASS+1)); echo "PASS lig_status_apostrophe_no_scan_fault";;
esac

echo "== lig t1: state-db write invariance (non-goal guard) =="
INSTR=$(instr_for roguard)
new_fixture "" ""
seed_lease 600
SNAP_BEFORE=$(sqlite3 "$FXSTATE" "SELECT key||'='||value FROM state_meta ORDER BY key;" ; sqlite3 "$FXSTATE" "SELECT conversation_id||holder FROM session_turn_leases;")
set_idle_fixture
FK_READ_TEXT='x' run_cc "$S" set --idle-gated "$INSTR" 1m
SNAP_AFTER=$(sqlite3 "$FXSTATE" "SELECT key||'='||value FROM state_meta ORDER BY key;" ; sqlite3 "$FXSTATE" "SELECT conversation_id||holder FROM session_turn_leases;")
assert "lig_ro_db_untouched" "$SNAP_BEFORE" "$SNAP_AFTER" "mode=ro invariant: no HERMES_STATE_DB writes anywhere"

echo "== aro t1: reconcile decision matrix (AC4) =="
# Fixtures run against temp HERMES_HOME/served dirs ONLY (new_fixture mktemp roots) — never
# ~/.hermes, never the live state.db. Reconcile = fail-closed: identity refusal (exit 2,
# ZERO writes), HOLD on unmarked pauses, REFUSE on marker/STATE disagreement and 2nd cleared
# re-arm, exactly-once restores verified from durable state.

# helper: campaign STATE fixture (lifecycle field drives the STATE-agreement legs)
seed_state_lifecycle() {  # seed_state_lifecycle <lifecycle> [canonical-id] — §7-setup analog: STATE pin + runtime SHA record
  # canon-fix r2: STATE's `campaign.id` field must carry THIS fixture's canonical id — the
  # literal 'aro' at EVERY fixture would trip the session/cron identity gates for any other
  # canonical id (REFUSED: STATE campaign id aro != served campaign id … — the 86-FAIL class
  # in the coordinator run at eef8125). Optional arg 2 = canonical id; default "test-chat"
  # keeps every pre-canon cell (served CAMPAIGN_CHAT_ID='test-chat', no CAMPAIGN_ID pin)
  # byte-identical; canon cells override (alpha/beta/legacy).
  local st_canon="${2:-test-chat}"
  printf '{"schema_version": 2, "revision": 1, "lifecycle": "%s", "campaign": {"id": "%s", "name": "%s", "prefix": "aro"}}' "$1" "$st_canon" "$st_canon" > "$ROOT/aro-state-$$.json"
  # append the pin to THIS fixture's env file (new_fixture wrote it fresh)
  grep -q CAMPAIGN_STATE_PATH "$S/campaign-chat.env" || printf "CAMPAIGN_STATE_PATH='%s'\n" "$ROOT/aro-state-$$.json" >> "$S/campaign-chat.env"
  # the hash-pin record is part of the setup surface (dir 23): reconcile refuses without it
  grep -q CAMPAIGN_HERMES_BIN "$S/campaign-chat.env" || printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/fake-hermes" >> "$S/campaign-chat.env"
  "$CC" "$S" hash-pin >/dev/null 2>&1 || { echo "FATAL: fixture hash-pin failed" >&2; exit 2; }
}
# (the loud-fatal fake hermes is created ONCE up top and pinned by new_fixture — A8 M2;
# seed_state_lifecycle's grep-guarded append below is idempotent against it)
recon_env() {  # reconcile session-surface env (identity chain must hold for its surface); runs "$@".
  # FK_* fixture knobs are forwarded EXPLICITLY: a function-call prefix assignment persists in the
  # shell but is NOT exported — run_cc evals them onto the command; recon_env must do the same or
  # the controller subprocess (and its fake node) never sees them (the fixture-7 bug class).
  # r4 M4: INSTALL_TEST_MODE is NOT forwarded — the controller unsets it before sourcing the
  # served env file (ambient trust anchors are irrelevant); the served channel is the env FILE
  # (pin_install_test_mode), which the controller sources after the unset.
  env RECONCILE_SURFACE=session HERMES_SESSION_CHAT_ID=test-chat HERMES_SESSION_ID=local-abc \
    FK_NODE_LOG="${FK_NODE_LOG:-}" FK_READ_TEXT="${FK_READ_TEXT:-}" FK_FIRST_TEXT="${FK_FIRST_TEXT:-}" \
    FK_MUTATE_DB="${FK_MUTATE_DB:-}" FK_DB="${FK_DB:-}" FK_WIRE_STATUS="${FK_WIRE_STATUS:-}" SET_CONFIRM_POLL_N="${SET_CONFIRM_POLL_N:-}" \
    SET_CONFIRM_POLL_SECS="${SET_CONFIRM_POLL_SECS:-}" FK_NODE_MUTATE="${FK_NODE_MUTATE:-}" FK_EXIT1_NOTOKEN="${FK_EXIT1_NOTOKEN:-}" \
    FK_SHOW_RUNTIME="${FK_SHOW_RUNTIME:-}" FK_WIRE_SECS="${FK_WIRE_SECS:-}" HERMES_SESSION_PLATFORM="${HERMES_SESSION_PLATFORM:-}" "$@"   # A8 H3 (ocr r5): FK_EXIT1_NOTOKEN joins the explicit list — matrix cell (28) sets it as a non-exported function-prefix assignment; f1prov: FK_SHOW_RUNTIME rides too (live-host-runtime resolution legs); fr2 r2: FK_WIRE_SECS + the session-platform knob forward (own-channel deliver classification)
}
# M1 (ocr r4): reset every matrix knob at the START of EACH cell — recon_env/run_cc forward the
# CURRENT shell value of every knob on every call, and function-call prefix assignments persist
# in the shell after each direct (non-$()) call, so residue from fixture N silently applied to
# fixture N+1 (e.g. fixture 7 inherited FK_WIRE_STATUS=active from fixture 3, exercising the
# wholesale-write branch instead of the plain write shape; FK_DB residue pointed new send cells
# at PRIOR fixtures' state.db). recon_reset is called at the top of every matrix cell.
# A9 M (ocr r6): the five cells that skipped it ((2)/(6)/(16)/(26)/(29)) now call it —
# the invariant is TRUE again; require it for every new cell.
recon_reset() {
  FK_NODE_LOG=""; FK_READ_TEXT=""; FK_FIRST_TEXT=""; FK_MUTATE_DB=""; FK_DB=""; FK_WIRE_STATUS=""
  FK_NODE_MUTATE=""; SET_CONFIRM_POLL_N=""; SET_CONFIRM_POLL_SECS=""; INSTALL_TEST_MODE=""; FK_EXIT1_NOTOKEN=""; FK_SHOW_OKFALSE=""; FK_SHOW_NORIDENV=""; FK_SHOW_NULLRID=""; FK_SHOW_GARBAGE=""   # A9/t1-fix: reset the envelope-replay knobs too
  FK_WIRE_SECS=""; HERMES_SESSION_PLATFORM=""   # fr2 r2: the fractional-row override + the session platform knob (each cell sets its own)
}
recon_reset
FK_SHOW_UNSETTLED=""; FK_SHOW_TURNLAST=""; FK_SHOW_PLACERID=""; FK_SHOW_NORID=""; FK_SHOW_REALSHAPE=""
FK_SHOW_NOJOURNAL=""; FK_DEL_LOOP_AFTER=""; FK_FLIP_BACK_AT=""; FK_MESSAGES=""; FK_EXIT1_NOTOKEN=""
unset SCHED_TZ 2>/dev/null || true

recon_reset
INSTR=$(instr_for reconok)
new_fixture "$(printf '%s' "$LOOP_ACTIVE_60" | sed 's/INSTR_PLACEHOLDER/INSTRRECON/')" ""
# rewrite the fixture row with the EXACT wire prompt for the reconcile instruction
WP="Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
WESC="${WP//\'/\'\'}"
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WESC')) WHERE key = 'loop:local-abc';"
OUT=$(recon_env "$CC" "$S" reconcile session "$INSTR" 1m 2>&1); RC=$?
assert "aro_recon_active_correct_rc" 0 "$RC" "$OUT"
assert_contains "aro_recon_active_correct_noop" "no-op: own loop active and correct" "$OUT"
assert_contains "aro_recon_verdict" "VERDICT: reconciled" "$OUT"

# (2) active with a WRONG PROMPT (stale instruction) -> replace ONCE (restore `set` confirmed)
# M3 (ocr r2): an active row armed at ANY interval with a matching prompt is a NO-OP — the
# durable interval classifies, so "wrong interval" is no longer a reconcile class for the active
# branch. The replace class is exercised via a stale PROMPT: the row keeps its placeholder
# prompt (never re-pinned), reconcile with the matching instruction classifies
# wrong-instruction-or-interval, and the replace send carries the CALLER interval (1m = 60s;
# RESTORE_REPLACE_CONFIG=1) — the fake node writes interval_seconds 60 (WSECS).
recon_reset   # A9 M (ocr r6): M1 invariant — every matrix cell resets
INSTR=$(instr_for reconwrong)
new_fixture "$(printf '%s' "$LOOP_ACTIVE_1800" | sed 's/INSTR_PLACEHOLDER/INSTRRECON/')" ""
seed_state_lifecycle executing
LOG="$ROOT/aro-recon2"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon2.out" 2>&1; RC=$?
assert "aro_recon_wrong_replace_rc" 0 "$RC" "$(cat "$ROOT/aro-recon2.out")"
assert_contains "aro_recon_wrong_replace_ok" "RESTORE ok" "$(cat "$ROOT/aro-recon2.out")"
assert "aro_recon_wrong_replace_sent" 0 "$(send_logged "$LOG")"
I_NOW=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.interval_seconds') FROM state_meta WHERE key='loop:local-abc';")
assert "aro_recon_wrong_interval_updated" "60.0" "$I_NOW"

# (3) paused + auto origin + STATE executing, budget-exhausted -> restore once (set, max_ticks=0 class)
recon_reset
INSTR=$(instr_for reconbudg)
new_fixture "" ""
seed_state_lifecycle executing
WP="Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
WESC="${WP//\'/\'\'}"
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"\", \"status\": \"paused\", \"mode\": \"interval\", \"interval_seconds\": 60.0, \"ticks_fired\": 12, \"max_ticks\": 12, \"paused_reason\": \"tick budget exhausted (12/12)\"}'));"
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WESC')) WHERE key = 'loop:local-abc';"
printf '{"loop_row": "loop:local-abc", "actor": "auto", "cause": "controller-pause", "timestamp": 1.0, "lifecycle_at_pause": "executing"}\n' > "$S/pause_origin.json"
LOG="$ROOT/aro-recon3"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon3.out" 2>&1; RC=$?
assert "aro_recon_budget_restore_rc" 0 "$RC" "$(cat "$ROOT/aro-recon3.out")"
assert_contains "aro_recon_budget_line" "budget-exhausted" "$(cat "$ROOT/aro-recon3.out")"
assert "aro_recon_budget_restored_active" "active" "$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='loop:local-abc';")"

# (4) paused unmarked -> HOLD, never resume, no send
recon_reset
INSTR=$(instr_for reconunmarked)
new_fixture "$(printf '%s' "$LOOP_PAUSED_60" | sed 's/INSTR_PLACEHOLDER/INSTRRECON/')" ""
seed_state_lifecycle executing
WP="Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
WESC="${WP//\'/\'\'}"
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WESC')) WHERE key = 'loop:local-abc';"
LOG="$ROOT/aro-recon4"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon4.out" 2>&1; RC=$?
assert "aro_recon_unmarked_hold_rc" 0 "$RC" "$(cat "$ROOT/aro-recon4.out")"
assert_contains "aro_recon_unmarked_hold" "HOLD: paused unmarked (manual/user pause)" "$(cat "$ROOT/aro-recon4.out")"
assert_contains "aro_recon_unmarked_verdict" "VERDICT: held" "$(cat "$ROOT/aro-recon4.out")"
assert "aro_recon_unmarked_no_send" 1 "$(send_logged "$LOG")"
assert "aro_recon_unmarked_still_paused" "paused" "$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='loop:local-abc';")"

# (5) marker auto but STATE NOT executing -> REFUSE + notify (exit 3, no send)
recon_reset
INSTR=$(instr_for reconmiss)
new_fixture "" ""
seed_state_lifecycle planning
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"paused\", \"mode\": \"interval\", \"interval_seconds\": 60.0, \"paused_reason\": \"window-paused\"}'));"
printf '{"loop_row": "loop:local-abc", "actor": "auto", "cause": "controller-pause", "timestamp": 1.0, "lifecycle_at_pause": "executing"}\n' > "$S/pause_origin.json"
LOG="$ROOT/aro-recon5"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon5.out" 2>&1; RC=$?
assert "aro_recon_disagree_refuse_rc" 3 "$RC" "$(cat "$ROOT/aro-recon5.out")"
assert_contains "aro_recon_disagree_refuse" "REFUSE: pause origin auto but STATE lifecycle" "$(cat "$ROOT/aro-recon5.out")"
assert "aro_recon_disagree_no_send" 1 "$(send_logged "$LOG")"

# (6) budget paused + STATE lifecycle PLANNING (disagrees with the auto marker's executing
# origin) -> REFUSE class, exit 3, no send. The served pause_origin.json carrier is seeded
# (loop_decision reads the served file — M1), STATE says planning: fail-closed refusal.
# ocr r2 low: seed_state_lifecycle planning directly (hash-pin failure guards + no BSD sed flip).
recon_reset   # A9 M (ocr r6): M1 invariant — every matrix cell resets
INSTR=$(instr_for reconunk)
new_fixture "" ""
seed_state_lifecycle planning
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"paused\", \"mode\": \"interval\", \"interval_seconds\": 60.0, \"paused_reason\": \"tick budget exhausted (3/3)\"}'));"
# M1: the pause-origin carrier is the SERVED FILE — seed it (loop_decision reads this, not state_meta)
printf '{"loop_row": "loop:local-abc", "actor": "auto", "cause": "auto-stop", "timestamp": 1.0, "lifecycle_at_pause": "executing"}\n' > "$S/pause_origin.json"
LOG="$ROOT/aro-recon6"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon6.out" 2>&1; RC=$?
assert "aro_recon_state_unknown_refuse_rc" 3 "$RC" "$(cat "$ROOT/aro-recon6.out")"
# ocr r3 low: pin the refusal WORDING (a wrong refusal branch reaching exit 3 must fail this cell)
assert_contains "aro_recon_state_unknown_refuse_wording" "REFUSE: pause origin auto but STATE lifecycle 'planning' disagrees — operator notify (never a PASS)" "$(cat "$ROOT/aro-recon6.out")"
assert_contains "aro_recon_state_unknown_verdict" "VERDICT: refused" "$(cat "$ROOT/aro-recon6.out")"
assert "aro_recon_state_unknown_no_send" 1 "$(send_logged "$LOG")"

# (7) absent -> arm once (restore set)
recon_reset
INSTR=$(instr_for reconabsent)
new_fixture "" ""
seed_state_lifecycle executing
LOG="$ROOT/aro-recon7"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon7.out" 2>&1; RC=$?
assert "aro_recon_absent_arm_rc" 0 "$RC" "$(cat "$ROOT/aro-recon7.out")"
assert "aro_recon_absent_row_created" "active" "$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='loop:local-abc';")"
# second reconcile = no-op ALREADY class (idempotency of the seam)
recon_env FK_NODE_LOG="$ROOT/aro-recon7b" "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon7b.out" 2>&1; RC=$?
assert "aro_recon_absent_second_noop_rc" 0 "$RC" "$(cat "$ROOT/aro-recon7b.out")"
assert_contains "aro_recon_absent_second_noop" "no-op: own loop active and correct" "$(cat "$ROOT/aro-recon7b.out")"

# (8) cleared -> re-arm ONCE, then REFUSE on the second attempt (carrier marker)
recon_reset
INSTR=$(instr_for reconclr)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"cleared\", \"mode\": \"interval\", \"interval_seconds\": 60.0}'));"
LOG="$ROOT/aro-recon8"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon8.out" 2>&1; RC=$?
assert "aro_recon_cleared_rearm_rc" 0 "$RC" "$(cat "$ROOT/aro-recon8.out")"
assert_contains "aro_recon_cleared_rearm_line" "cleared — re-arm ONCE" "$(cat "$ROOT/aro-recon8.out")"
# A8 stale-at-tip fix: M7 (ocr r4) REMOVES the carrier when the re-arm is CONFIRMED installed
# (self-healing per-event budget; the marker only guards the attempt window) — the old assert
# still expected the pre-M7 once-ever marker.
[ -f "$S/.cleared_rearm_used" ] && assert "aro_recon_cleared_carrier_released_on_confirm" 0 1 "carrier must be RELEASED after the confirmed re-arm (M7)" || assert "aro_recon_cleared_carrier_released_on_confirm" 0 0
# second reconcile: row is now active-correct -> no-op (the carrier matters on the NEXT cleared)
recon_env FK_NODE_LOG="$ROOT/aro-recon8b" "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon8b.out" 2>&1; RC=$?
assert "aro_recon_cleared_second_noop_rc" 0 "$RC"
assert_contains "aro_recon_cleared_second_noop_verdict" "no-op: own loop active and correct" "$(cat "$ROOT/aro-recon8b.out")"
assert_contains "aro_recon_cleared_second_verdict_reconciled" "VERDICT: reconciled" "$(cat "$ROOT/aro-recon8b.out")"

# (8b) M7 (ocr r1): SECOND cleared re-arm -> REFUSE (exit 3, no send) — the exactly-once carrier
# gate. New fixture re-seeds cleared with the carrier marker already present.
recon_reset
INSTR=$(instr_for reconclr2)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"cleared\", \"mode\": \"interval\", \"interval_seconds\": 60.0}'));"
: > "$S/.cleared_rearm_used"
LOG="$ROOT/aro-recon8c"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon8c.out" 2>&1; RC=$?
assert "aro_recon_cleared_second_arm_refuse_rc" 3 "$RC" "$(cat "$ROOT/aro-recon8c.out")"
assert_contains "aro_recon_cleared_second_arm_refuse_line" "REFUSE: cleared already re-armed once" "$(cat "$ROOT/aro-recon8c.out")"
assert "aro_recon_cleared_second_arm_no_send" 1 "$(send_logged "$LOG")"

# (9) own-done + STATE executing -> restore once (R-C3/R-C4 regression class)
recon_reset
INSTR=$(instr_for recondone)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"done\", \"mode\": \"interval\", \"interval_seconds\": 60.0, \"ticks_fired\": 5, \"max_ticks\": 5}'));"
LOG="$ROOT/aro-recon9"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon9.out" 2>&1; RC=$?
assert "aro_recon_done_restore_rc" 0 "$RC" "$(cat "$ROOT/aro-recon9.out")"
assert_contains "aro_recon_done_restore_line" "own-done + STATE executing" "$(cat "$ROOT/aro-recon9.out")"
assert "aro_recon_done_row_active" "active" "$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='loop:local-abc';")"

# (10) own-done + STATE planning -> HOLD (not a permitted continuation)
recon_reset
INSTR=$(instr_for recondone2)
new_fixture "" ""
seed_state_lifecycle planning
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"done\", \"mode\": \"interval\", \"interval_seconds\": 60.0}'));"
LOG="$ROOT/aro-recon10"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon10.out" 2>&1; RC=$?
assert "aro_recon_done_hold_rc" 0 "$RC" "$(cat "$ROOT/aro-recon10.out")"
assert_contains "aro_recon_done_hold_line" "HOLD: own-done + STATE lifecycle 'planning'" "$(cat "$ROOT/aro-recon10.out")"
assert "aro_recon_done_hold_no_send" 1 "$(send_logged "$LOG")"

# (11) foreign row untouched (bit-compare before/after) — route.chat_id differs
recon_reset
INSTR=$(instr_for reconforeign)
new_fixture "" ""
seed_state_lifecycle executing
FOREIGN_ROW='{"prompt": "someone else shift", "status": "active", "mode": "interval", "interval_seconds": 300.0, "route": {"chat_id": "other-chat"}, "max_ticks": 0}'
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', '$FOREIGN_ROW');"
BEFORE=$(sqlite3 "$FXSTATE" "SELECT value FROM state_meta WHERE key='loop:local-abc';")
LOG="$ROOT/aro-recon11"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon11.out" 2>&1; RC=$?
assert "aro_recon_foreign_rc" 0 "$RC" "$(cat "$ROOT/aro-recon11.out")"
assert_contains "aro_recon_foreign_line" "read-only fact, never modified" "$(cat "$ROOT/aro-recon11.out")"
AFTER=$(sqlite3 "$FXSTATE" "SELECT value FROM state_meta WHERE key='loop:local-abc';")
assert "aro_recon_foreign_bit_identical" "$BEFORE" "$AFTER"
assert "aro_recon_foreign_no_send" 1 "$(send_logged "$LOG")"

# (12) identity refusal: session env chat != served pin -> exit 2, ZERO writes
recon_reset
INSTR=$(instr_for reconid)
new_fixture "" ""
seed_state_lifecycle executing
BEFORE_DB=$(sqlite3 "$FXSTATE" "SELECT key||'='||value FROM state_meta ORDER BY key;")
BEFORE_SERVED=$(ls "$S" | sort)
env RECONCILE_SURFACE=session HERMES_SESSION_CHAT_ID=other-chat HERMES_SESSION_ID=x \
  "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon12.out" 2>&1; RC=$?
assert "aro_recon_id_mismatch_rc" 2 "$RC" "$(cat "$ROOT/aro-recon12.out")"
assert_contains "aro_recon_id_mismatch_line" "session env chat other-chat != served pin" "$(cat "$ROOT/aro-recon12.out")"
AFTER_DB=$(sqlite3 "$FXSTATE" "SELECT key||'='||value FROM state_meta ORDER BY key;")
assert "aro_recon_id_zero_db_writes" "$BEFORE_DB" "$AFTER_DB"
AFTER_SERVED=$(ls "$S" | sort)
assert "aro_recon_id_zero_served_writes" "$BEFORE_SERVED" "$AFTER_SERVED"

# (13) missing mandatory identity (no HERMES_SESSION_CHAT_ID) -> exit 2, zero writes
recon_reset   # A8 low (ocr r5): M1 invariant — every matrix cell resets
env RECONCILE_SURFACE=session HERMES_SESSION_ID=local-abc \
  "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon13.out" 2>&1; RC=$?
assert "aro_recon_id_missing_rc" 2 "$RC" "$(cat "$ROOT/aro-recon13.out")"
assert_contains "aro_recon_id_missing_line" "identity missing" "$(cat "$ROOT/aro-recon13.out")"

# (14) cron surface: stamp + campaign id present -> identity ok; NO session env allowed
# (H-3, r2: migrated to the canonical-id contract — the fixture has NO CAMPAIGN_ID pin, so
# CANON_ID falls back to the served CAMPAIGN_CHAT_ID 'test-chat' and the stamp must carry
# that same canonical id; the old literal 'aro' stamp identity-refuses rc 2.)
recon_reset
INSTR=$(instr_for reconcron)
new_fixture "" ""
seed_state_lifecycle executing
pin_install_test_mode
printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
# r4 low: no aro-state-cron.json fixture — nothing reads it (the cron surface resolves STATE via
# the served CAMPAIGN_STATE_PATH pin seeded by seed_state_lifecycle; the dead write invited a
# copy-paste of a convention that does not exist).
LOG="$ROOT/aro-recon14"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  env RECONCILE_SURFACE=cron \
  "$CC" "$S" reconcile cron "$INSTR" 1m > "$ROOT/aro-recon14.out" 2>&1; RC=$?
assert "aro_recon_cron_stamp_ok_rc" 0 "$RC" "$(cat "$ROOT/aro-recon14.out")"
assert_contains "aro_recon_cron_stamp_ok" "IDENTITY: ok (cron surface" "$(cat "$ROOT/aro-recon14.out")"
# cron surface WITH leaked session env -> REFUSED (foreign session must never pass)
env RECONCILE_SURFACE=cron HERMES_SESSION_CHAT_ID=test-chat \
  "$CC" "$S" reconcile cron "$INSTR" 1m > "$ROOT/aro-recon14b.out" 2>&1; RC=$?
assert "aro_recon_cron_leak_refused_rc" 2 "$RC" "$(cat "$ROOT/aro-recon14b.out")"
assert_contains "aro_recon_cron_leak_refused" "must NOT carry session env" "$(cat "$ROOT/aro-recon14b.out")"
# cron surface WITHOUT the stamp -> REFUSED
INSTR=$(instr_for reconcron2)
rm -f "$S/ownership_stamp.json"
env RECONCILE_SURFACE=cron \
  "$CC" "$S" reconcile cron "$INSTR" 1m > "$ROOT/aro-recon14c.out" 2>&1; RC=$?
assert "aro_recon_cron_nostamp_refused_rc" 2 "$RC" "$(cat "$ROOT/aro-recon14c.out")"

# (15) detached surface: snapshot match ok; no env, no snapshot -> exit 2 fail-closed
recon_reset
INSTR=$(instr_for recondet)
new_fixture "" ""
seed_state_lifecycle executing
pin_install_test_mode
printf '{"chat_id": "test-chat", "session_id": "local-abc"}' > "$S/invoker_identity.json"
LOG="$ROOT/aro-recon15"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  env RECONCILE_SURFACE=detached \
  "$CC" "$S" reconcile detached "$INSTR" 1m > "$ROOT/aro-recon15.out" 2>&1; RC=$?
assert "aro_recon_detached_snapshot_ok_rc" 0 "$RC" "$(cat "$ROOT/aro-recon15.out")"
rm -f "$S/invoker_identity.json"   # negative case: NO env, NO snapshot -> fail-closed
env RECONCILE_SURFACE=detached \
  "$CC" "$S" reconcile detached "$INSTR" 1m > "$ROOT/aro-recon15b.out" 2>&1; RC=$?
assert "aro_recon_detached_nosnapshot_rc" 2 "$RC" "$(cat "$ROOT/aro-recon15b.out")"
assert_contains "aro_recon_detached_nosnapshot_line" "no invoker_identity.json snapshot" "$(cat "$ROOT/aro-recon15b.out")"

# (16) duplicate-re-arm race: two concurrent reconciles on an absent row -> exactly one restore.
# The single-flight lock serializes: one invocation performs the send+restore; the OTHER gets the
# lock-held refusal (exit 2, FATAL lock line) OR, if it acquired after the first released, the
# no-op ALREADY class. EITHER WAY: exactly ONE send, exactly one active row.
recon_reset   # A9 M (ocr r6): M1 invariant — every matrix cell resets
INSTR=$(instr_for reconrace)
new_fixture "" ""
seed_state_lifecycle executing
LOG="$ROOT/aro-recon16"; rm -f "$LOG"
WP="Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
WESC="${WP//\'/\'\'}"
FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" FK_WIRE_STATUS=active \
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon16a.out" 2>&1 &
P1=$!
FK_NODE_LOG="$LOG" FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" FK_WIRE_STATUS=active \
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon16b.out" 2>&1 &
P2=$!
wait "$P1" 2>/dev/null; RC1=$?; wait "$P2" 2>/dev/null; RC2=$?
SENDS=$(grep -c 'Run the ACD watch-shift' "$LOG" 2>/dev/null); SENDS=${SENDS:-0}
RACE_OK=0
{ [ "$RC1" = 0 ] && [ "$RC2" = 0 ]; } || { [ "$RC1$RC2" = "02" ] || [ "$RC1$RC2" = "20" ]; } && RACE_OK=1
assert "aro_recon_race_one_won" 1 "$RACE_OK" "rc1=$RC1 rc2=$RC2 — one restore + one no-op/lock-refusal"
# the single-flight lock serializes them: exactly ONE send landed, row ACTIVE, no double arm
assert "aro_recon_race_exactly_one_send" "1" "$SENDS"
assert "aro_recon_race_row_active" "active" "$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='loop:local-abc';")"

# (17) hash-pin: pin then reconcile — pin written, reconcile verifies; tamper -> exit 2
recon_reset
INSTR=$(instr_for reconpin)
new_fixture "" ""
seed_state_lifecycle executing
run_cc "$S" hash-pin > "$ROOT/aro-recon17.out" 2>&1; RC=$?
assert "aro_hashpin_rc" 0 "$RC" "$(cat "$ROOT/aro-recon17.out")"
[ -f "$S/runtime_shas.json" ] && assert "aro_hashpin_file" 0 0 || assert "aro_hashpin_file" 0 1
PIN=$(python3 -c 'import json;print(json.load(open("'"$S"'/runtime_shas.json"))["campaign_controller.sh"])')
assert "aro_hashpin_value_len" 64 "${#PIN}"
# reconcile WITH a matching pin record: the running script IS the pinned file (same bytes) —
# the fixture hashes the worktree copy; the runtime copy is the same file here, so it verifies.
LOG="$ROOT/aro-recon17"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon17b.out" 2>&1; RC=$?
assert "aro_recon_pin_verified_rc" 0 "$RC" "$(cat "$ROOT/aro-recon17b.out")"
# tamper: rewrite the pin with garbage -> reconcile refuses exit 2 (loud)
python3 - "$S/runtime_shas.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d["campaign_controller.sh"] = "0" * 64
json.dump(d, open(p, "w"))
PY
recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon17c.out" 2>&1; RC=$?
assert "aro_recon_pin_tamper_rc" 2 "$RC" "$(cat "$ROOT/aro-recon17c.out")"
assert_contains "aro_recon_pin_tamper_line" "!= pinned" "$(cat "$ROOT/aro-recon17c.out")"

# (18) send ledger: a controller send appends target+verdict; timeout path records it
recon_reset
INSTR=$(instr_for reconledg)
new_fixture "" ""
seed_state_lifecycle executing
LOG="$ROOT/aro-recon18"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon18.out" 2>&1; RC=$?
assert "aro_recon_ledger_rc" 0 "$RC" "$(cat "$ROOT/aro-recon18.out")"
LEDGER_LINES=$(wc -l < "$S/send_ledger.jsonl" 2>/dev/null | tr -d ' ')
assert "aro_recon_ledger_one_line" "1" "$LEDGER_LINES"
python3 - "$S/send_ledger.jsonl" <<'PY'
import json, sys, os
rec = json.loads(open(sys.argv[1]).read().splitlines()[-1])
os._exit(0 if rec.get("verdict") == "sent" and rec.get("target") == "test-chat" else 1)
PY
assert "aro_recon_ledger_verdict_fields" 0 $?

# (19) pause-origin marker: controller pause writes served/pause_origin.json with the origin
recon_reset
INSTR=$(instr_for reconpause)
new_fixture "" "$HB_ACTIVE_60"
seed_state_lifecycle executing
LOG="$ROOT/aro-recon19"; rm -f "$LOG"
OUTP=$(SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 FK_READ_TEXT='⏸ Loop paused: recon' FK_DB="$FXSTATE" FK_MUTATE_DB="heartbeat:local-abc|status|paused" recon_env "$CC" "$S" pause 2>&1); RC_P=$?
assert "aro_pause_origin_pause_rc" 0 "$RC_P" "$OUTP"
[ -f "$S/pause_origin.json" ] && assert "aro_pause_origin_file" 0 0 || assert "aro_pause_origin_file" 0 1 "controller pause must write the pause-origin marker"
PO=$(python3 -c 'import json;print(json.load(open("'"$S"'/pause_origin.json")).get("actor",""))' 2>/dev/null)
# H2 (ocr r1): the operator-facing `pause` subcommand records actor=manual — an auto-resume of a
# manual pause is the R6-1 operator-intent-loss class and must never happen.
assert "aro_pause_origin_actor" "manual" "$PO"

# (19b) r4 low: manual-actor pause origin + STATE executing -> reconcile HOLD (never
# auto-resumable). Regression class: inverting the actor check would treat a manual pause as
# auto-resumable — the exact R6-1/H2 intent-loss class. Also asserts the ledger stays ABSENT
# on a HOLD/REFUSE path (no stray append for a never-attempted send).
recon_reset
INSTR=$(instr_for reconholdman)
new_fixture "$(printf '%s' "$LOOP_PAUSED_60" | sed 's/INSTR_PLACEHOLDER/INSTRRECONHM/')" ""
seed_state_lifecycle executing
printf '{"loop_row": "loop:local-abc", "actor": "manual", "cause": "operator", "timestamp": 1.0, "lifecycle_at_pause": "executing"}\n' > "$S/pause_origin.json"
LOG="$ROOT/aro-recon19b"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon19b.out" 2>&1; RC=$?
assert "aro_recon_manual_hold_rc" 0 "$RC" "$(cat "$ROOT/aro-recon19b.out")"
assert_contains "aro_recon_manual_hold_line" "HOLD: pause origin actor 'manual' — not auto-resumable" "$(cat "$ROOT/aro-recon19b.out")"
assert_contains "aro_recon_manual_hold_verdict" "VERDICT: held" "$(cat "$ROOT/aro-recon19b.out")"
assert "aro_recon_manual_hold_no_send" 1 "$(send_logged "$LOG")"
assert "aro_recon_manual_hold_ledger_absent" 1 "$([ -e "$S/send_ledger.jsonl" ] && echo 0 || echo 1)" "a HOLD must never append a ledger record"
assert "aro_recon_manual_hold_still_paused" "paused" "$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.status') FROM state_meta WHERE key='loop:local-abc';")"

# (20) test-mode reconcile (session surface) records the served cron marker — no live hermes call
# (r2 H-1 consequence: the fail-closed survey gate needs a CLEAN listing surface — the former
# loud-fatal fake now FAULTs the cron leg and skips the arm, so this fixture pins a clean,
# empty HOST-table fake; the marker assert below proves the arm path end to end).
recon_reset
INSTR=$(instr_for recontestcron)
new_fixture "" ""
seed_state_lifecycle executing
pin_install_test_mode
cat > "$BIN/list-hermes-testmode" <<'TM'
#!/bin/bash
case "$*" in
  *"cron list --json"*)
    echo "usage: hermes [-h] [--version] [-z PROMPT] [--provider PROVIDER] [-t TOOLSETS] [--resume SESSION] [--cli] [--dev]" >&2
    exit 2;;
  *"cron list"*)
    printf '|  Scheduled Jobs (profile: default)\n'
    exit 0;;
esac
echo "FATAL: unexpected hermes call: $*" >&2
exit 2
TM
chmod +x "$BIN/list-hermes-testmode"
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/list-hermes-testmode" >> "$S/campaign-chat.env"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env \
  env PATH="$BIN:$PATH" "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon20.out" 2>&1; RC=$?
assert "aro_recon_testcron_marker_rc" 0 "$RC" "$(cat "$ROOT/aro-recon20.out")"
[ -f "$S/.cron_1101_armed" ] && assert "aro_recon_testcron_marker" 0 0 || assert "aro_recon_testcron_marker" 0 1 "test-mode arm must leave the served marker"

# (21) ocr r2 M5 + ocr r3 M3: `pause --auto` records actor=auto (window/auto-stop seam) —
# gated by the served CAMPAIGN_AUTO_PAUSE_TOKEN feature flag (controller-internal): ungated CLI call
# REFUSES exit 3; with the pin the auto marker is written; plain `pause` stays manual (19).
recon_reset
INSTR=$(instr_for reconpauseauto)
new_fixture "" "$HB_ACTIVE_60"
seed_state_lifecycle executing
OUTGATED=$(SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" pause --auto 2>&1); RC_GATED=$?
assert "aro_pause_auto_ungated_refuse_rc" 3 "$RC_GATED" "$OUTGATED"
assert_contains "aro_pause_auto_ungated_refuse_line" "controller-internal" "$OUTGATED"
printf "CAMPAIGN_AUTO_PAUSE_TOKEN='%s'\n" "window-auto-stop-token" >> "$S/campaign-chat.env"
OUTP=$(SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 FK_READ_TEXT='⏸ Loop paused: recon' FK_DB="$FXSTATE" FK_MUTATE_DB="heartbeat:local-abc|status|paused" recon_env "$CC" "$S" pause --auto 2>&1); RC_P=$?
assert "aro_pause_auto_rc" 0 "$RC_P" "$OUTP"
PO2=$(python3 -c 'import json;print(json.load(open("'"$S"'/pause_origin.json")).get("actor",""))' 2>/dev/null)
assert "aro_pause_auto_actor" "auto" "$PO2"
PC2=$(python3 -c 'import json;print(json.load(open("'"$S"'/pause_origin.json")).get("cause",""))' 2>/dev/null)
assert "aro_pause_auto_cause" "window-auto-stop" "$PC2"

# (22) ocr r2 M5: the seeded-auto pause is now RESUMABLE in production — auto marker + STATE
# executing + non-budget reason -> resume restore completes (H2 regression: WANT was unbound).
recon_reset
INSTR=$(instr_for reconresume)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"paused\", \"mode\": \"interval\", \"interval_seconds\": 60.0, \"ticks_fired\": 3, \"max_ticks\": 0, \"paused_reason\": \"window-paused\"}'));"
printf '{"loop_row": "loop:local-abc", "actor": "auto", "cause": "window-auto-stop", "timestamp": 1.0, "lifecycle_at_pause": "executing"}\n' > "$S/pause_origin.json"
LOG="$ROOT/aro-recon22"; rm -f "$LOG"
OUTP=$(SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 FK_READ_TEXT='▶ Loop resumed: recon' FK_NODE_MUTATE=1 FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|status|active" recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" 1m 2>&1); RC=$?
assert "aro_recon_resume_restore_rc" 0 "$RC" "$OUTP"
assert_contains "aro_recon_resume_restore_line" "schedule pause (auto origin, STATE executing) — resume ONCE" "$OUTP"
assert_contains "aro_recon_resume_verdict" "VERDICT: restored" "$OUTP"

# (23) ocr r2 M4: NO budget wording, but ticks_fired >= max_ticks (both nonzero) -> budget class
# (numeric classify, wording-drift-proof), restore = set with max_ticks reset (M1 wholesale write).
recon_reset
INSTR=$(instr_for reconbudgetnum)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"paused\", \"mode\": \"interval\", \"interval_seconds\": 60.0, \"ticks_fired\": 12, \"max_ticks\": 12, \"paused_reason\": \"paused by window gate\"}'));"
printf '{"loop_row": "loop:local-abc", "actor": "auto", "cause": "auto-stop", "timestamp": 1.0, "lifecycle_at_pause": "executing"}\n' > "$S/pause_origin.json"
LOG="$ROOT/aro-recon23"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon23.out" 2>&1; RC=$?
assert "aro_recon_budget_numeric_rc" 0 "$RC" "$(cat "$ROOT/aro-recon23.out")"
assert_contains "aro_recon_budget_numeric_line" "budget-exhausted (ticks_fired >= max_ticks)" "$(cat "$ROOT/aro-recon23.out")"
MT=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.max_ticks') FROM state_meta WHERE key='loop:local-abc';")
assert "aro_recon_budget_numeric_reset" "0" "$MT"

# (24) r4 M2 contract (A8 stale-at-tip fix): an EXPLICIT interval arg is the REQUIRED interval —
# active row, matching prompt, drifted durable interval (1800 vs caller 1m) classifies
# wrong-instruction-or-interval -> replace ONCE, durable interval rewritten to the caller value.
# (The old no-op expectation predated M2 and contradicted the committed classification.)
recon_reset
INSTR=$(instr_for reconintact)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 1800.0, \"ticks_fired\": 0, \"max_ticks\": 0}'));"
WP2="Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
WP2ESC="${WP2//\'/\'\'}"   # ocr r3 low: quote-double like WESC
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WP2ESC')) WHERE key='loop:local-abc';"
LOG="$ROOT/aro-recon24"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon24.out" 2>&1; RC=$?
assert "aro_recon_required_interval_replace_rc" 0 "$RC" "$(cat "$ROOT/aro-recon24.out")"
assert_contains "aro_recon_required_interval_replace_line" "wrong-instruction-or-interval — replace ONCE" "$(cat "$ROOT/aro-recon24.out")"
assert "aro_recon_required_interval_replace_sent" 0 "$(send_logged "$LOG")"
I_NOW=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.interval_seconds') FROM state_meta WHERE key='loop:local-abc';")
assert "aro_recon_required_interval_updated" "60.0" "$I_NOW"

# (24b) r4 M2 no-op half: NO explicit interval arg -> classification is PROMPT-ONLY (the
# required interval falls back to the durable one) — a drifted durable interval must never
# reclassify by itself, and an automated tick without an interval arg never rewrites config.
recon_reset
INSTR=$(instr_for reconintact2)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 1800.0, \"ticks_fired\": 0, \"max_ticks\": 0}'));"
WP2B="Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
WP2BESC="${WP2B//\'/\'\'}"
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WP2BESC')) WHERE key='loop:local-abc';"
LOG="$ROOT/aro-recon24b"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" > "$ROOT/aro-recon24b.out" 2>&1; RC=$?
assert "aro_recon_durable_interval_noop_rc" 0 "$RC" "$(cat "$ROOT/aro-recon24b.out")"
assert_contains "aro_recon_durable_interval_noop" "no-op: own loop active and correct" "$(cat "$ROOT/aro-recon24b.out")"
assert "aro_recon_durable_interval_no_send" 1 "$(send_logged "$LOG")"

# (25) ocr r3 M2: below-minimum restore/replace interval -> REFUSE exit 3 BEFORE any send
# (an explicit `reconcile ... 10s` on a stale-prompt row must hit the same MIN_INTERVAL_SECS
# bound plain `set` enforces — gateway silently raises sub-minimum intervals, so no send).
recon_reset
INSTR=$(instr_for reconminint)
new_fixture "$(printf '%s' "$LOOP_ACTIVE_1800" | sed 's/INSTR_PLACEHOLDER/INSTRRECONMIN/')" ""
seed_state_lifecycle executing
LOG="$ROOT/aro-recon25"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" 10s > "$ROOT/aro-recon25.out" 2>&1; RC=$?
assert "aro_recon_min_interval_refuse_rc" 3 "$RC" "$(cat "$ROOT/aro-recon25.out")"
assert_contains "aro_recon_min_interval_refuse_line" "below loops.min_interval_seconds" "$(cat "$ROOT/aro-recon25.out")"
assert "aro_recon_min_interval_no_send" 1 "$(send_logged "$LOG")"

# (26) ocr r3 M5a: pre-send revalidation, concurrent-apply path — the fake gateway mutates the
# row to active at its FIRST baseline read (fake-orca FK_MUTATE_DB, no FK_NODE_MUTATE), so by
# the time the controller revalidates (paused -> active) the restore is already effective:
# send withheld, ledger 'skipped-concurrent', VERDICT: reconciled.
recon_reset   # A9 M (ocr r6): M1 invariant — every matrix cell resets
INSTR=$(instr_for reconconc)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"paused\", \"mode\": \"interval\", \"interval_seconds\": 60.0, \"ticks_fired\": 3, \"max_ticks\": 0, \"paused_reason\": \"window-paused\"}'));"
printf '{"loop_row": "loop:local-abc", "actor": "auto", "cause": "window-auto-stop", "timestamp": 1.0, "lifecycle_at_pause": "executing"}\n' > "$S/pause_origin.json"
LOG="$ROOT/aro-recon26"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" FK_READ_TEXT='▶ Loop resumed: recon' FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|status|active" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon26.out" 2>&1; RC=$?
assert "aro_recon_concurrent_withhold_rc" 0 "$RC" "$(cat "$ROOT/aro-recon26.out")"
assert_contains "aro_recon_concurrent_withhold_line" "send withheld" "$(cat "$ROOT/aro-recon26.out")"
assert_contains "aro_recon_concurrent_withhold_verdict" "VERDICT: reconciled" "$(cat "$ROOT/aro-recon26.out")"
python3 - "$S/send_ledger.jsonl" <<'PY'
import json, sys, os
try:
    rec = json.loads(open(sys.argv[1]).read().splitlines()[-1])
    os._exit(0 if rec.get("verdict") == "skipped-concurrent" else 1)
except Exception:
    os._exit(1)
PY
assert "aro_recon_concurrent_ledger" 0 $? "last ledger verdict must be skipped-concurrent"

# (27) ocr r3 M5a: stale-classification path — the row moves to CLEARED between classification
# and send (fake-orca mutates status|cleared at baseline): fail-closed FATAL exit 2, no send,
# ledger 'stale-classification'.
recon_reset
INSTR=$(instr_for reconcstale)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"paused\", \"mode\": \"interval\", \"interval_seconds\": 60.0, \"ticks_fired\": 3, \"max_ticks\": 0, \"paused_reason\": \"window-paused\"}'));"
printf '{"loop_row": "loop:local-abc", "actor": "auto", "cause": "window-auto-stop", "timestamp": 1.0, "lifecycle_at_pause": "executing"}\n' > "$S/pause_origin.json"
LOG="$ROOT/aro-recon27"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" FK_READ_TEXT='baseline tick' FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|status|cleared" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon27.out" 2>&1; RC=$?
assert "aro_recon_stale_refuse_rc" 2 "$RC" "$(cat "$ROOT/aro-recon27.out")"
assert_contains "aro_recon_stale_refuse_line" "loop row changed under reconcile" "$(cat "$ROOT/aro-recon27.out")"
assert "aro_recon_stale_no_send" 1 "$(send_logged "$LOG")"
python3 - "$S/send_ledger.jsonl" <<'PY'
import json, sys, os
try:
    rec = json.loads(open(sys.argv[1]).read().splitlines()[-1])
    os._exit(0 if rec.get("verdict") == "stale-classification" else 1)
except Exception:
    os._exit(1)
PY
assert "aro_recon_stale_ledger" 0 $? "last ledger verdict must be stale-classification"

# (28) ocr r3 M5a: send-failed ledger verdict — the node exits 1 with a VERDICT-less fault
# (FK_EXIT1_NOTOKEN), controller reports FATAL send failed, ledger patched to send-failed.
recon_reset
INSTR=$(instr_for reconsendfail)
new_fixture "$(printf '%s' "$LOOP_ACTIVE_1800" | sed 's/INSTR_PLACEHOLDER/INSTRRECONSF/')" ""
seed_state_lifecycle executing
LOG="$ROOT/aro-recon28"; rm -f "$LOG"
FK_EXIT1_NOTOKEN=1 FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon28.out" 2>&1; RC=$?
assert "aro_recon_send_failed_rc" 1 "$RC" "$(cat "$ROOT/aro-recon28.out")"
assert_contains "aro_recon_send_failed_line" "send failed (exit 1)" "$(cat "$ROOT/aro-recon28.out")"
python3 - "$S/send_ledger.jsonl" <<'PY'
import json, sys, os
try:
    rec = json.loads(open(sys.argv[1]).read().splitlines()[-1])
    os._exit(0 if rec.get("verdict") == "send-failed" else 1)
except Exception:
    os._exit(1)
PY
assert "aro_recon_send_failed_ledger" 0 $? "last ledger verdict must be send-failed"

# (29) ocr r3 M5b: INT trap terminates the controller with exit 130 (and the child cleanup runs).
# Drive a LONG confirm poll (stop with FK knobs that never confirm); the controller runs via
# exec so $! IS the controller pid; SIGINT it once the send has landed (LOG has the send line),
# while it sits in the never-confirming poll.
recon_reset   # A9 M (ocr r6): M1 invariant — every matrix cell resets
INSTR=$(instr_for reconint)
new_fixture "$(printf '%s' "$LOOP_ACTIVE_60" | sed 's/INSTR_PLACEHOLDER/INSTRRECONINT/')" ""
seed_state_lifecycle executing
LOG="$ROOT/aro-recon29"; rm -f "$LOG"
env FK_NODE_LOG="$LOG" FK_READ_TEXT='poll tick (no stop marker)' FK_DEL_LOOP_AFTER="" \
  SET_CONFIRM_POLL_N=30 SET_CONFIRM_POLL_SECS=1 PATH="$BIN:$PATH" \
  bash -c 'exec "$0" "$1" "$2" "$3" "$4" "$5" "$6"' "$CC" "$S" stop > "$ROOT/aro-recon29.out" 2>&1 &
INT_PID=$!
INT_T0=$SECONDS
until [ "$(grep -c '/loop stop' "$LOG" 2>/dev/null)" -ge 1 ] || [ $((SECONDS - INT_T0)) -ge 20 ]; do sleep 0.1; done
sleep 0.5   # let it enter the confirm poll (past the send)
kill -INT "$INT_PID" 2>/dev/null
wait "$INT_PID" 2>/dev/null; RC_INT=$?
assert "aro_recon_int_exit_130" 130 "$RC_INT" "INT must terminate the controller with 128+2"

# (30) A8 H1 (ocr r5): own_cron_jobs emits the $3 schedule token — a FIRED/expired 11:01
# one-shot (whole-ISO schedule in the past) classifies as ABSENT: the stale job is removed
# (removal verified) and the arm re-recorded in test mode. A FUTURE schedule (cell 31)
# classifies as present. Test mode alone never exercises the parse, so this cell pins a
# LISTING fake hermes through the SERVED channel (CAMPAIGN_HERMES_BIN in campaign-chat.env —
# an env-injected pin would be unset as ambient, r4 M4; last assignment wins at source time).
# H-3 (r2): the listing carries the CANONICAL own name — no CAMPAIGN_ID pin, so CANON_ID =
# served CAMPAIGN_CHAT_ID 'test-chat' and the own one-shot is `aro-test-chat-return-1101`
# (the old literal `aro-aro-return-1101` is now the M-3 LEGACY name, covered by (m3-legacy)).
recon_reset
INSTR=$(instr_for reconfiredcron)
new_fixture "" ""
seed_state_lifecycle executing
pin_install_test_mode
printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/list-hermes" >> "$S/campaign-chat.env"
PAST_WHEN=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=2)).isoformat())')
cat > "$BIN/list-hermes" <<LH
#!/bin/bash
FLAG="$ROOT/aro-recon30-removed"
case "\$*" in
  *"cron list"*)
    if [ -f "\$FLAG" ]; then
      printf '{"result": {"jobs": [{"id": "7e1aa4c9d502", "name": "someone-elses-job", "schedule": "0 9 * * *"}]}}\n'
    else
      printf '{"result": {"jobs": [{"id": "3fa09c44b7e1", "name": "aro-test-chat-return-1101", "schedule": "$PAST_WHEN"}, {"id": "7e1aa4c9d502", "name": "someone-elses-job", "schedule": "0 9 * * *"}]}}\n'
    fi
    exit 0;;
  *"cron remove 3fa09c44b7e1"*) : > "\$FLAG"; printf '{"result": "removed"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
LH
chmod +x "$BIN/list-hermes"
rm -f "$ROOT/aro-recon30-removed"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon30.out" 2>&1; RC=$?
assert "aro_recon_firedcron_rc" 0 "$RC" "$(cat "$ROOT/aro-recon30.out")"
assert_contains "aro_recon_firedcron_removed_line" "fired/expired 11:01 one-shot removed — re-arming" "$(cat "$ROOT/aro-recon30.out")"
assert_contains "aro_recon_firedcron_testmode_arm" "test mode: arm recorded in served marker only" "$(cat "$ROOT/aro-recon30.out")"
assert "aro_recon_firedcron_arm_marker" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 0 || echo 1)" "after the fired one-shot is removed, the test-mode arm must record the served marker"
assert_contains "aro_recon_firedcron_foreign_kept" "someone-elses-job" "$("$BIN/list-hermes" cron list --json)" "post-removal listing still carries the foreign job (F4: never removed)"

# (31) A8 H1 companion: a FUTURE 11:01 one-shot classifies as PRESENT — no removal, no re-arm,
# no test-mode marker (M8 re-arms only FIRED schedules; the armed operator return stands).
# H-3 (r2): canonical own name `aro-test-chat-return-1101` (chat-id fallback, no CAMPAIGN_ID pin).
recon_reset
INSTR=$(instr_for reconcronfut)
new_fixture "" ""
seed_state_lifecycle executing
pin_install_test_mode
printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/list-hermes-future" >> "$S/campaign-chat.env"
FUT_WHEN=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=3)).isoformat())')
cat > "$BIN/list-hermes-future" <<LH2
#!/bin/bash
case "\$*" in
  *"cron list"*)
    printf '{"result": {"jobs": [{"id": "2b71f0c5da84", "name": "aro-test-chat-return-1101", "schedule": "$FUT_WHEN"}]}}\n'
    exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
LH2
chmod +x "$BIN/list-hermes-future"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon31.out" 2>&1; RC=$?
assert "aro_recon_firedcron_future_rc" 0 "$RC" "$(cat "$ROOT/aro-recon31.out")"
assert_contains "aro_recon_firedcron_future_present_line" "11:01 return one-shot present" "$(cat "$ROOT/aro-recon31.out")"
assert "aro_recon_firedcron_future_no_rearm" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "a FUTURE one-shot must NOT be removed or re-armed"

# (21b) A8 H2 (ocr r5): pause --auto meeting an EXISTING MANUAL marker -> write_pause_origin
# returns 3 = the KEPT path: rc 0 (never the refused 3, never an errexit abort), the kept
# verdict line, the served marker UNTOUCHED (actor stays manual, F3).
recon_reset
INSTR=$(instr_for reconpausekept)
new_fixture "" "$HB_ACTIVE_60"
seed_state_lifecycle executing
printf "CAMPAIGN_AUTO_PAUSE_TOKEN='%s'\n" "window-auto-stop-token" >> "$S/campaign-chat.env"
printf '{"loop_row": "loop:local-abc", "actor": "manual", "cause": "operator", "timestamp": 1.0, "lifecycle_at_pause": "executing"}\n' > "$S/pause_origin.json"
OUTK=$(SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 FK_READ_TEXT='⏸ Loop paused: recon' FK_DB="$FXSTATE" FK_MUTATE_DB="heartbeat:local-abc|status|paused" recon_env "$CC" "$S" pause --auto 2>&1); RC_K=$?
assert "aro_pause_kept_rc" 0 "$RC_K" "$OUTK"
assert_contains "aro_pause_kept_line" "PAUSE-ORIGIN: kept" "$OUTK"
PA2=$(python3 -c 'import json;print(json.load(open("'"$S"'/pause_origin.json")).get("actor",""))' 2>/dev/null)
assert "aro_pause_kept_marker_untouched" "manual" "$PA2"

# (32) A9 H1 (ocr r6): DEFAULTED tick reconcile (no interval arg) — an active row whose
# durable interval differs from the contract default (1800 vs 30m) must classify NO-OP and
# never rewrite configuration. Regression for the dispatch-side 30m default that masqueraded
# as a REQUIRED interval (the explicit-arg replace class is cell 24's).
recon_reset
INSTR=$(instr_for recontickdefault)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 1800.0, \"ticks_fired\": 0, \"max_ticks\": 0}'));"
WPT="Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
WPTESC="${WPT//\'/\'\'}"
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WPTESC')) WHERE key='loop:local-abc';"
LOG="$ROOT/aro-recon32"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" > "$ROOT/aro-recon32.out" 2>&1; RC=$?
assert "aro_recon_tick_default_noop_rc" 0 "$RC" "$(cat "$ROOT/aro-recon32.out")"
assert_contains "aro_recon_tick_default_noop_line" "no-op: own loop active and correct" "$(cat "$ROOT/aro-recon32.out")"
assert "aro_recon_tick_default_no_send" 1 "$(send_logged "$LOG")"
ITICK=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.interval_seconds') FROM state_meta WHERE key='loop:local-abc';")
assert "aro_recon_tick_default_interval_kept" "1800.0" "$ITICK"

# (33) A9 H2 (ocr r6): cleared re-arm that ends NO-CONFIRMATION (burnt confirm budget) must
# RELEASE the exactly-once carrier (M7 contract: released on EVERY unconfirmed verdict) —
# the next reconcile re-arms instead of REFUSE-forever (permanent-disarm regression).
recon_reset
INSTR=$(instr_for reconclrnc)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"cleared\", \"mode\": \"interval\", \"interval_seconds\": 60.0}'));"
LOG="$ROOT/aro-recon33"; rm -f "$LOG"
# attempt 1: the send lands (node logs it) but NOTHING confirms — no FK wire write, so the
# durable row stays 'cleared' and check_loop_row never passes; carrier must be released.
FK_NODE_LOG="$LOG" SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon33a.out" 2>&1; RC=$?
assert "aro_recon_carrier_nc_rc" 1 "$RC" "$(cat "$ROOT/aro-recon33a.out")"
assert_contains "aro_recon_carrier_nc_verdict" "VERDICT: no-confirmation" "$(cat "$ROOT/aro-recon33a.out")"
assert "aro_recon_carrier_released_after_nc" "released" "$([ -e "$S/.cleared_rearm_used" ] && echo exists || echo released)" "no-confirmation must RELEASE .cleared_rearm_used (M7)"
python3 - "$S/send_ledger.jsonl" <<'PY'
import json, sys, os
try:
    rec = json.loads(open(sys.argv[1]).read().splitlines()[-1])
    os._exit(0 if rec.get("verdict") == "no-confirmation" else 1)
except Exception:
    os._exit(1)
PY
assert "aro_recon_carrier_nc_ledger" 0 $? "last ledger verdict must be no-confirmation"
# attempt 2: the fault clears — the SAME cleared event re-arms (self-healing, no REFUSE).
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon33b.out" 2>&1; RC=$?
assert "aro_recon_carrier_rearm_rc" 0 "$RC" "$(cat "$ROOT/aro-recon33b.out")"
assert_contains "aro_recon_carrier_rearm_verdict" "VERDICT: restored" "$(cat "$ROOT/aro-recon33b.out")"

# (34) t1-fix regression: the REAL ok:false error envelope (captured live from the pinned
# runtime, evidence runtimeid_pipefail_refusal_20261217.md). The CLI exits rc=1 AND the
# envelope still stamps _meta.runtimeId — the PARSED runtimeId IS the identity evidence and
# the CLI's exit code / ok flag must NOT veto it (the pipefail/`|| SHOW=""` bug class this
# round fixes). Cells:
#  (a)  rid == pin  -> reconcile PROCEEDS (gate PASSES on the parsed runtimeId);
#  (34) rid ABSENT  -> REFUSED exit 3 (fail-closed: absent = no evidence); the envelope's
#                      error fields go to STDERR as a NON-GATING diagnostic (stdout clean);
#  (34n) rid: null  -> REFUSED exit 3 (fail-closed: null = no evidence);
#  (34g) non-JSON   -> REFUSED exit 3 (fail-closed: unparsable = unconfirmed);
#  (34m) ok shape (rc=0), rid != pin -> REFUSED exit 3 (binding must still match the pin).
# The send path is exercised ONCE, in (a): reconcile confirm poll via the FK node stub's
# DEFAULT — the stub appends the baseline tail to the campaign chat (FK_MESSAGES default),
# which equals the row's EXACT prompt key, so check_loop_row pins the active/correct
# classification on the first poll (SET_CONFIRM_POLL_N=1).
recon_reset
INSTR=$(instr_for recokenv)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 1800.0, \"ticks_fired\": 0, \"max_ticks\": 0}'));"
# the no-op classification needs the row's prompt = the EXACT wire prompt for $INSTR (cell-32 pattern)
WPT="Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
WPTESC="${WPT//\'/\'\'}"
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WPTESC')) WHERE key='loop:local-abc';"
LOG="$ROOT/aro-recon34a"; rm -f "$LOG"
FK_SHOW_OKFALSE=1 FK_NODE_LOG="$LOG" SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  recon_env "$CC" "$S" reconcile session "$INSTR" > "$ROOT/aro-recon34a.out" 2>&1; RC=$?
assert "aro_show_okfalse_pinmatch_rc" 0 "$RC" "$(cat "$ROOT/aro-recon34a.out")"
assert_contains "aro_show_okfalse_pinmatch_noop" "no-op: own loop active and correct" "$(cat "$ROOT/aro-recon34a.out")"
assert "aro_show_okfalse_pinmatch_no_send" 1 "$(send_logged "$LOG")"
# t1-fix REPRO cell (34-red, pre-fix): rc=1 + valid JSON + _meta.runtimeId MISSING/empty -> REFUSED.
recon_reset
INSTR=$(instr_for recokenv2)
new_fixture "" ""
seed_state_lifecycle executing
FK_SHOW_NORIDENV=1 recon_env "$CC" "$S" reconcile session "$INSTR" > "$ROOT/aro-recon34.out" 2> "$ROOT/aro-recon34.err"; RC=$?
assert "aro_show_okfalse_norid_rc" 3 "$RC" "$(cat "$ROOT/aro-recon34.out")"
assert_contains "aro_show_okfalse_unreadable" "UNREADABLE" "$(cat "$ROOT/aro-recon34.out")"
assert "aro_show_okfalse_not_vacuous" 0 "$(grep -c 'runtimeId () !=' "$ROOT/aro-recon34.out")" "the vacuous empty-runtimeId verdict must never reappear (count 0 = absent)"
# t1-fix r3 MED: the documented DIAG behavior is TESTED — the ok:false envelope's own error
# (agent_provider_id + hint) is surfaced on STDERR as a non-gating line; stdout stays clean
# (command-substitution channel).
assert_contains "aro_show_okfalse_diag_stderr" "DIAG (non-gating) envelope error: agent_provider_id" "$(cat "$ROOT/aro-recon34.err")"
assert "aro_show_okfalse_diag_not_on_stdout" 0 "$(grep -c 'DIAG (non-gating)' "$ROOT/aro-recon34.out")" "DIAG must stay off stdout"
# t1-fix cell (34n): rc=1 + JSON + runtimeId NULL -> REFUSED (fail-closed).
recon_reset
INSTR=$(instr_for recoknnul)
new_fixture "" ""
seed_state_lifecycle executing
FK_SHOW_NULLRID=1 recon_env "$CC" "$S" reconcile session "$INSTR" > "$ROOT/aro-recon34n.out" 2>&1; RC=$?
assert "aro_show_nullrid_rc" 3 "$RC" "$(cat "$ROOT/aro-recon34n.out")"
assert_contains "aro_show_nullrid_unreadable" "UNREADABLE" "$(cat "$ROOT/aro-recon34n.out")"
# t1-fix cell (34g): rc=1 + NON-JSON stdout -> REFUSED (fail-closed).
recon_reset
INSTR=$(instr_for recokngarb)
new_fixture "" ""
seed_state_lifecycle executing
FK_SHOW_GARBAGE=1 recon_env "$CC" "$S" reconcile session "$INSTR" > "$ROOT/aro-recon34g.out" 2>&1; RC=$?
assert "aro_show_garbage_rc" 3 "$RC" "$(cat "$ROOT/aro-recon34g.out")"
assert_contains "aro_show_garbage_unreadable" "UNREADABLE" "$(cat "$ROOT/aro-recon34g.out")"
# t1-fix cell (34m): rc=0 + ok shape + runtimeId != pin -> REFUSED (unchanged binding).
recon_reset
INSTR=$(instr_for recoknmis)
new_fixture "" ""
seed_state_lifecycle executing
FK_SHOW_RUNTIME=other-rid recon_env "$CC" "$S" reconcile session "$INSTR" > "$ROOT/aro-recon34m.out" 2>&1; RC=$?
assert "aro_show_rid_mismatch_rc" 3 "$RC" "$(cat "$ROOT/aro-recon34m.out")"
assert_contains "aro_show_rid_mismatch_names_both" "runtimeId (other-rid) != pinned rid-test" "$(cat "$ROOT/aro-recon34m.out")"

# (35) A9b: the REAL space-separated schedule rendering ('YYYY-MM-DD HH:MM:SS+01:00' — a space
# INSIDE the token) classified by BOTH own_cron_jobs consumers.
# (b) divergence proof, built from the MEASURED former behavior (evidence: runtimeid-invest
# sibling note a9b_spaceform.md): awk '{print $3}' truncates to the BARE DATE; fromisoformat
# then yields an OFFSET-NAIVE datetime whose comparison against the aware now() raises
# TypeError — swallowed by the except — so BOTH future AND past space-separated renderings
# collapsed to "future". The former bug therefore killed M8 fired-detection for the space
# form (a FIRED one-shot is never removed/re-armed; cron_arm_confirm confirms an expired job
# as present forever), it did NOT mis-delete a future job (the naive<=aware compare can
# never succeed either way). The full-token parse (id+name stripped; ' ' -> 'T' fold) keeps
# a timezone-aware datetime and classifies correctly in BOTH directions.
FUT_SPACE=$(python3 -c 'import datetime; print((datetime.datetime.now() + datetime.timedelta(days=3)).strftime("%Y-%m-%d %H:%M:%S+01:00"))')
PAST_SPACE=$(python3 -c 'import datetime; print((datetime.datetime.now() - datetime.timedelta(hours=2)).strftime("%Y-%m-%d %H:%M:%S+01:00"))')
classify() {  # classify <awk-program> <schedule-token> — replay one consumer parser variant
  printf '%s\n' "j3 aro-aro-return-1101 $2" | awk "$1" | python3 -c '
import sys, datetime
raw = sys.stdin.read().strip()
try: sched = raw if "T" in raw else raw.replace(" ", "T")
except Exception: sched = ""
try:
    dt = datetime.datetime.fromisoformat(sched)
    print("past" if dt <= datetime.datetime.now(dt.tzinfo or datetime.timezone.utc) else "future")
except Exception:
    print("future")'
}
OLD_PROG='{print $3}'
NEW_PROG='{ $1=""; $2=""; sub(/^ */, ""); print }'
assert "aro_spaceform_old_truncation_future_blind" "future" "$(classify "$OLD_PROG" "$PAST_SPACE")" "documented BEFORE: the former truncation classifies a FIRED (2h past) space-separated schedule as future — M8 fired-detection dead for the space form (never removed, never re-armed)"
assert "aro_spaceform_new_fulltoken_past" "past" "$(classify "$NEW_PROG" "$PAST_SPACE")" "documented AFTER: the full token reaches the replace-space-T parser -> past -> fired/expired detected (M8 alive)"
assert "aro_spaceform_new_fulltoken_future" "future" "$(classify "$NEW_PROG" "$FUT_SPACE")" "documented AFTER: a FUTURE space-separated token classifies future (never removed/re-armed)"

# (35a) cron_arm_confirm consumer: LIVE arm path (no INSTALL_TEST_MODE) — the fake starts with
# NO own 11:01 job; the arm fires `cron create`, the CONFIRM listing then carries the job with
# a FUTURE space-separated schedule; cron_arm_confirm must classify it PRESENT (rc 0) and the
# verdict must be "ARMED + installation confirmed". Under the former truncation the same
# confirm listing classifies fired/expired (return 3) and prints "arm FAILED/UNCONFIRMED".
recon_reset
INSTR=$(instr_for recospacearm)
new_fixture "" ""
seed_state_lifecycle executing
printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/list-hermes-space" >> "$S/campaign-chat.env"
cat > "$BIN/list-hermes-space" <<LS
#!/bin/bash
ARMED="$ROOT/aro-recon35-armed"
CALLS="$ROOT/aro-recon35-calls"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list"*)
    if [ -f "\$ARMED" ]; then
      printf '{"result": {"jobs": [{"id": "4c8e2f61b097", "name": "aro-test-chat-return-1101", "schedule": "$FUT_SPACE"}, {"id": "7e1aa4c9d502", "name": "someone-elses-job", "schedule": "0 9 * * *"}]}}\n'
    else
      printf '{"result": {"jobs": [{"id": "7e1aa4c9d502", "name": "someone-elses-job", "schedule": "0 9 * * *"}]}}\n'
    fi
    exit 0;;
  *"cron create"*) : > "\$ARMED"; printf '{"result": "created"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
LS
chmod +x "$BIN/list-hermes-space"
rm -f "$ROOT/aro-recon35-armed" "$ROOT/aro-recon35-calls"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon35.out" 2>&1; RC=$?
assert "aro_spaceform_arm_rc" 0 "$RC" "$(cat "$ROOT/aro-recon35.out")"
assert_contains "aro_spaceform_arm_confirmed_line" "11:01 return one-shot ARMED + installation confirmed" "$(cat "$ROOT/aro-recon35.out")"
assert "aro_spaceform_arm_created_once" 1 "$(grep -c 'cron create' "$ROOT/aro-recon35-calls")" "the arm must fire exactly one cron create"
assert "aro_spaceform_arm_no_remove" 0 "$(grep -c 'cron remove' "$ROOT/aro-recon35-calls")" "a FUTURE space-separated schedule must never trigger a removal"

# (35b) reconcile_cron_state consumer: the listing ALREADY carries the 11:01 one-shot with a
# FUTURE space-separated schedule -> classified PRESENT ("11:01 return one-shot present"),
# no removal, no re-arm, no marker. Under the former truncation (bare date -> past) this
# cell would show "fired/expired 11:01 one-shot removed — re-arming" + a cron create call.
recon_reset
INSTR=$(instr_for recospacepres)
new_fixture "" ""
seed_state_lifecycle executing
printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/list-hermes-space2" >> "$S/campaign-chat.env"
cat > "$BIN/list-hermes-space2" <<LS2
#!/bin/bash
CALLS="$ROOT/aro-recon35b-calls"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list"*)
    printf '{"result": {"jobs": [{"id": "5d9c3a72e148", "name": "aro-test-chat-return-1101", "schedule": "$FUT_SPACE"}, {"id": "7e1aa4c9d502", "name": "someone-elses-job", "schedule": "0 9 * * *"}]}}\n'
    exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
LS2
chmod +x "$BIN/list-hermes-space2"
rm -f "$ROOT/aro-recon35b-calls"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/aro-recon35b.out" 2>&1; RC=$?
assert "aro_spaceform_present_rc" 0 "$RC" "$(cat "$ROOT/aro-recon35b.out")"
assert_contains "aro_spaceform_present_line" "11:01 return one-shot present" "$(cat "$ROOT/aro-recon35b.out")"
assert "aro_spaceform_present_no_create" 0 "$(grep -c 'cron create' "$ROOT/aro-recon35b-calls")" "a PRESENT future one-shot must not re-arm"
assert "aro_spaceform_present_no_remove" 0 "$(grep -c 'cron remove' "$ROOT/aro-recon35b-calls")" "a PRESENT future one-shot must not be removed"
assert "aro_spaceform_present_no_marker" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "the armed operator return stands — no re-arm marker"

# ============================== f123 F2: once-display cron parsing (shared cron_when_class) ==============================
# Contract (aro_brief_f123 F2): ONE shared normalization/parse classifier used by BOTH
# consumers (cron_arm_confirm + the reconcile_cron_state fired/expired cleanup), accepting
# every real host `cron list` display form; cron-expression/recurring schedules are NEVER
# date-classified; unparseable stays fail-safe "future" + the loud diagnostic line; and the
# ACCELERATED CHAIN PROOF (fake clock injected via ARO_NOW_EPOCH) runs TWO full
# fire->cleanup->next-workday-arm cycles consecutively (Sat/Sun crossing) with no real
# waiting. The classifier-level legs replay cron_when_class DIRECTLY (source the controller,
# call the function); the consumer-level legs drive full reconciles through hermes fakes.
F2_CC="$CC"
f2_classify() {  # f2_classify <now-epoch> <schedule-token> -> past|future|recurring|expr (stdout); stderr -> global F2_ERR
  # extract ONLY the classifier function from the controller source (the controller's
  # top-level code must NOT execute on source) and call it in a clean subshell with
  # NOW_EPOCH = the fake-clock instant. Channels stay SEPARATE: the class is stdout,
  # the loud diagnostic rides F2_ERR (f2_unparseable_loud_line asserts it).
  local nowep="$1" tok="$2"
  sed -n '/^cron_when_class() {/,/^}/p' "$F2_CC" > "$ROOT/f2-cwc.sh"
  [ -s "$ROOT/f2-cwc.sh" ] || { echo "CLASSIFIER-EXTRACT-FAILED"; return 0; }
  F2_ERR=""
  bash -c 'NOW_EPOCH="$1"; source "$3"; cron_when_class "$2"' _ "$nowep" "$tok" "$ROOT/f2-cwc.sh" 2> "$ROOT/f2-err"
  F2_ERR="$(cat "$ROOT/f2-err" 2>/dev/null)"
}

# (f2-1) classifier-level legs: EVERY real host display form, fixed fake-clock nows.
# Epochs (Europe/Warsaw): Mon 2026-12-21 12:00+01:00 = 1797850800 (fake now); a FIRED
# Fri 2026-12-18 11:01+01:00 one-shot = 1797588060; future Tue 2026-12-22 11:01+01:00 =
# 1797933660; DST (July, +02:00): Sun 2026-07-19 11:01+02:00 = 1784451660 is PAST for a
# Mon 2026-07-20 12:00+02:00 now = 1784541600. Europe/Warsaw zoneinfo must resolve the NAIVE
# forms against THESE dates (a +01:00-year error would misclassify every July leg).
F2_NOW_MON=1797850800
F2_FRI_FIRE=1797588060
F2_TUE_FUT=1797933660
F2_JUL_SUN=1784451660
F2_JUL_MON=1784541600
assert "f2_display_form_past" "past" "$(f2_classify "$F2_NOW_MON" "once at 2026-12-18 11:01")" "host display form 'once at YYYY-MM-DD HH:MM' (the LIVE defect form) classifies a fired one-shot PAST -> fired-cleanup alive again"
assert "f2_display_form_future" "future" "$(f2_classify "$F2_NOW_MON" "once at 2026-12-22 11:01")" "a future display-form one-shot stays future (never deleted)"
assert "f2_naive_hhmm_past" "past" "$(f2_classify "$F2_NOW_MON" "2026-12-18 11:01")" "naive 'YYYY-MM-DD HH:MM' (TypeError->future before) parses, Europe/Warsaw semantics, past"
assert "f2_naive_hhmmss_future" "future" "$(f2_classify "$F2_NOW_MON" "2026-12-22 11:01:00")" "naive with seconds parses"
assert "f2_bare_iso_offset_past" "past" "$(f2_classify "$F2_NOW_MON" "2026-12-18T11:01:00+01:00")" "bare ISO with offset (the a9b form) unchanged"
assert "f2_bare_iso_nooffset_past" "past" "$(f2_classify "$F2_NOW_MON" "2026-12-18T11:01:00")" "bare ISO without offset reads Europe/Warsaw (host pinned zone), not the process zone"
assert "f2_dst_summer_naive_past" "past" "$(f2_classify "$F2_JUL_MON" "2026-07-19 11:01")" "a naive July stamp resolves +02:00 (DST-correct, not +01:00): Sun 11:01 CEST < Mon 12:00 CEST"
# OCR r7: the vacuous-pass repair. The CLASS alone cannot discriminate the branch (the old
# fail-closed future fell out of the ValueError, not an offset-aware parse), so the leg
# immediately path-pins: a space form WITH trailing explicit offset must take the PARSE
# branch — i.e. NO 'CRON: unparseable schedule form' diagnostic on this leg's stderr
# (f2-err still holds THIS leg's stderr: no classify call has run in between).
assert "f2_dst_summer_offset_future" "future" "$(f2_classify "$F2_JUL_SUN" "2026-07-20 11:01+02:00")" "space form + trailing explicit offset is OFFSET-AWARE exact through DST (Sun 11:01+02:00 < Mon 12:00+02:00), not fail-closed"
assert "f2_dst_summer_offset_no_failclosed" "0" "$(grep -c 'CRON: unparseable schedule form' "$ROOT/f2-err" 2>/dev/null)" "the offset space form took the parse branch — the fail-closed branch would have emitted the loud diagnostic here"
# OCR r7: a genuinely unparseable token must STILL fail closed to future WITH the loud line —
# offset-SHAPED garbage proves the new offset branch never loosened the fail-closed edge.
assert "f2_offset_garbage_failclosed" "future" "$(f2_classify "$F2_JUL_MON" "2026-07-20 11:01+ZZ:zz")" "offset-shaped garbage still fails CLOSED to future (never delete on parse failure)"
assert_contains "f2_offset_garbage_loud_line" "CRON: unparseable schedule form" "$(cat "$ROOT/f2-err" 2>/dev/null)" "the offset-branch failure is LOUD on stderr, never silent"
assert "f2_cron_expression_expr" "expr" "$(f2_classify "$F2_NOW_MON" "30 11 21 12 *")" "a 5-field cron expression is NEVER date-classified (never fired-cleanup'd as a date)"
assert "f2_cron_expression_canonical_star" "expr" "$(f2_classify "$F2_NOW_MON" "0 5 * * *")" "canonical star expression ('0 5 * * *') is expression-class — never date-classified, never cleaned via a fail-closed accident"
assert "f2_interval_recurring" "recurring" "$(f2_classify "$F2_NOW_MON" "30m")" "a bare duration is a RECURRING interval (host contract), never a date"
assert "f2_every_recurring" "recurring" "$(f2_classify "$F2_NOW_MON" "every 360m")" "'every …' display form is recurring"
assert "f2_in_once_form" "recurring" "$(f2_classify "$F2_NOW_MON" "in 30m")" "'in 30m' (one-shot-by-duration) is not a wall-clock date; treated recurring (never date-cleaned)"
assert "f2_unparseable_future" "future" "$(f2_classify "$F2_NOW_MON" "gibberish ??")" "fail-closed: unparseable == future (never delete on parse failure)"
# f2_classify runs in a $( ) subshell — its F2_ERR assignment dies there; the err FILE survives.
assert_contains "f2_unparseable_loud_line" "CRON: unparseable schedule form" "$(cat "$ROOT/f2-err" 2>/dev/null)" "the failure is LOUD on stderr, never silent"

# (f2-2) ACCELERATED CHAIN PROOF — TWO consecutive full fire->cleanup->next-workday-arm
# cycles across a weekend, driven by ARO_NOW_EPOCH (fake clock), a canned `hermes` stub
# listing, INSTALL_TEST_MODE pinning (no live cron), a restore-row fixture (the reconcile
# also restores the loop — the chain proof runs the WHOLE reconcile, cron leg included).
# Cycle 1: now = Fri 18.12 11:05 -> the FIRED Fri job ("once at 2026-12-18 11:01") is
#   removed and the next applicable workday armed = MONDAY 21.12 (weekend skipped);
#   fixture advance: now = Mon 21.12 11:05 -> cycle 2: the fired Mon job is removed and
#   TUESDAY 22.12 armed. Duplicates impossible: the stub's name-keyed listing is
#   replaced by the arm (armed-flag form, c7 pattern); foreign jobs untouched throughout.
f2_chain_cell() {  # f2_chain_cell <tag> <now-epoch> <fired-display> <armed-flag> -> runs one reconcile
  # NO canon_canon_env here: that helper is defined LATER in this file (canon section), and
  # bash resolves functions at EXECUTION time — the chain proof runs before it exists. The
  # no-pin canonical id falls back to the served CAMPAIGN_CHAT_ID ('test-chat') that
  # new_fixture already wrote; nothing to append (the helper's call was append-only anyway).
  local tag="$1" nowep="$2" fired="$3" armed="$4"
  recon_reset
  local instr; instr="$(instr_for "f2chain-$tag")"
  new_fixture "" ""
  seed_state_lifecycle executing
  # NO INSTALL_TEST_MODE pin: the chain proof asserts the LIVE arm path (cron create + the
  # arm-date verdict computed on the fake clock) — the test-mode marker path never prints
  # "ARMED + installation confirmed for <date>".
  printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
  printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
  cat > "$BIN/hermes-f2chain-$tag" <<CH
#!/bin/bash
CALLS="$ROOT/f2chain-calls-$tag"
ARMED="$armed"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list"*)   # ANY cron list invocation (json probe included) gets the JSON payload — the controller's feature-detect arms json mode, same surface shape as the canon fakes
    if [ -f "\$ARMED" ]; then
      printf '{"result": {"jobs": [{"id": "aaaaaaaaaaaa", "name": "aro-test-chat-return-1101", "schedule": "once at 2027-01-04 11:30"}, {"id": "cccccccccccc", "name": "someone-elses-job", "schedule": "30 11 21 12 *"}]}}\n'
    else
      printf '{"result": {"jobs": [{"id": "bbbbbbbbbbbb", "name": "aro-test-chat-return-1101", "schedule": "$fired"}, {"id": "cccccccccccc", "name": "someone-elses-job", "schedule": "30 11 21 12 *"}]}}\n'
    fi
    exit 0;;
  *"cron create"*) : > "\$ARMED"; printf '{"result": "created"}\n'; exit 0;;   # LIVE arm leg: the create flips the listing to the armed (future display) form — cron_arm_confirm then classifies PRESENT (the f2-3 parity proof)
  *"cron remove"*) printf '{"result": "removed"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
CH
  chmod +x "$BIN/hermes-f2chain-$tag"
  printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-f2chain-$tag" >> "$S/campaign-chat.env"
  rm -f "$ROOT/f2chain-calls-$tag" "$armed"
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
    FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
    SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
    recon_env env ARO_NOW_EPOCH="$nowep" "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/f2chain-$tag.out" 2>&1
  RC=$?
}
# CYCLE 1: Fri fire, cleanup + Monday arm (fake now = Fri 2026-12-18 11:05:00+01:00 = 1797588300)
f2_chain_cell cyc1 1797588300 "once at 2026-12-18 11:01" "$ROOT/f2chain-armed-cyc1"
assert "f2_chain_cyc1_rc" 0 "$RC" "$(cat "$ROOT/f2chain-cyc1.out")"
assert_contains "f2_chain_cyc1_removed" "fired/expired 11:01 one-shot removed" "$(cat "$ROOT/f2chain-cyc1.out")" "CYCLE 1: the Fri-fired display-form one-shot is classed PAST (shared classifier, fake clock) and removed"
assert_contains "f2_chain_cyc1_armed_monday" "ARMED + installation confirmed for 2026-12-21T11:01:00+01:00" "$(cat "$ROOT/f2chain-cyc1.out")" "CYCLE 1: next applicable workday = MONDAY (the weekend Sat+Sun is skipped) — computed on the SAME fake clock"
assert "f2_chain_cyc1_foreign_untouched" "0" "$(grep -c 'cron remove cccccccccccc' "$ROOT/f2chain-calls-cyc1" 2>/dev/null)" "CYCLE 1: the foreign cron-expression job is never touched"
assert "f2_chain_cyc1_create_once" "1" "$(grep -c 'cron create' "$ROOT/f2chain-calls-cyc1" 2>/dev/null)" "CYCLE 1: exactly one live cron create (the re-arm)"
# CYCLE 2: the armed Monday job FIRED (display form); fake now = Mon 2026-12-21 11:05:00+01:00
# = 1797847500. The stub's listing flips to the fired-Monday form (armed flag absent, new
# fired display); cleanup arms the NEXT workday = Tuesday. Assert the chain STATE after each cycle.
f2_chain_cell cyc2 1797847500 "once at 2026-12-21 11:01" "$ROOT/f2chain-armed-cyc2"
assert "f2_chain_cyc2_rc" 0 "$RC" "$(cat "$ROOT/f2chain-cyc2.out")"
assert_contains "f2_chain_cyc2_removed" "fired/expired 11:01 one-shot removed" "$(cat "$ROOT/f2chain-cyc2.out")" "CYCLE 2: the Monday-fired one-shot (the job cycle 1 armed, now display-form fired) is cleaned — the chain advances"
assert_contains "f2_chain_cyc2_armed_tuesday" "ARMED + installation confirmed for 2026-12-22T11:01:00+01:00" "$(cat "$ROOT/f2chain-cyc2.out")" "CYCLE 2: next applicable workday = TUESDAY — two consecutive fire->cleanup->arm cycles completed with no real waiting"
assert "f2_chain_cyc2_foreign_untouched" "0" "$(grep -c 'cron remove cccccccccccc' "$ROOT/f2chain-calls-cyc2" 2>/dev/null)" "CYCLE 2: foreign jobs still untouched"
assert "f2_chain_no_duplicate_names" "1" "$(grep -c 'cron remove bbbbbbbbbbbb' "$ROOT/f2chain-calls-cyc2" 2>/dev/null)" "CYCLE 2: exactly one removal of the fired job (no duplicate one-shots on re-arm)"

# (f2-3) consumer parity: cron_arm_confirm returns PRESENT (rc 0) for the display form while
# the schedule is future — proven end-to-end by cyc1's confirm (the armed flag flips the
# listing to a display-form FUTURE one-shot which cron_arm_confirm must accept as present,
# or the verdict would be "arm FAILED/UNCONFIRMED"). Explicit guard: the cyc1 verdict line
# above IS that assert (installation confirmed).

# ============================== f123 F1: watcher re-arm (controller-side) ==============================
# Contract (aro_brief_f123 F1): the reconcile WATCHER leg ARMS a dead/absent watcher through
# the served arm_watcher_wrapper.sh (the START-time arm form: resolver -> watcher.env ->
# exec bounded_watcher.sh); refuses a live mismatched pid without killing (F4); ESTOP and
# operator pause refuse the arm; concurrent reconciles arm exactly once (single-flight lock);
# pid/stamp written + re-verified with the SAME age-match logic; healthy verdict unchanged.
# Fixture watcher-wrapper: a FAKE wrapper that honors the real contract surface the
# controller consumes — writes watcher.pid + watcher.started (epoch) and lingers; the fake
# bounded_watcher.sh is a bounded sleeper (SLICE_BUDGET knob), never a real Orca call.
F1_WRAP=""
f1_wrap_install() {  # f1_wrap_install <served> [delay-secs]
  local sdir="$1" delay="${2:-0}"
  cat > "$sdir/arm_watcher_wrapper.sh" <<WRAP
#!/bin/bash
# f123 F1 fixture: the START-time arm form minimized to its controller-consumed surface.
# REPAIR-4: a full valid duty triplet line (the controller's arm-leg completeness gate
# parses it; a '-'/empty field would be refused as an incomplete wrapper).
WATCHER_WATCHED="$ROOT/f1-duty-tree|$ROOT/f1-duty.jsonl|f1-duty-term"
echo \$\$ > "$sdir/watcher.pid"
printf '%s' "\$(date +%s)" > "$sdir/watcher.started"
echo "\$\$" >> "$ROOT/f1-armed-pids"
sleep ${delay:-0} &
sleep 3600
WRAP
  chmod +x "$sdir/arm_watcher_wrapper.sh"
}
f1_fixture() {  # f1_fixture — fresh fixture + STATE pin + hash-pin (reconcile's drift gate)
  recon_reset
  INSTR=$(instr_for f1)
  new_fixture "" ""
  seed_state_lifecycle executing
}
f1_run() {  # f1_run <extra-env...> — one reconcile (row absent -> restore send is NOT needed: keep the seeded row active-correct via stub, set SET_CONFIRM_POLL_N=1)
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
    FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
    FK_SHOW_RUNTIME="${FK_SHOW_RUNTIME:-}" \
    SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
    recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/f1-out" 2>&1
  RC=$?
}
f1_wp() {  # recompute the exact wire prompt for the CURRENT $INSTR (f1_fixture regenerates the instruction file per leg — the seed must always match the wire key)
  WP="Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
  WESC="${WP//\'/\'\'}"
}

# (i) dead-pidfile -> armed once, pid/stamp written, second reconcile sees ok (no second arm)
f1_fixture
f1_wp
f1_wrap_install "$S"
printf '999999\n' > "$S/watcher.pid"       # stale record: pid is dead (999999 unassigned in fixtures)
printf '1766058060\n' > "$S/watcher.started"
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 60.0, \"ticks_fired\": 0, \"max_ticks\": 0}'));"
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WESC')) WHERE key = 'loop:local-abc';"
rm -f "$ROOT/f1-armed-pids"
f1_run
assert "f1_deadpid_armed_rc" 0 "$RC" "$(cat "$ROOT/f1-out")"
assert_contains "f1_deadpid_armed_line" "WATCHER: armed (pid" "$(cat "$ROOT/f1-out")"
F1_PID=$(cat "$S/watcher.pid" 2>/dev/null)
case "$F1_PID" in ''|999999|*[!0-9]*) assert "f1_deadpid_pid_replaced" 0 1 "watcher.pid must carry the NEW armed pid (got '$F1_PID')";; *) assert "f1_deadpid_pid_replaced" 0 0;; esac
F1_STAMP=$(cat "$S/watcher.started" 2>/dev/null)
case "$F1_STAMP" in ''|1766058060|*[!0-9]*) assert "f1_deadpid_stamp_written" 0 1 "watcher.started must be refreshed to the arm-time epoch (got '$F1_STAMP')";; *) assert "f1_deadpid_stamp_written" 0 0;; esac
F1_ARMS=$(wc -l < "$ROOT/f1-armed-pids" 2>/dev/null | tr -d ' '); F1_ARMS="${F1_ARMS:-0}"
assert "f1_deadpid_armed_once" "1" "$F1_ARMS" "exactly ONE arm fired for the dead pidfile"
# second reconcile: the armed watcher is age-matched -> ok verdict, NO second arm
f1_run
assert "f1_second_ok_rc" 0 "$RC" "$(cat "$ROOT/f1-out")"
assert_contains "f1_second_ok_line" "WATCHER: ok (pid $F1_PID, age-match)" "$(cat "$ROOT/f1-out")" "the healthy verdict text is UNCHANGED (brief F1(e))"
assert "f1_second_no_second_arm" "1" "$(wc -l < "$ROOT/f1-armed-pids" 2>/dev/null | tr -d ' ')" "the second reconcile saw ok — NO duplicate arm"
kill "$F1_PID" 2>/dev/null || true

# (ii) live-MISMATCHED pid -> REFUSED no-kill, no pidfile overwrite
f1_fixture
f1_wp
f1_wrap_install "$S"
ensure_live_pid
printf '%s\n' "$SLEEP_PID" > "$S/watcher.pid"   # LIVE pid, ages wildly mismatched (recycled/foreign class)
printf '1000\n' > "$S/watcher.started"
: > "$ROOT/f1-armed-pids"
f1_run
assert "f1_livemismatch_refused_rc" 0 "$RC" "$(cat "$ROOT/f1-out")"
# Accept EITHER unmatched-live verdict: wmatch=0 -> arm REFUSED live-pid-mismatch;
# wmatch=2 (etimes/record unreadable on this host) -> the fail-safe UNKNOWN FYI. BOTH are
# no-kill/no-overwrite/no-arm — that triple is the binding F4 assert below.
case "$(grep '^WATCHER:' "$ROOT/f1-out" | head -1)" in
  "WATCHER: arm REFUSED live-pid-mismatch"*|"WATCHER: alive (pid"*) assert "f1_livemismatch_line" 0 0 "live unmatched pid: refused-or-FYI, never armed-over";;
  *) assert "f1_livemismatch_line" "refused|fyi" "$(grep '^WATCHER:' "$ROOT/f1-out" | head -1)";;
esac
assert "f1_livemismatch_no_kill" "1" "$(kill -0 "$SLEEP_PID" 2>/dev/null && echo 1 || echo 0)" "the live mismatched pid is NEVER killed (F4)"
assert "f1_livemismatch_no_overwrite" "$SLEEP_PID" "$(cat "$S/watcher.pid" 2>/dev/null)" "the pidfile is NOT overwritten — ownership belongs elsewhere"
assert "f1_livemismatch_no_arm" "0" "$(F1_N=$(wc -l < "$ROOT/f1-armed-pids" 2>/dev/null); echo "${F1_N:-0}" | tr -d ' ')" "no arm fired against a live foreign owner"

# (iii) arm under ESTOP -> refused
f1_fixture
f1_wp
f1_wrap_install "$S"
printf '999999\n' > "$S/watcher.pid"; printf '1766058060\n' > "$S/watcher.started"
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 60.0}'));"
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WESC')) WHERE key = 'loop:local-abc';"
F1_ESTOP="$ROOT/f1-estop-home"; mkdir -p "$F1_ESTOP/.hermes"; : > "$F1_ESTOP/.hermes/ESTOP"
rm -f "$ROOT/f1-armed-pids"
# Pin BOTH HOME and HERMES_HOME: the sentinel resolution prefers $HERMES_HOME/ESTOP and a
# harness/gateway shell may carry HERMES_HOME globally (the estop must be found regardless).
recon_env env HOME="$F1_ESTOP" HERMES_HOME="$F1_ESTOP/.hermes" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/f1-estop.out" 2>&1
RC=$?
assert "f1_estop_refused_rc" 0 "$RC" "$(cat "$ROOT/f1-estop.out")"
assert_contains "f1_estop_refused_line" "WATCHER: arm REFUSED estop" "$(cat "$ROOT/f1-estop.out")"
assert "f1_estop_no_arm" "0" "$(F1_N=$(wc -l < "$ROOT/f1-armed-pids" 2>/dev/null); echo "${F1_N:-0}" | tr -d ' ')" "ESTOP forbids arming monitoring (no watcher process under ESTOP; the arms ledger may not even exist)"

# (iv) arm during operator pause -> refused
f1_fixture
f1_wp
f1_wrap_install "$S"
printf '999999\n' > "$S/watcher.pid"; printf '1766058060\n' > "$S/watcher.started"
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 60.0}'));"
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WESC')) WHERE key = 'loop:local-abc';"
F1_ST=$(ls "$ROOT"/aro-state-*.json 2>/dev/null | tail -1)
python3 - "$F1_ST" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["pause"] = {"active": True, "actor": "operator", "reason": "operator-pause", "paused_tasks": []}
json.dump(d, open(sys.argv[1], "w"))
PY
rm -f "$ROOT/f1-armed-pids"
f1_run
assert "f1_oppause_refused_rc" 0 "$RC" "$(cat "$ROOT/f1-out")"
assert_contains "f1_oppause_refused_line" "WATCHER: arm REFUSED operator-pause" "$(cat "$ROOT/f1-out")"
assert "f1_oppause_no_arm" "0" "$(F1_N=$(wc -l < "$ROOT/f1-armed-pids" 2>/dev/null); echo "${F1_N:-0}" | tr -d ' ')" "an operator pause stops monitoring duties too (pause wins)"

# (v) concurrent reconcile double-arm -> exactly ONE armed process (single-flight lock)
f1_fixture
f1_wp
f1_wrap_install "$S"
printf '999999\n' > "$S/watcher.pid"; printf '1766058060\n' > "$S/watcher.started"
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 60.0}'));"
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WESC')) WHERE key = 'loop:local-abc';"
rm -f "$ROOT/f1-armed-pids" "$ROOT/f1-a.out" "$ROOT/f1-b.out"
( FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
    recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/f1-a.out" 2>&1; echo $? > "$ROOT/f1-a.rc" ) &
PA=$!
( FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
    recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/f1-b.out" 2>&1; echo $? > "$ROOT/f1-b.rc" ) &
PB=$!
wait "$PA" "$PB" 2>/dev/null || true
F1_ARMS=$(wc -l < "$ROOT/f1-armed-pids" 2>/dev/null | tr -d ' '); F1_ARMS="${F1_ARMS:-0}"
assert "f1_concurrent_one_arm" "1" "$F1_ARMS" "two concurrent reconciles on a dead pidfile arm EXACTLY ONE watcher (single-flight lock holds across the watcher leg)"
case "$(cat "$ROOT/f1-a.rc" 2>/dev/null || echo 9):$(cat "$ROOT/f1-b.rc" 2>/dev/null || echo 9)" in
  "0:0"|"0:2"|"2:0") assert "f1_concurrent_rcs" 0 0 "winner rc 0; the loser is clean (0) or the lock-FATAL 2 (single-flight: 'another controller invocation holds', no send, no second arm)";;
  *) assert "f1_concurrent_rcs" "0:0|0:2|2:0" "$(cat "$ROOT/f1-a.rc" 2>/dev/null || echo 9):$(cat "$ROOT/f1-b.rc" 2>/dev/null || echo 9)" "unexpected rc pair";;
esac
grep -q "WATCHER: ok (pid" "$ROOT/f1-b.out" || grep -q "WATCHER: armed (pid" "$ROOT/f1-b.out" || grep -q "another controller invocation holds" "$ROOT/f1-b.out" \
  && assert "f1_concurrent_b_verdict_clean" 0 0 || assert "f1_concurrent_b_verdict_clean" 0 1 "the second reconcile's verdict is ok/armed or the lock refusal — never a broken state"
kill "$(cat "$S/watcher.pid" 2>/dev/null)" 2>/dev/null || true

# (vi) pidfile absent -> armed (fresh surface shape)
f1_fixture
f1_wp
f1_wrap_install "$S"
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 60.0}'));"
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WESC')) WHERE key = 'loop:local-abc';"
rm -f "$ROOT/f1-armed-pids" "$S/watcher.pid" "$S/watcher.started"
f1_run
assert "f1_absent_armed_rc" 0 "$RC" "$(cat "$ROOT/f1-out")"
assert_contains "f1_absent_armed_line" "WATCHER: armed (pid" "$(cat "$ROOT/f1-out")"
assert "f1_absent_armed_once" "1" "$(wc -l < "$ROOT/f1-armed-pids" 2>/dev/null | tr -d ' ')" "fresh surface shape: absent pidfile arms once"
kill "$(cat "$S/watcher.pid" 2>/dev/null)" 2>/dev/null || true

# (vii) missing served wrapper -> loud REFUSED (the controller never invents watcher params)
f1_fixture
f1_wp
printf '999999\n' > "$S/watcher.pid"; printf '1766058060\n' > "$S/watcher.started"
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 60.0}'));"
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WESC')) WHERE key = 'loop:local-abc';"
f1_run
assert "f1_nowrapper_refused_line" "WATCHER: arm REFUSED watcher-env-missing (dead pidfile stands — no served arm_watcher_wrapper.sh to re-arm through; operator arms per the START checklist)" "$(grep '^WATCHER:' "$ROOT/f1-out" | head -1)" "dead pidfile + no served arm wrapper = loud REFUSED (never a silent FYI again); the no-pidfile+no-wrapper legacy shape keeps the byte-identical FYI verdict (pair_ab legacy_no_refusal)"

# ============================== f1prov: provisioning contract ==============================
# Contract (aro_brief_f1prov): the canonical provisioner (provision_served.sh) creates the
# WHOLE provision-time mandatory set in a fresh served dir; idempotent re-run never
# duplicates/clobbers; a live age-matched watcher's pid/started survive provisioning
# untouched (F4 — the provisioner never arms/kills); a foreign pidfile is preserved too;
# two served dirs never cross-reference; the instantiated wrapper passes bash -n and ARMS
# through the reconcile (real template chain, fake bounded body); the instruction copy is
# the current template instantiation; and the reconcile arm leg's fail-closed verdicts are
# byte-identical when provisioning genuinely cannot supply the wrapper.
PROV="$HERE/provision_served.sh"
assert "f1prov_provisioner_exists" "1" "$([ -f "$PROV" ] && echo 1 || echo 0)" "canonical provisioner ships next to the controller (pinned trio layout)"
assert "f1prov_provisioner_bash_n" "0" "$(bash -n "$PROV" 2>&1; echo $?)" "the provisioner parses"

f1prov_fixture() {  # f1prov_fixture — fresh EMPTY served dir + full START pin set + live runtime pid + a REAL git worktree for WATCHER_WATCHED field 1
  recon_reset >/dev/null 2>&1 || true
  PDIR=$(mktemp -d "$ROOT/f1prov.XXXXXX")
  PSERV="$PDIR/served"; mkdir -p "$PSERV" "$PDIR/profile" "$PDIR/runtree"
  ensure_live_pid
  printf '{"runtimeId": "rid-test", "pid": "%d"}' "$SLEEP_PID" > "$PDIR/profile/orca-runtime.json"
  git -C "$PDIR/runtree" init -q 2>/dev/null; git -C "$PDIR/runtree" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init 2>/dev/null || true
  cat > "$PSERV/campaign-chat.env" <<ENV
CAMPAIGN_CHAT_ID='test-chat'
ORCA_ASAR_DIR='$ROOT/no-asar'
CHAT_SEND_JS='$FAKE_NODE'
ORCA_USER_DATA_PATH='$PDIR/profile'
ORCA_CLI_PATH='$FAKE_ORCA'
ORCA_RUNTIME_ID='rid-test'
HERMES_STATE_DB='$PDIR/state.db'
CAMPAIGN_HERMES_BIN='$BIN/fake-hermes'
ENV
  sqlite3 "$PDIR/state.db" "CREATE TABLE sessions(id TEXT PRIMARY KEY, chat_id TEXT, started_at REAL); CREATE TABLE state_meta(key TEXT PRIMARY KEY, value TEXT); CREATE TABLE messages(id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, role TEXT NOT NULL, content TEXT, timestamp REAL NOT NULL); CREATE TABLE session_turn_leases(conversation_id TEXT PRIMARY KEY, holder TEXT NOT NULL, acquired_at REAL NOT NULL, expires_at REAL NOT NULL);" "INSERT INTO sessions VALUES('local-abc', 'test-chat', 1.0);"
}

# (p1) fresh empty served -> ALL mandatory provision-time artifacts created
f1prov_fixture
P_OUT=$(bash "$PROV" provision "$PSERV" "$PDIR/runtree" "$ROOT/fk-writer-full.jsonl" "term_fk_full" test-chat 2>&1); P_RC=$?
assert "f1prov_fresh_rc" 0 "$P_RC" "$(printf '%s' "$P_OUT" | tail -3)"
for f in campaign-chat.env ownership_stamp.json runtime_shas.json cron_identity.json \
         chatkind_loop_instruction.md runtime.json arm_watcher_wrapper.sh; do
  assert "f1prov_fresh_$f" "1" "$([ -f "$PSERV/$f" ] && echo 1 || echo 0)"
done
assert "f1prov_fresh_singleid_no_pair" "0" "$([ -f "$PSERV/provisioned_pair.json" ] && echo 1 || echo 0)" "single-id shape: NO pair file (documented skip)"
bash -n "$PSERV/arm_watcher_wrapper.sh" 2>/dev/null; assert "f1prov_fresh_wrapper_bash_n" "0" "$?"
assert "f1prov_fresh_wrapper_no_placeholder" "0" "$(grep -c '@SERVED_DIR@\|@RUN_TREE@\|@WRITER_JSONL@\|@WRITER_HANDLE@\|@RESOLVER_PATH@\|@BOUNDED_WATCHER@' "$PSERV/arm_watcher_wrapper.sh")" "no unfilled placeholder survives instantiation"
assert "f1prov_fresh_wrapper_resolver_pinned" "1" "$(grep -c "$HERE/orca_runtime_resolver.sh" "$PSERV/arm_watcher_wrapper.sh" | awk '{print ($1>=1)?1:0}')" "the resolver path is THIS runtime's (campaign isolation)"
assert "f1prov_fresh_wrapper_bounded_pinned" "1" "$(grep -c "templates/bounded_watcher.sh" "$PSERV/arm_watcher_wrapper.sh" | awk '{print ($1>=1)?1:0}')" "the watcher body path is THIS runtime's template"
assert "f1prov_fresh_instr_no_meta" "0" "$(grep -c '{prefix}\|<served>' "$PSERV/chatkind_loop_instruction.md")" "instruction fully instantiated (no metavariables)"
assert "f1prov_fresh_runtime_id" "rid-test" "$(python3 -c 'import json;print(json.load(open("'"$PSERV"'/runtime.json"))["runtime_id"])' 2>/dev/null)" "runtime.json carries the SERVED ORCA_RUNTIME_ID pin"
assert "f1prov_fresh_stamp_id" "test-chat" "$(python3 -c 'import json;print(json.load(open("'"$PSERV"'/ownership_stamp.json")).get("campaign_id",""))' 2>/dev/null)"
assert "f1prov_fresh_cronid" "test-chat" "$(python3 -c 'import json;print(json.load(open("'"$PSERV"'/cron_identity.json")).get("campaign_id",""))' 2>/dev/null)"
assert "f1prov_fresh_inventory_ok" "0" "$(bash "$PROV" inventory "$PSERV" >/dev/null 2>&1; echo $?)" "inventory verdict green on a provisioned dir"

# (p2) idempotent second run: byte-stable no-op (no duplicates, no clobber)
P_HASH_BEFORE=$(cat "$PSERV/arm_watcher_wrapper.sh" "$PSERV/chatkind_loop_instruction.md" "$PSERV/runtime.json" "$PSERV/ownership_stamp.json" "$PSERV/cron_identity.json" | shasum -a 256 | cut -d' ' -f1)
printf '999999\n' > "$PSERV/watcher.pid"; printf '1000\n' > "$PSERV/watcher.started"   # stale pidfile present across re-provision
P_OUT2=$(bash "$PROV" provision "$PSERV" "$PDIR/runtree" "$ROOT/fk-writer-full.jsonl" "term_fk_full" test-chat 2>&1); P_RC2=$?
assert "f1prov_idempotent_rc" 0 "$P_RC2" "$(printf '%s' "$P_OUT2" | tail -2)"
P_HASH_AFTER=$(cat "$PSERV/arm_watcher_wrapper.sh" "$PSERV/chatkind_loop_instruction.md" "$PSERV/runtime.json" "$PSERV/ownership_stamp.json" "$PSERV/cron_identity.json" | shasum -a 256 | cut -d' ' -f1)
assert "f1prov_idempotent_byte_stable" "$P_HASH_BEFORE" "$P_HASH_AFTER" "re-run leaves every instantiated artifact byte-identical"
assert "f1prov_idempotent_pidfile_untouched" "999999" "$(cat "$PSERV/watcher.pid" 2>/dev/null)" "re-provision never touches watcher.pid (F4: pid/started are controller-runtime artifacts)"
assert "f1prov_idempotent_no_dup_wrapper" "1" "$(find "$PSERV" -name 'arm_watcher_wrapper*' | wc -l | tr -d ' ')" "no duplicate wrapper copies"

# (p3) LIVE age-matched watcher present -> provisioning preserves pid/started, does NOT arm
f1prov_fixture
bash "$PROV" provision "$PSERV" "$PDIR/runtree" "$ROOT/fk-writer-full.jsonl" "term_fk_full" test-chat >/dev/null 2>&1
ensure_live_pid
W_LIVE_STAMP=$(( $(date +%s) - 60 ))
printf '%s\n' "$SLEEP_PID" > "$PSERV/watcher.pid"
printf '%s\n' "$W_LIVE_STAMP" > "$PSERV/watcher.started"   # live pid, age-matched epoch record
P_OUT3=$(bash "$PROV" provision "$PSERV" "$PDIR/runtree" "$ROOT/fk-writer-full.jsonl" "term_fk_full" test-chat 2>&1); P_RC3=$?
assert "f1prov_live_rc" 0 "$P_RC3" "$(printf '%s' "$P_OUT3" | tail -2)"
assert "f1prov_live_pid_kept" "$SLEEP_PID" "$(cat "$PSERV/watcher.pid" 2>/dev/null)" "live age-matched watcher.pid preserved verbatim"
assert "f1prov_live_stamp_kept" "$W_LIVE_STAMP" "$(cat "$PSERV/watcher.started" 2>/dev/null)" "watcher.started preserved verbatim"
assert "f1prov_live_no_new_arm" "1" "$([ -x "$PSERV/arm_watcher_wrapper.sh" ] && echo 1 || echo 0)" "wrapper merely available (provisioner never spawns a watcher process)"

# (p4) foreign-pid (mismatched) -> preserved untouched
f1prov_fixture
bash "$PROV" provision "$PSERV" "$PDIR/runtree" "$ROOT/fk-writer-full.jsonl" "term_fk_full" test-chat >/dev/null 2>&1
ensure_live_pid
printf '%s\n' "$STUB_OWNER_PID" > "$PSERV/watcher.pid"    # live stub, NOT age-matched (epoch 1000)
printf '1000\n' > "$PSERV/watcher.started"
bash "$PROV" provision "$PSERV" "$PDIR/runtree" "$ROOT/fk-writer-full.jsonl" "term_fk_full" test-chat >/dev/null 2>&1; P_RC4=$?
assert "f1prov_foreign_rc" 0 "$P_RC4"
assert "f1prov_foreign_pid_kept" "$STUB_OWNER_PID" "$(cat "$PSERV/watcher.pid" 2>/dev/null)" "foreign/mismatched pidfile NEVER touched (F4: ownership elsewhere)"

# (p5) campaign isolation: two served dirs do not cross-reference
# LEGACY all-dash provisions (4515/4516): intended NO-DUTY per contract — '-' is the
# no-duty marker; the no-duty path produces NO wrapper and NO duty pins, and this leg
# asserts only cross-reference isolation, never wrapper/pin artifacts. Behavior unchanged.
f1prov_fixture; PA_SERV="$PSERV"; PA_PDIR="$PDIR"
f1prov_fixture; PB_SERV="$PSERV"; PB_PDIR="$PDIR"
bash "$PROV" provision "$PA_SERV" "$PA_PDIR/runtree" - - test-chat >/dev/null 2>&1
bash "$PROV" provision "$PB_SERV" "$PB_PDIR/runtree" - - test-chat >/dev/null 2>&1
assert "f1prov_iso_b_not_in_a" "0" "$(grep -c "$PB_PDIR" $(find "$PA_SERV" -type f) 2>/dev/null | awk -F: '{s+=$2} END{print s+0}')" "served A never references served B's paths"
assert "f1prov_iso_a_not_in_b" "0" "$(grep -c "$PA_PDIR" $(find "$PB_SERV" -type f) 2>/dev/null | awk -F: '{s+=$2} END{print s+0}')" "served B never references served A's paths"

# (w1) instantiated wrapper + reconcile with wrapper present -> ARMS ONCE (real template
# chain). REPAIR-3: the chain is now proven HEADLESSLY with FK stubs — the resolver leg is
# a fixture resolver (writes the quoted watcher.env the REAL resolver contract emits) and
# the watcher BODY is a bounded_watcher STUB THAT PERFORMS THE WATCHER'S OWN CHECKS
# (WATCHER_WATCHED parse, git-read of the run tree, jsonl stat-read, control-event
# handling) beyond the three problem polls, then lingers live. The wrapper TEMPLATE
# surface (resolver -> watcher.env -> source -> pid/stamp -> exec) stays byte-real; the
# desktop/runtime is never consulted; NO SKIP exists on headless hosts.
HOST_RID=""; HOST_PID=""
f1prov_fk_resolver() {  # f1prov_fk_resolver <served> — stub resolver honoring the real contract (runtime-id arg -> quoted env file)
  cat > "$BIN/fk-resolver" <<FR
#!/bin/bash
# FK resolver: the REAL resolver contract minimized to its consumer surface
# (usage: fk-resolver <runtime-id> <out-env-file> -> single-quoted assignments).
RID="\${1:-}"; OUT="\${2:-}"
[ -n "\$RID" ] && [ -n "\$OUT" ] || { echo "usage: fk-resolver <runtime-id> <out-env-file>" >&2; exit 2; }
{
  printf "ORCA_CLI_PATH='%s'\n" "$BIN/orca"
  printf "ORCA_PROFILE_DIR='%s'\n" "\$(dirname "\$OUT")"
  printf "ORCA_RUNTIME_PID='%s'\n" "$SLEEP_PID"
} > "\$OUT"
echo "FK-RESOLVER resolved \$RID" >> "$ROOT/f1prov-resolver-calls"
FR
  chmod +x "$BIN/fk-resolver"
}
f1prov_fk_bounded() {  # f1prov_fk_bounded <marker> — the bounded_watcher STUB THAT PERFORMS THE CHECKS
  cat > "$BIN/fake-bounded" <<FB
#!/bin/bash
# FK bounded_watcher: performs the REAL watcher's first-poll checks on the pinned
# WATCHER_WATCHED triplet (malformed item -> ERROR-exit 2 like the real watcher; unreadable
# worktree/jsonl -> the real fail class), handles ONE control event, then lingers live.
MARKER="$1"
echo "\$\$" >> "$ROOT/f1prov-arm-pids"
WT="\${WATCHER_WATCHED%%|*}"; REST="\${WATCHER_WATCHED#*|}"; JL="\${REST%%|*}"; HD="\${REST#*|}"
case "\$WATCHER_WATCHED" in
  *-|""|*\|*\|*\|*) echo "CHECKS FAILED: WATCHER_WATCHED carries a '-'/malformed field: \$WATCHER_WATCHED" >> "\$MARKER"; exit 2;;  # the real watcher's malformed-item class: never counts as readiness
esac
git -C "\$WT" rev-list --count HEAD >/dev/null 2>&1 || { echo "CHECKS FAILED: git unreadable in \$WT" >> "\$MARKER"; exit 2; }
[ -e "\$JL" ] || : > "\$JL"
stat -f %m "\$JL" 2>/dev/null || stat -c %Y "\$JL" 2>/dev/null || { echo "CHECKS FAILED: jsonl unreadable: \$JL" >> "\$MARKER"; exit 2; }
[ -n "\$HD" ] || { echo "CHECKS FAILED: empty handle" >> "\$MARKER"; exit 2; }
echo "CHECKS OK (wt=\$WT jsonl=\$JL handle=\$HD)" >> "\$MARKER"
echo "CONTROL-EVENT handled (slice window armed, poll loop entered)" >> "\$MARKER"   # the control-event handling proof
sleep 3600
FB
  chmod +x "$BIN/fake-bounded"
}
f1prov_stub_wrap() {  # f1prov_stub_wrap <served> <marker> — point the instantiated wrapper at BOTH fixture payloads (resolver + watcher body)
  local sdir="$1" marker="$2"
  sed -e "s|bash \"[^\"]*orca_runtime_resolver.sh\"|bash \"$BIN/fk-resolver\"|" \
      -e "s|bash \"[^\"]*bounded_watcher.sh\"|bash \"$BIN/fake-bounded\"|" \
      "$sdir/arm_watcher_wrapper.sh" > "$sdir/arm_watcher_wrapper.sh.tmp"
  mv "$sdir/arm_watcher_wrapper.sh.tmp" "$sdir/arm_watcher_wrapper.sh"; chmod 700 "$sdir/arm_watcher_wrapper.sh"
}

INSTR=$(instr_for f1prov_arm)
f1prov_fixture          # fresh served dir + pins + a REAL git worktree at "$PDIR/runtree"
S="$PSERV"; FXSTATE="$PDIR/state.db"   # the f1 legs consume $S/$FXSTATE globals
# FK stub payloads (resolver + checks-performing bounded body); the REAL full provisioner
# run instantiates the wrapper (a REAL git worktree + a REAL jsonl file = trustable triplet)
f1prov_fk_resolver "$S"
f1prov_fk_bounded "$ROOT/f1prov-arm-checks"
rm -f "$ROOT/f1prov-arm-checks" "$ROOT/f1prov-resolver-calls"
OUT=$(bash "$PROV" provision "$PSERV" "$PDIR/runtree" "$ROOT/fk-writer.jsonl" "term_fk_w1" test-chat 2>&1); P_RC=$?
assert "f1prov_arm_provision_rc" 0 "$P_RC" "$(printf '%s' "$OUT" | tail -2)"
assert "f1prov_arm_duty_pins_recorded" "1" "$(grep -c '^ARO_WATCH_RUN_TREE=' "$S/campaign-chat.env")" "a REAL-triplet provisioning run records the ARO_WATCH_* duty pins the recovery arm reads back"
f1prov_stub_wrap "$S" "$ROOT/f1prov-arm-checks"
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 60.0}'));"
WP="Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
WESC="${WP//\'/\'\'}"
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WESC')) WHERE key = 'loop:local-abc';"
: > "$ROOT/f1prov-arm-pids"
printf '999999\n' > "$S/watcher.pid"; printf '1766080860\n' > "$S/watcher.started"
f1_run
assert "f1prov_arm_rc" 0 "$RC" "$(cat "$ROOT/f1-out")"
assert_contains "f1prov_arm_armed_line" "WATCHER: armed (pid" "$(cat "$ROOT/f1-out")" "wrapper present + dead pidfile: the reconcile arms through the INSTANTIATED template wrapper (FK resolver + FK checks-performing body — headless)"
FPROV_ARMS=$(wc -l < "$ROOT/f1prov-arm-pids" 2>/dev/null | tr -d ' '); FPROV_ARMS="${FPROV_ARMS:-0}"
assert "f1prov_arm_armed_once" "1" "$FPROV_ARMS" "exactly one arm fired through the provisioned wrapper"
assert "f1prov_arm_resolver_ran" "1" "$([ -s "$ROOT/f1prov-resolver-calls" ] && echo 1 || echo 0)" "the wrapper's resolver leg executed (FK resolver wrote the quoted watcher.env)"
assert "f1prov_arm_checks_ran" "1" "$(grep -c 'CHECKS OK' "$ROOT/f1prov-arm-checks" 2>/dev/null)" "the watcher stub PERFORMED ITS OWN CHECKS beyond the three problem polls (git-read + jsonl-read + handle evidence)"
assert "f1prov_arm_control_event" "1" "$(grep -c 'CONTROL-EVENT handled' "$ROOT/f1prov-arm-checks" 2>/dev/null)" "the fresh-arm proof includes CONTROL-EVENT handling (no ERROR-exit, no SKIP)"
F1FK_PID=$(cat "$S/watcher.pid" 2>/dev/null)
case "$F1FK_PID" in ''|999999|*[!0-9]*) assert "f1prov_arm_fresh_pid" "new-pid" "$F1FK_PID" "the arm recorded a FRESH watcher pid (the stale record was replaced)";; *) assert "f1prov_arm_fresh_pid" "$F1FK_PID" "$F1FK_PID";; esac
# second reconcile against the LIVE armed watcher: WATCHER: ok, NO second arm (no duplicates)
f1_run
assert "f1prov_arm_second_ok" "WATCHER: ok (pid $F1FK_PID, age-match)" "$(grep '^WATCHER:' "$ROOT/f1-out" | head -1)" "the second reconcile sees the live age-matched watcher — no second arm"
assert "f1prov_arm_no_second_arm" "1" "$(wc -l < "$ROOT/f1prov-arm-pids" 2>/dev/null | tr -d ' ')" "repeated reconcile arms exactly once (no duplicates)"
kill "$(cat "$S/watcher.pid" 2>/dev/null)" 2>/dev/null || true

# (w2) absent wrapper + recovery INFEASIBLE (runtime.json absent) -> the byte-identical
# fail-closed verdict lines stand (the legacy shapes keep their lines)
f1_fixture
f1_wp
printf '999999\n' > "$S/watcher.pid"; printf '1766058060\n' > "$S/watcher.started"
f1_run
assert "f1prov_nowrapper_rc" 0 "$RC" "$(cat "$ROOT/f1-out")"
assert "f1prov_nowrapper_refused_line" "WATCHER: arm REFUSED watcher-env-missing (dead pidfile stands — no served arm_watcher_wrapper.sh to re-arm through; operator arms per the START checklist)" "$(grep '^WATCHER:' "$ROOT/f1-out" | head -1)" "pre-f1prov surface (no runtime.json, no wrapper): the existing fail-closed verdict is byte-identical (kept)"
# no-pidfile+no-wrapper+no-recovery shape: legacy FYI verdict kept
f1_fixture
f1_wp
rm -f "$S/watcher.pid" "$S/watcher.started"
f1_run
assert "f1prov_nopid_rc" 0 "$RC" "$(cat "$ROOT/f1-out")"
assert "f1prov_nopid_fyi_line" "WATCHER: dead or pid-mismatch (walive=0 wmatch=0) — no served arm_watcher_wrapper.sh: watcher surface not provisioned (operator FYI, not a controller send)" "$(grep '^WATCHER:' "$ROOT/f1-out" | head -1)" "the no-pidfile+no-wrapper legacy FYI verdict is byte-identical (kept)"
assert "f1prov_nopid_no_provision" "0" "$([ -f "$S/arm_watcher_wrapper.sh" ] && echo 1 || echo 0)" "recovery NEVER provisions when runtime.json is absent (non-watcher surfaces keep their shape)"

# (w2b) REPAIR-4 G2 honesty: duty pins present + wrapper ABSENT + recovery infeasible
# (no runtime.json) = operator-actionable PENDING duty — NEVER the no-duty wording
# (the frozen matrix duty_nowrap leg, in-suite mirror).
f1_fixture
f1_wp
printf "ARO_WATCH_RUN_TREE='%s'\n" "$ROOT/duty-tree" >> "$S/campaign-chat.env"
printf "ARO_WATCH_WRITER_JSONL='%s'\n" "$ROOT/no-such-writer.jsonl" >> "$S/campaign-chat.env"
printf "ARO_WATCH_WRITER_HANDLE='%s'\n" "term_duty" >> "$S/campaign-chat.env"
printf '999999\n' > "$S/watcher.pid"; printf '1766058060\n' > "$S/watcher.started"
f1_run
assert "r4_duty_nowrap_rc" 0 "$RC" "$(cat "$ROOT/f1-out")"
assert "r4_duty_nowrap_not_noduty" "0" "$(grep -c 'no writer duty derivable' "$ROOT/f1-out")" "duty pins exist -> the no-duty wording is forbidden on this surface"
assert "r4_duty_nowrap_loud" "1" "$(grep -c 'pending duty' "$ROOT/f1-out")" "duty present + wrapper absent = one loud operator-actionable pending-duty verdict"
assert "r4_duty_nowrap_not_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")" "pending duty NEVER reports armed"

# (w3) absent wrapper + duty pins + runtime.json present -> RECOVERY provisions the wrapper
# with the REAL triplet and arms — HEADLESS FK-stub chain (REPAIR-3 tautology fix: the
# fresh-arm proof = the FK stub performing the watcher's own checks beyond the three
# problem polls, no ERROR-exit, control-event handled; NEVER a desktop-gated SKIP).
f1prov_fixture
f1prov_fk_resolver "$PSERV"
f1prov_fk_bounded "$ROOT/f1prov-rec-checks"
rm -f "$ROOT/f1prov-rec-checks" "$ROOT/f1prov-rec-pids"
# duty pins = the recovery leg's state-(c) evidence (exactly what a REAL full provisioner
# run records); the wrapper itself is ABSENT (the pre-F1 missing-wrapper surface).
printf "ARO_WATCH_RUN_TREE='%s'\n" "$PDIR/runtree" >> "$PSERV/campaign-chat.env"
printf "ARO_WATCH_WRITER_JSONL='%s'\n" "$ROOT/fk-rec-writer.jsonl" >> "$PSERV/campaign-chat.env"
printf "ARO_WATCH_WRITER_HANDLE='%s'\n" "term_fk_rec" >> "$PSERV/campaign-chat.env"
: > "$ROOT/fk-rec-writer.jsonl"
printf "ORCA_RUNTIME_ID='rid-test'\n" >> "$PSERV/campaign-chat.env"
printf '{"runtime_id": "rid-test"}' > "$PSERV/runtime.json"   # the recovery precondition (dispatch-pinned runtime id)
printf '999999\n' > "$PSERV/watcher.pid"; printf '1766080860\n' > "$PSERV/watcher.started"
S="$PSERV"; FXSTATE="$PDIR/state.db"
"$CC" "$PSERV" hash-pin >/dev/null 2>&1   # the caller-owned drift record ARO_PROV_SKIP_HASHPIN asserts
f1_run
assert "f1prov_rec_rc" 0 "$RC" "$(cat "$ROOT/f1-out")"
assert_contains "f1prov_rec_recovery_line" "wrapper provisioned by recovery" "$(cat "$ROOT/f1-out")" "pre-F1 surface WITH a full trustable duty triplet: the controller's OWN recovery provisions the wrapper with the REAL triplet (no '-'-fields)"
assert "f1prov_rec_wrapper_real_triplet" "0" "$(grep -c -- '-|-' "$PSERV/arm_watcher_wrapper.sh" 2>/dev/null)" "the recovery-instantiated wrapper carries the REAL watched triplet (never '-|-|-')"
assert "f1prov_rec_wrapper_duty_paths" "1" "$([ "$(grep -c "$PDIR/runtree" "$PSERV/arm_watcher_wrapper.sh" 2>/dev/null)" -ge 1 ] && echo 1 || echo 0)" "the wrapper pins the recorded duty run-tree"
assert "f1prov_rec_stamp_artifacts" "1" "$([ -f "$PSERV/ownership_stamp.json" ] && [ -f "$PSERV/cron_identity.json" ] && echo 1 || echo 0)" "recovery provisioning creates the companion provision-time artifacts too (full-set, not wrapper-only)"
# the recovery-created wrapper points at the REAL bounded_watcher body; the HEADLESS
# fresh-arm proof swaps the BODY payload for the FK checks-performing stub (the wrapper
# contract surface — resolver line, duty triplet, pid/stamp recording — stays byte-real)
# and re-arms through it on a dead pidfile: the tautology-fix proof leg.
f1prov_stub_wrap "$PSERV" "$ROOT/f1prov-rec-checks"
printf '999999\n' > "$PSERV/watcher.pid"; printf '1766080860\n' > "$PSERV/watcher.started"
: > "$ROOT/f1prov-rec-pids"
f1_run
assert_contains "f1prov_rec_armed" "WATCHER: armed (pid" "$(grep '^WATCHER:' "$ROOT/f1-out" | head -5)" "recovery then arm: the SAME invocation shape arms through the recovered wrapper (FK checks-performing body — headless, no SKIP)"
assert "f1prov_rec_checks_ran" "1" "$(grep -c 'CHECKS OK' "$ROOT/f1prov-rec-checks" 2>/dev/null)" "the fresh-arm proof: the watcher stub performed ITS OWN CHECKS (triplet parse + git-read + jsonl-read + handle) beyond the three problem polls"
assert "f1prov_rec_control_event" "1" "$(grep -c 'CONTROL-EVENT handled' "$ROOT/f1prov-rec-checks" 2>/dev/null)" "the fresh-arm proof: control-event handled, NO ERROR-exit"
FPROV_RPID=$(cat "$S/watcher.pid" 2>/dev/null)
case "$FPROV_RPID" in ''|999999|*[!0-9]*) assert "f1prov_rec_armed_once" "new-pid" "$FPROV_RPID" "the recovery arm recorded a FRESH watcher pid (the stale 999999 record was replaced)";; *) assert "f1prov_rec_armed_once" "$FPROV_RPID" "$FPROV_RPID";; esac
kill "$FPROV_RPID" 2>/dev/null || true

# (r3-a) REPAIR-3 state (a): wrapper absent + runtime.json present + NO duty pins -> the
# honest NO-DUTY verdict (never armed, no wrapper invented, no '-'-triplet instantiation).
f1prov_fixture
f1prov_fk_resolver "$PSERV"
printf "ORCA_RUNTIME_ID='rid-test'\n" >> "$PSERV/campaign-chat.env"
printf '{"runtime_id": "rid-test"}' > "$PSERV/runtime.json"
printf '999999\n' > "$PSERV/watcher.pid"; printf '1766080860\n' > "$PSERV/watcher.started"
S="$PSERV"; FXSTATE="$PDIR/state.db"
"$CC" "$PSERV" hash-pin >/dev/null 2>&1   # the drift record (verify_hash_record) — provisioner-shaped setup
f1_run
assert "r3_noduty_rc" 0 "$RC" "$(cat "$ROOT/f1-out")"
assert_contains "r3_noduty_verdict" "no writer duty derivable on this surface" "$(cat "$ROOT/f1-out")" "state (a): no writer duty -> the loud honest no-duty verdict (never a silent arm)"
assert "r3_noduty_no_wrapper" "0" "$([ -f "$PSERV/arm_watcher_wrapper.sh" ] && echo 1 || echo 0)" "no-duty surfaces get NO wrapper instantiated (no '-'-triplet wrapper ever)"
assert "r3_noduty_not_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")" "a no-duty reconcile NEVER reports armed"

# (r3-b) REPAIR-3 state (b): duty pins present but the triplet UNTRUSTWORTHY (jsonl path
# does not exist, run-tree is not a worktree) -> explicit REFUSED naming the operator action.
f1prov_fixture
f1prov_fk_resolver "$PSERV"
printf "ARO_WATCH_RUN_TREE='%s'\n" "$ROOT/no-such-runtree" >> "$PSERV/campaign-chat.env"
printf "ARO_WATCH_WRITER_JSONL='%s'\n" "$ROOT/no-such-writer.jsonl" >> "$PSERV/campaign-chat.env"
printf "ARO_WATCH_WRITER_HANDLE='%s'\n" "term_x" >> "$PSERV/campaign-chat.env"
printf "ORCA_RUNTIME_ID='rid-test'\n" >> "$PSERV/campaign-chat.env"
printf '{"runtime_id": "rid-test"}' > "$PSERV/runtime.json"
printf '999999\n' > "$PSERV/watcher.pid"; printf '1766080860\n' > "$PSERV/watcher.started"
S="$PSERV"; FXSTATE="$PDIR/state.db"
"$CC" "$PSERV" hash-pin >/dev/null 2>&1   # the drift record (verify_hash_record)
f1_run
assert "r3_tripletbad_rc" 0 "$RC" "$(cat "$ROOT/f1-out")"
assert_contains "r3_tripletbad_verdict" "WATCHER: arm REFUSED triplet-incomplete (writer duty required on this surface but the durable triplet is absent/incomplete/untrustworthy" "$(cat "$ROOT/f1-out")" "state (b): duty required + untrustworthy triplet -> explicit loud REFUSED (operator-actionable)"
assert "r3_tripletbad_no_wrapper" "0" "$([ -f "$PSERV/arm_watcher_wrapper.sh" ] && echo 1 || echo 0)" "the refused recovery never instantiates a doomed wrapper"
assert "r3_tripletbad_not_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")" "the refused recovery never reports armed"

# (r3-c) REPAIR-3: an ALREADY-EXISTING DEFECTIVE wrapper ('-|-|-' inside) is NOT readiness —
# loud refusal, never re-instantiated, never armed-over.
f1prov_fixture
f1prov_fk_resolver "$PSERV"
printf "ARO_WATCH_RUN_TREE='%s'\n" "$PDIR/runtree" >> "$PSERV/campaign-chat.env"
printf "ARO_WATCH_WRITER_JSONL='%s'\n" "$ROOT/fk-c-writer.jsonl" >> "$PSERV/campaign-chat.env"
printf "ARO_WATCH_WRITER_HANDLE='%s'\n" "term_fk_c" >> "$PSERV/campaign-chat.env"
printf "ORCA_RUNTIME_ID='rid-test'\n" >> "$PSERV/campaign-chat.env"
printf '{"runtime_id": "rid-test"}' > "$PSERV/runtime.json"
cat > "$PSERV/arm_watcher_wrapper.sh" <<'DEFECTIVE'
#!/bin/bash
# a defective pre-existing wrapper: the '-'-'-' placeholder triplet inside
WATCHER_WATCHED="-|-|-"
DEFECTIVE
chmod 700 "$PSERV/arm_watcher_wrapper.sh"
WDEF_HASH=$(shasum -a 256 "$PSERV/arm_watcher_wrapper.sh" | cut -d' ' -f1)
printf '999999\n' > "$PSERV/watcher.pid"; printf '1766080860\n' > "$PSERV/watcher.started"
S="$PSERV"; FXSTATE="$PDIR/state.db"
"$CC" "$PSERV" hash-pin >/dev/null 2>&1   # the drift record (verify_hash_record)
f1_run
assert "r3_defwrap_rc" 0 "$RC" "$(cat "$ROOT/f1-out")"
assert_contains "r3_defwrap_verdict" "WATCHER: arm REFUSED wrapper-defective" "$(cat "$ROOT/f1-out")" "an existing defective ('-|-|-') wrapper is NOT readiness — loud refusal naming the operator action"
assert "r3_defwrap_not_reinstantiated" "$WDEF_HASH" "$(shasum -a 256 "$PSERV/arm_watcher_wrapper.sh" | cut -d' ' -f1)" "the defective wrapper is NEVER blind-re-instantiated (byte-identical after the refusal)"
assert "r3_defwrap_not_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")" "the defective-wrapper reconcile never reports armed"

# (r3-d) REPAIR-4 G2: MIXED triplet wrappers ('tree|-|handle' — the literal '-|-|-' grep
# is blind to these) and EMPTY-field wrappers are NOT readiness: loud sibling refusal.
r3_mixed_wrap() {  # r3_mixed_wrap <tag> <triplet-line>
  f1prov_fixture
  printf '#!/bin/bash\nWATCHER_WATCHED="%s"\nSERVED_DIR="$PSERV"\nexec sleep 3600\n' "$2" > "$PSERV/arm_watcher_wrapper.sh"
  chmod 700 "$PSERV/arm_watcher_wrapper.sh"
  printf '999999\n' > "$PSERV/watcher.pid"; printf '1766080860\n' > "$PSERV/watcher.started"
  INSTR=$(instr_for r3mx-$1)
  S="$PSERV"; FXSTATE="$PDIR/state.db"
  "$CC" "$PSERV" hash-pin >/dev/null 2>&1   # the drift record (verify_hash_record)
  f1_run
}
r3_mixed_wrap mixed "tree-v|-|handle-v"
assert "r3_mx_rc" 0 "$RC" "$(cat "$ROOT/f1-out")"
assert "r3_mx_no_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")" "a mixed triplet wrapper (tree|-|handle) is NEVER armed"
assert_contains "r3_mx_loud" "incomplete watcher duty triplet in existing wrapper" "$(cat "$ROOT/f1-out")" "mixed triplets beyond the literal '-|-|-' must be named loudly"
r3_mixed_wrap empty 'tree-v||handle-v'
assert "r3_me_no_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")" "an EMPTY field in the wrapper triplet is NEVER armed"
assert_contains "r3_me_loud" "incomplete watcher duty triplet in existing wrapper" "$(cat "$ROOT/f1-out")" "empty-field wrappers must be named loudly"
r3_mixed_wrap alldash "-|-|-"
assert "r3_ad_no_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")" "the all-dash wrapper is NEVER armed"
assert_contains "r3_ad_loud" "wrapper-defective" "$(cat "$ROOT/f1-out")" "the all-dash wrapper keeps its exact defective verdict"

# (i1) instruction alignment: the instantiated copy carries the CURRENT watcher wording
f1prov_fixture
bash "$PROV" provision "$PSERV" "$PDIR/runtree" "$ROOT/fk-writer-full.jsonl" "term_fk_full" test-chat >/dev/null 2>&1
assert "f1prov_instr_current_wording" "1" "$(grep -c 'reconcile ARMS the watcher itself' "$PSERV/chatkind_loop_instruction.md")" "instantiated instruction contains the CURRENT watcher wording (f123 F1 step-2 contract: controller arms, tick relays)"
assert "f1prov_instr_no_legacy_claim" "0" "$(grep -c 're-arm is the tick instruction' "$PSERV/chatkind_loop_instruction.md")" "no legacy self-arm claim survives in the instantiated copy"

# ============================== f123 F3: immediate recovery tick (restore template) ==============================
# Contract (aro_brief_f123 F3): the RESTORE path (row absent/cleared re-arm + own-done restore
# + active+wrong replace) builds its /loop set WITHOUT --later (immediate first tick at
# install); --later stays on the explicit operator/START `set` and the deferred scheduler
# template; ESTOP/manual-pause restore sends are refused; the immediate tick's own reconcile
# no-ops (no duplicate restore).
# (i) template source pins: restore text has no --later; set template keeps it (the deferred
# --after-idle arm writes its intent prompt FROM that same set template, so the W2 scheduler
# path keeps --later through it; install_scheduler.sh itself carries no /loop text).
F3_RESTORE_LINE=$(grep -n 'set)    TEXT="/loop \$INTERVAL.*--forever";;' "$CC" | head -1)
assert_contains "f3_restore_template_no_later" 'auto-stop) --forever";;' "$F3_RESTORE_LINE" "the reconcile restore template ends --forever with NO --later (immediate first tick)"
F3_SET_LINE=$(grep -n 'TEXT="/loop \$INTERVAL.*--later --forever";;' "$CC" | head -1)
assert_contains "f3_set_template_keeps_later" '--later --forever";;' "$F3_SET_LINE" "the explicit operator/START set template KEEPS --later (normal START semantics unchanged)"
assert "f3_deferred_template_has_no_loop_text" "0" "$(grep -c -- '--later' "$HERE/install_scheduler.sh" 2>/dev/null)" "the scheduler carries NO /loop text itself (it forwards the intent's prompt) — the deferred-install template is the intent written by set --after-idle, which still carries --later via the set template above"
assert "f3_quiet_flag_absent" "0" "$(grep -c 'quiet=' "$CC" 2>/dev/null)" "no quiet-mode template exists in the controller (loops.py quiet = forever AND later; the repo has no quiet template to keep --later on)"
# behavioral: plain set sends --later; reconcile-restore sends without it
recon_reset
INSTR=$(instr_for f3setkeep)
new_fixture "" ""
seed_state_lifecycle executing
F3_LOG="$ROOT/f3-setkeep"; rm -f "$F3_LOG"
FK_NODE_LOG="$F3_LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  run_cc "$S" set "$INSTR" 1m
assert "f3_set_rc" 0 "$RC" "$(cat "$F3_LOG" 2>/dev/null)"
assert_contains "f3_set_text_has_later" --later "$(cat "$F3_LOG" 2>/dev/null)" "explicit set KEEPS --later (deferred-install scheduler path unchanged)"
recon_reset
INSTR=$(instr_for f3restore)
new_fixture "" ""
seed_state_lifecycle executing
F3_LOG="$ROOT/f3-restore"; rm -f "$F3_LOG"
FK_NODE_LOG="$F3_LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/f3-restore.out" 2>&1
RC=$?
assert "f3_restore_rc" 0 "$RC" "$(cat "$ROOT/f3-restore.out")"
assert "f3_restore_text_no_later" "0" "$(grep -c -- '--later' "$F3_LOG" 2>/dev/null)" "the RESTORE send text carries NO --later — the restored loop fires its first tick immediately (<=120s criterion)"
# (ii) first-tick semantics: gateway contract is interval-only in the row; the emitted
# COMMAND is the observable — already pinned by f3_restore_text_no_later (loops.py set():
# next_due_at=now WITHOUT --later => first run immediately at install).
# (iii) restore under ESTOP -> no send
recon_reset
INSTR=$(instr_for f3estop)
new_fixture "" ""
seed_state_lifecycle executing
F3_ESTOP="$ROOT/f3-estop-home"; mkdir -p "$F3_ESTOP/.hermes"; : > "$F3_ESTOP/.hermes/ESTOP"
F3_LOG="$ROOT/f3-estop"; rm -f "$F3_LOG"
# Pin BOTH HOME and HERMES_HOME (see the f1 estop leg — the sentinel resolution prefers
# $HERMES_HOME/ESTOP, which a gateway-shell harness may carry globally).
recon_env env HOME="$F3_ESTOP" HERMES_HOME="$F3_ESTOP/.hermes" FK_NODE_LOG="$F3_LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/f3-estop.out" 2>&1
RC=$?
assert "f3_estop_refused_rc" 3 "$RC" "$(cat "$ROOT/f3-estop.out")"
assert_contains "f3_estop_refused_line" "ESTOP sentinel present — restore send withheld" "$(cat "$ROOT/f3-estop.out")"
assert "f3_estop_no_send" 1 "$(send_logged "$F3_LOG")" "ESTOP forbids the restore send (the immediate tick would otherwise land under ESTOP)"
# (iv) restore under manual (operator) pause -> no send (pause wins)
recon_reset
INSTR=$(instr_for f3oppause)
new_fixture "" ""
seed_state_lifecycle executing
python3 - "$(ls "$ROOT"/aro-state-*.json 2>/dev/null | tail -1)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["pause"] = {"active": True, "actor": "operator", "reason": "operator-pause", "paused_tasks": []}
json.dump(d, open(sys.argv[1], "w"))
PY
F3_LOG="$ROOT/f3-oppause"; rm -f "$F3_LOG"
FK_NODE_LOG="$F3_LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/f3-oppause.out" 2>&1
RC=$?
assert "f3_oppause_refused_rc" 3 "$RC" "$(cat "$ROOT/f3-oppause.out")"
assert_contains "f3_oppause_refused_line" "STATE records an operator pause — restore send withheld" "$(cat "$ROOT/f3-oppause.out")"
assert "f3_oppause_no_send" 1 "$(send_logged "$F3_LOG")" "manual pause wins — no restore send, no immediate tick under a pause"
# (v) no duplicate restore when the row is already active (the immediate tick's own reconcile no-ops)
recon_reset
INSTR=$(instr_for f3nopdup)
new_fixture "" ""
seed_state_lifecycle executing
WP3="Run the ACD watch-shift: read $INSTR and follow it exactly (ESTOP check, STATE read first, watcher arm/check, auto-stop)"
WP3ESC="${WP3//\'/\'\'}"
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 60.0}'));"
sqlite3 "$FXSTATE" "UPDATE state_meta SET value = json_set(value, '\$.prompt', json_quote('$WP3ESC')) WHERE key = 'loop:local-abc';"
F3_LOG="$ROOT/f3-nodup"; rm -f "$F3_LOG"
recon_env FK_NODE_LOG="$F3_LOG" "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/f3-nodup.out" 2>&1
RC=$?
assert "f3_nodup_rc" 0 "$RC" "$(cat "$ROOT/f3-nodup.out")"
assert_contains "f3_nodup_noop" "no-op: own loop active and correct" "$(cat "$ROOT/f3-nodup.out")" "the immediate tick's reconcile sees its just-restored active+correct row and NO-OPS — no recursion, no duplicate restore"
assert "f3_nodup_no_send" 1 "$(send_logged "$F3_LOG")"

# ============================== aro t3: scheduler wake + attempt binding ==============================
# UUID per run; every attempt-log record carries it; the FINAL receipt carries it top-level
# (`attempt_id`, additive field — backward-compatible); the NEW bounded waiter
# receipt_waiter.sh <served> <attempt-id> [budget] ALWAYS exits exactly once with a verdict
#   RECEIPT-FOUND <attempt-id> <status> (rc 0) | NO-RECEIPT-TIMEOUT <attempt-id> (rc 4)
#   | WAITER-FAIL-CLOSED <attempt-id> <reason> (rc 2)
# matching THE attempt id only (a stale/foreign/unattributed receipt never wakes); identity
# = served pins ONLY (invoker_identity.json + ownership_stamp.json — consumed t1 fact: a
# detached child inherits NO HERMES_SESSION_*), fail-closed on absence. Fixtures reset their
# knob env at cell start (r6 M5 lesson). Real-scheduler cells run via "$BASH" (A2/OCR MED-2:
# no hardcoded host interpreter path; the suite enforces bash >= 4 at startup).
echo "== aro t3: receipt waiter + attempt-id binding =="

WAITER="$HERE/receipt_waiter.sh"
[ -f "$WAITER" ] || { echo "FATAL: receipt_waiter.sh not found at $WAITER"; exit 2; }

t3_receipt() {  # t3_receipt <served> <attempt-id> <status> — seed a receipt the way the
  # scheduler's atomic writer does (0600, additive attempt_id field)
  R_SERVED="$1" R_AID="$2" R_STATUS="$3" python3 - <<'PY'
import json, os
out = {"status": os.environ["R_STATUS"], "started_at": 0.0, "ended_at": 0.0,
       "attempts": [{"at": 0.0, "attempt_id": os.environ["R_AID"], "exit_code": 0,
                     "verdict_line": "SET ok: durable loop:", "holds": []}],
       "session_id": "local-abc", "prompt_sha256": "deadbeef",
       "instruction_path": "/tmp/x.md", "interval": "1m", "test_mode": True,
       "attempt_id": os.environ["R_AID"]}
path = os.path.join(os.environ["R_SERVED"], "install_receipt.json")
fd_tmp = path + ".t3tmp"
with open(fd_tmp, "w") as f:
    json.dump(out, f)
os.chmod(fd_tmp, 0o600)
os.replace(fd_tmp, path)
PY
}

# knob reset discipline (r6 M5): EVERY cell below starts with these cleared.
t3_reset_knobs() { unset WAITER_POLL_SECS WAITER_BUDGET_SECS INSTALL_BUDGET_SECS INSTALL_ATTEMPTS INSTALL_POLL_SECS INSTALL_TEST_MODE 2>/dev/null || true; }

# --- (1) receipt attempt-id binding present/absent: seeded receipts schema-checked ---
t3_reset_knobs
A1="$(python3 -c 'import uuid;print(uuid.uuid4())')"
S3="$S"
# the waiter reads SERVED PINS ONLY (fail-closed without them): seed the pins this
# fixture section's served dir needs (recon fixtures seed their own; this late-suite
# served dir has none by the new_fixture default).
printf '{"chat_id": "test-chat", "session_id": "local-abc"}' > "$S3/invoker_identity.json"
printf '{"campaign_id": "test-chat"}' > "$S3/ownership_stamp.json"   # r2: the served canonical id (chat-id fallback), never the old literal
t3_receipt "$S3" "$A1" installed
BIND_OK=$(python3 -c '
import json,sys,re
d=json.load(open(sys.argv[1]))
aid=d.get("attempt_id","")
ok=bool(re.match(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$",aid))
recs=all(r.get("attempt_id")==aid for r in d["attempts"]) if d.get("attempts") else True
print("ok" if ok and recs and d["status"]=="installed" else "bad")' "$S3/install_receipt.json" 2>/dev/null)
assert "aro_t3_seed_receipt_binding_ok" "ok" "$BIND_OK"
LEGACY_OK=$(python3 -c '
import json,sys
d=json.load(open(sys.argv[1]))
req=["status","started_at","ended_at","attempts","session_id","prompt_sha256","instruction_path","interval","test_mode"]
print("ok" if all(k in d for k in req) else "bad")' "$S3/install_receipt.json" 2>/dev/null)
assert "aro_t3_receipt_schema_backward_compatible" "ok" "$LEGACY_OK"

# --- (2) waiter RECEIPT-FOUND on a seeded receipt for THE attempt id ---
t3_reset_knobs
WAITER_POLL_SECS=0.2 WAITER_BUDGET_SECS=3 \
  "$WAITER" "$S3" "$A1" > "$ROOT/aro-t3-found.out" 2>&1; T3RC=$?
assert "aro_t3_waiter_found_rc" 0 "$T3RC" "$(cat "$ROOT/aro-t3-found.out")"
assert "aro_t3_waiter_found_line" "RECEIPT-FOUND $A1 installed" "$(cat "$ROOT/aro-t3-found.out")"

# --- (3) waiter NO-RECEIPT-TIMEOUT on absence (short knob; receipt DELETED first) ---
t3_reset_knobs
rm -f "$S3/install_receipt.json"
WAITER_POLL_SECS=0.2 WAITER_BUDGET_SECS=2 \
  "$WAITER" "$S3" "$A1" > "$ROOT/aro-t3-timeout.out" 2>&1; T3RC=$?
assert "aro_t3_waiter_timeout_rc" 4 "$T3RC" "$(cat "$ROOT/aro-t3-timeout.out")"
assert "aro_t3_waiter_timeout_line" "NO-RECEIPT-TIMEOUT $A1" "$(cat "$ROOT/aro-t3-timeout.out")"

# --- (3b) an UNATTRIBUTED (pre-binding legacy) receipt never wakes the waiter ---
# A2/OCR HIGH-1: cell (3) DELETED the receipt, so the strip below used to hit
# FileNotFoundError and silently create NOTHING (heredoc failure unchecked under set -u,
# no set -e) — the waiter timed out on an ABSENT receipt and the asserts passed for the
# wrong reason; the pre-binding legacy contract was never exercised. RE-SEED first
# (matching cell (4)'s discipline), then strip attempt_id: the receipt EXISTS, is
# parseable, and must still never wake THE attempt's waiter.
t3_reset_knobs
t3_receipt "$S3" "$A1" installed
python3 - "$S3/install_receipt.json" <<'PY'
import json, os, sys
p = sys.argv[1]
d = json.load(open(p))
d.pop("attempt_id", None)
with open(p, "w") as f: json.dump(d, f)
PY
[ -f "$S3/install_receipt.json" ] && assert "aro_t3_legacy_receipt_exists" 0 0 || assert "aro_t3_legacy_receipt_exists" 0 1 "strip must operate on a REAL receipt (HIGH-1)"
LEGACY_UNATTRIBUTED=$(python3 -c 'import json,sys;print("ok" if "attempt_id" not in json.load(open(sys.argv[1])) else "bad")' "$S3/install_receipt.json" 2>/dev/null)
assert "aro_t3_legacy_receipt_unattributed" "ok" "$LEGACY_UNATTRIBUTED"
WAITER_POLL_SECS=0.2 WAITER_BUDGET_SECS=2 \
  "$WAITER" "$S3" "$A1" > "$ROOT/aro-t3-legacy.out" 2>&1; T3RC=$?
assert "aro_t3_waiter_legacy_receipt_no_wake_rc" 4 "$T3RC" "$(cat "$ROOT/aro-t3-legacy.out")"
assert "aro_t3_waiter_legacy_receipt_no_wake_line" "NO-RECEIPT-TIMEOUT $A1" "$(cat "$ROOT/aro-t3-legacy.out")"

# --- (3c) fail-closed on missing served dir / missing pins (rc 2, ONE verdict line) ---
t3_reset_knobs
WAITER_POLL_SECS=0.2 "$WAITER" "$ROOT/aro-t3-nosuchdir" "$A1" > "$ROOT/aro-t3-nodir.out" 2>&1; T3RC=$?
assert "aro_t3_waiter_nodir_rc" 2 "$T3RC" "$(cat "$ROOT/aro-t3-nodir.out")"
assert_contains "aro_t3_waiter_nodir_line" "WAITER-FAIL-CLOSED $A1 served-dir-missing" "$(cat "$ROOT/aro-t3-nodir.out")"
t3_reset_knobs
mkdir -p "$ROOT/aro-t3-nopins"
WAITER_POLL_SECS=0.2 "$WAITER" "$ROOT/aro-t3-nopins" "$A1" > "$ROOT/aro-t3-nopins.out" 2>&1; T3RC=$?
assert "aro_t3_waiter_nopins_rc" 2 "$T3RC" "$(cat "$ROOT/aro-t3-nopins.out")"
assert_contains "aro_t3_waiter_nopins_line" "WAITER-FAIL-CLOSED $A1 invoker_identity.json missing/unreadable" "$(cat "$ROOT/aro-t3-nopins.out")"

# --- (4) duplicate receipts (two attempts on the same served dir): THE attempt id only ---
t3_reset_knobs
A2="$(python3 -c 'import uuid;print(uuid.uuid4())')"
t3_receipt "$S3" "$A1" installed        # THE attempt's receipt lands...
t3_receipt "$S3" "$A2" refused-agent-running   # ...then an OVERWRITING (newer) receipt for another attempt
WAITER_POLL_SECS=0.2 WAITER_BUDGET_SECS=2 \
  "$WAITER" "$S3" "$A2" > "$ROOT/aro-t3-dup2.out" 2>&1; T3RC=$?
assert "aro_t3_dup_newer_matches_rc" 0 "$T3RC" "$(cat "$ROOT/aro-t3-dup2.out")"
assert "aro_t3_dup_newer_matches_line" "RECEIPT-FOUND $A2 refused-agent-running" "$(cat "$ROOT/aro-t3-dup2.out")"
rm -f "$S3/install_receipt.json"       # now only the OLDER attempt's receipt exists
t3_receipt "$S3" "$A1" installed
WAITER_POLL_SECS=0.2 WAITER_BUDGET_SECS=2 \
  "$WAITER" "$S3" "$A2" > "$ROOT/aro-t3-dupstale.out" 2>&1; T3RC=$?
assert "aro_t3_dup_stale_never_wakes_rc" 4 "$T3RC" "$(cat "$ROOT/aro-t3-dupstale.out")"
assert "aro_t3_dup_stale_never_wakes_line" "NO-RECEIPT-TIMEOUT $A2" "$(cat "$ROOT/aro-t3-dupstale.out")"

# --- (5) scheduler final-receipt LAST-attempt-id correctness: two REAL scheduler runs on
# one served dir; the final receipt must carry the SECOND run's id (and its status). This
# is the delivered contract "the FINAL receipt carries the LAST attempt id" — the live
# capture is impossible to fake better than by running the real writer twice.
t3_reset_knobs
mkdir -p "$ROOT/aro-t3-bind/served"
printf '{"chat_id": "test-chat", "session_id": "local-abc"}' > "$ROOT/aro-t3-bind/served/invoker_identity.json"
printf '{"campaign_id": "test-chat"}' > "$ROOT/aro-t3-bind/served/ownership_stamp.json"   # r2: the served canonical id, never the old literal
python3 - "$ROOT/aro-t3-bind/served" <<'PY'
import json, sys, hashlib, base64, time
instr = "watch the thing\n"
d = {"armed_at": time.time(), "budget_secs": "60", "interval_secs": "60", "interval_token": "1m",
     "instruction_path": sys.argv[1] + "/instr.md", "instruction_b64": base64.b64encode(instr.encode()).decode(),
     "prompt": "watch the thing", "prompt_sha256": hashlib.sha256(instr.encode()).hexdigest(),
     "session_id": "local-abc"}
open(sys.argv[1] + "/install_intent.json", "w").write(json.dumps(d))
open(sys.argv[1] + "/instr.md", "w").write(instr)
PY
# A2/OCR MED-2: "$BASH" — the very interpreter running this suite (guaranteed >= 4 by the
# line-12 guard). The hardcoded /opt/homebrew/bin/bash one-off does not exist on Linux/CI
# and would fail all three real-scheduler cells there.
INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.2 INSTALL_BUDGET_SECS=2 \
  "$BASH" "$HERE/install_scheduler.sh" "$ROOT/aro-t3-bind/served" > "$ROOT/aro-t3-run1.out" 2>&1
# A2/OCR MED-1: non-empty precondition BEFORE the equality assert — with `2>/dev/null`
# extraction a FATALing scheduler yields "" for BOTH sides and the old equality passed
# vacuously while run1/run2 output was never inspected.
[ -f "$ROOT/aro-t3-bind/served/install_receipt.json" ] && assert "aro_t3_sched_run1_receipt_exists" 0 0 || assert "aro_t3_sched_run1_receipt_exists" 0 1 "$(cat "$ROOT/aro-t3-run1.out")"
FIRST_AID=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("attempt_id",""))' "$ROOT/aro-t3-bind/served/install_receipt.json" 2>/dev/null)
[ -n "$FIRST_AID" ] || FIRST_AID=""   # set -u safety; the assert below carries the verdict
assert "aro_t3_sched_run1_attempt_id_nonempty" "ok" "$(python3 -c 'import re,sys;print("ok" if re.match(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$",sys.argv[1]) else "bad")' "$FIRST_AID")"
# RESTART case: a scheduler re-invocation on the SAME intent (coordinator restart after a
# kill) must REUSE the attempt id — one intent record = one attempt = one id.
INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.2 INSTALL_BUDGET_SECS=2 \
  "$BASH" "$HERE/install_scheduler.sh" "$ROOT/aro-t3-bind/served" > "$ROOT/aro-t3-run2.out" 2>&1
REUSE_AID=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("attempt_id",""))' "$ROOT/aro-t3-bind/served/install_receipt.json" 2>/dev/null)
[ -n "$REUSE_AID" ] || REUSE_AID="__MISSING__"   # never compare empty==empty (MED-1)
assert "aro_t3_sched_restart_reuses_attempt_id" "$FIRST_AID" "$REUSE_AID" "restart on the same intent must not fork the attempt identity (run1=$(cat "$ROOT/aro-t3-run1.out" | tail -n 1), run2=$(cat "$ROOT/aro-t3-run2.out" | tail -n 1))"
# FRESH-ARM case: a NEW arm writes a controller-shaped intent WITHOUT attempt_id (the
# controller never writes that field; only the scheduler adds it) — strip it to simulate,
# then the next run must mint a DIFFERENT id and the FINAL receipt carries THAT last id.
python3 - "$ROOT/aro-t3-bind/served/install_intent.json" <<'PY'
import json, os, sys
p = sys.argv[1]
d = json.load(open(p))
d.pop("attempt_id", None)
tmp = p + ".t3arm"
with open(tmp, "w") as f: json.dump(d, f, indent=1)
os.chmod(tmp, 0o600)
os.replace(tmp, p)
PY
INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.2 INSTALL_BUDGET_SECS=2 \
  "$BASH" "$HERE/install_scheduler.sh" "$ROOT/aro-t3-bind/served" > "$ROOT/aro-t3-run3.out" 2>&1
BIND_OK=$(python3 - "$ROOT/aro-t3-bind/served/install_receipt.json" "$FIRST_AID" <<'PY'
import json, sys, re
d = json.load(open(sys.argv[1])); first = sys.argv[2]
aid = d.get("attempt_id", "")
valid = bool(re.match(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", aid))
differs = bool(first) and aid != first
recs = all(r.get("attempt_id") == aid for r in d.get("attempts", [])) if d.get("attempts") else True
print("ok" if valid and differs and recs else "bad")
PY
)
assert "aro_t3_sched_final_last_attempt_id" "ok" "$BIND_OK" "first=$FIRST_AID"
FINAL_AID=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("attempt_id",""))' "$ROOT/aro-t3-bind/served/install_receipt.json" 2>/dev/null)
WAITER_POLL_SECS=0.2 WAITER_BUDGET_SECS=2 \
  "$WAITER" "$ROOT/aro-t3-bind/served" "$FINAL_AID" > "$ROOT/aro-t3-e2e.out" 2>&1; T3RC=$?
assert "aro_t3_waiter_finds_real_receipt_rc" 0 "$T3RC" "$(cat "$ROOT/aro-t3-e2e.out")"
assert_contains "aro_t3_waiter_finds_real_receipt_line" "RECEIPT-FOUND $FINAL_AID " "$(cat "$ROOT/aro-t3-e2e.out")"

# --- (5b) scheduler attempt-log records carry attempt_id == receipt attempt_id (real run) ---
ATTEMPT_LOG_OK=$(python3 - "$ROOT/aro-t3-bind/served/install_receipt.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
aid = d.get("attempt_id", "")
ok = bool(aid) and bool(d.get("attempts")) and all(r.get("attempt_id") == aid for r in d["attempts"])
print("ok" if ok else "bad")
PY
)
assert "aro_t3_attempt_log_binding" "ok" "$ATTEMPT_LOG_OK"
RECEIPT_PERM=$(python3 -c 'import os,sys;print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$ROOT/aro-t3-bind/served/install_receipt.json" 2>/dev/null)
assert "aro_t3_receipt_0600" "600" "$RECEIPT_PERM"

# --- (6) A2/OCR MED-3 regression: the intent read-modify-write is single-flight + atomic ---
# The attempt-id section runs under an flock'd side-car; a racing second scheduler must
# either REUSE the first's id (sequential reality) or REFUSE (exit 2, "held") — it can
# NEVER leave the intent attempt_id-less (the loser's waiter would burn its budget on an
# id no receipt can ever carry).
t3_reset_knobs
[ -f "$ROOT/aro-t3-bind/served/install_intent.json" ] || { echo "FATAL: (6) needs the (5) fixture intent"; exit 2; }
# (6a) the critical section is REALLY single-flight: hold the lock from a probe process,
# then a direct scheduler invocation must refuse WITHOUT touching the intent.
AID_LOCK="$ROOT/aro-t3-bind/served/.lig-intent-aid.lock"
BEFORE_AID=$(python3 -c 'import json,sys;print(str(json.load(open(sys.argv[1])).get("attempt_id","")))' "$ROOT/aro-t3-bind/served/install_intent.json" 2>/dev/null)
[ -n "$BEFORE_AID" ] || BEFORE_AID="__MISSING__"   # never compare empty==empty (A3/MED-4)
T3_LOCKHELD="$ROOT/aro-t3-lockheld"; : > "$T3_LOCKHELD"; export T3_LOCKHELD
python3 - "$AID_LOCK" <<'PY' &
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
open(os.environ["T3_LOCKHELD"], "a").write("1\n")
time.sleep(6)
PY
LOCKHOLD_PID=$!
T3_LOCK_T0=$SECONDS
until [ -s "$T3_LOCKHELD" ] || [ $((SECONDS - T3_LOCK_T0)) -ge 5 ]; do sleep 0.1; done
# A3/MED-3: fail FAST on a probe fault. An empty marker after the 5s deadline means the
# PROBE never acquired the flock + wrote the marker (its own fault) — running the
# scheduler UNPROTECTED here would make cells aro_t3_sched_lockheld_* fail spuriously
# and report a bogus contract result. Report the probe fault; do not exercise the
# contract it guards.
if [ -s "$T3_LOCKHELD" ]; then
INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.2 INSTALL_BUDGET_SECS=2 \
  "$BASH" "$HERE/install_scheduler.sh" "$ROOT/aro-t3-bind/served" > "$ROOT/aro-t3-run4.out" 2>&1; RUN4RC=$?
AFTER_AID=$(python3 -c 'import json,sys;print(str(json.load(open(sys.argv[1])).get("attempt_id","")))' "$ROOT/aro-t3-bind/served/install_intent.json" 2>/dev/null)
[ -n "$AFTER_AID" ] || AFTER_AID="__MISSING__"   # never compare empty==empty (A3/MED-4)
kill "$LOCKHOLD_PID" 2>/dev/null; wait "$LOCKHOLD_PID" 2>/dev/null
assert "aro_t3_sched_lockheld_refuses" 2 "$RUN4RC" "$(cat "$ROOT/aro-t3-run4.out")"
assert_contains "aro_t3_sched_lockheld_line" "another scheduler holds the intent attempt-id section" "$(cat "$ROOT/aro-t3-run4.out")"
assert "aro_t3_sched_lockheld_intent_untouched" "$BEFORE_AID" "$AFTER_AID"
# (6b) post-fix contract end-to-end: a normal run REUSES the surviving id and the receipt
# still carries it (the old vacuous-equality shape, now with real preconditions, MED-1
# discipline applied to the fresh-arm leg too).
INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.2 INSTALL_BUDGET_SECS=2 \
  "$BASH" "$HERE/install_scheduler.sh" "$ROOT/aro-t3-bind/served" > "$ROOT/aro-t3-run5.out" 2>&1; RUN5RC=$?
REUSE_AFTER_LOCK=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("attempt_id",""))' "$ROOT/aro-t3-bind/served/install_receipt.json" 2>/dev/null)
[ -n "$REUSE_AFTER_LOCK" ] || REUSE_AFTER_LOCK="__MISSING__"   # never compare empty==empty (A3/MED-4)
assert "aro_t3_sched_reuses_after_lock" "$AFTER_AID" "$REUSE_AFTER_LOCK" "run5=$(cat "$ROOT/aro-t3-run5.out" | tail -n 1)"
else
kill "$LOCKHOLD_PID" 2>/dev/null; wait "$LOCKHOLD_PID" 2>/dev/null
FAIL=$((FAIL+1)); echo "FAIL aro_t3_sched_lockheld_probe_fault: lock probe never acquired flock+marker within 5s — scheduler would have run UNPROTECTED; aro_t3_sched_lockheld_* not exercised (A3/MED-3)"
fi

# --- (7) A2/OCR MED-4 regression: INSTALL_BUDGET_SECS validated BEFORE any arithmetic ---
# name-like / syntax-broken values must produce EXACTLY ONE fail-closed verdict line
# (rc 2), never a set -e abort without a verdict; leading zeros are refused (octal trap).
t3_reset_knobs
WAITER_POLL_SECS=0.2 INSTALL_BUDGET_SECS=banana "$WAITER" "$ROOT/aro-t3-nosuchdir" "$A1" > "$ROOT/aro-t3-badbudget.out" 2>&1; T3RC=$?
assert "aro_t3_waiter_badbudget_rc" 2 "$T3RC" "$(cat "$ROOT/aro-t3-badbudget.out")"
assert_contains "aro_t3_waiter_badbudget_line" "WAITER-FAIL-CLOSED $A1 INSTALL_BUDGET_SECS must be a bare positive integer, got 'banana'" "$(cat "$ROOT/aro-t3-badbudget.out")"
BADBUDGET_LINES=$(grep -c "WAITER-FAIL-CLOSED" "$ROOT/aro-t3-badbudget.out" 2>/dev/null)
assert "aro_t3_waiter_badbudget_one_verdict" "1" "$BADBUDGET_LINES"
t3_reset_knobs
WAITER_POLL_SECS=0.2 INSTALL_BUDGET_SECS=010 "$WAITER" "$ROOT/aro-t3-nosuchdir" "$A1" > "$ROOT/aro-t3-octbudget.out" 2>&1; T3RC=$?
assert "aro_t3_waiter_leadingzero_rc" 2 "$T3RC" "$(cat "$ROOT/aro-t3-octbudget.out")"
assert_contains "aro_t3_waiter_leadingzero_line" "no leading zeros" "$(cat "$ROOT/aro-t3-octbudget.out")"
# A3/MED-1 overflow boundary: a digit-count overflow passes the digit/leading-zero
# patterns, then the $(( )) either set -e-aborts with NO verdict (bash 5.0-5.1) or
# silently WRAPS (bash 5.2+; reproduced on this host: 23 nines -> 200376420520689963,
# unbounded poll) — must take the fail-closed verdict path instead.
t3_reset_knobs
WAITER_POLL_SECS=0.2 INSTALL_BUDGET_SECS=99999999999999999999999 "$WAITER" "$ROOT/aro-t3-nosuchdir" "$A1" > "$ROOT/aro-t3-ovfbudget.out" 2>&1; T3RC=$?
assert "aro_t3_waiter_overflowbudget_rc" 2 "$T3RC" "$(cat "$ROOT/aro-t3-ovfbudget.out")"
assert_contains "aro_t3_waiter_overflowbudget_line" "INSTALL_BUDGET_SECS too large (max 9999999 secs), got '99999999999999999999999'" "$(cat "$ROOT/aro-t3-ovfbudget.out")"
OVBUDGET_LINES=$(grep -c "WAITER-FAIL-CLOSED" "$ROOT/aro-t3-ovfbudget.out" 2>/dev/null)
assert "aro_t3_waiter_overflowbudget_one_verdict" "1" "$OVBUDGET_LINES"
t3_reset_knobs
WAITER_POLL_SECS=0.2 WAITER_BUDGET_SECS=99999999999999999999999 "$WAITER" "$ROOT/aro-t3-nosuchdir" "$A1" > "$ROOT/aro-t3-ovfbudget2.out" 2>&1; T3RC=$?
assert "aro_t3_waiter_overflowbudget2_rc" 2 "$T3RC" "$(cat "$ROOT/aro-t3-ovfbudget2.out")"
assert_contains "aro_t3_waiter_overflowbudget2_line" "budget too large (max 99999999 secs)" "$(cat "$ROOT/aro-t3-ovfbudget2.out")"
# boundary ACCEPT: the documented max (9999999) must work END TO END — the derived
# BUDGET path (9999999 + 300 = 10000299) must stay inside the BUDGET-path backstop
# (99999999), never rejected by it (this exact shape failed in the A3 smoke before the
# backstop was widened; it is the regression for that wrinkle).
t3_reset_knobs
t3_receipt "$S3" "$A1" installed
WAITER_POLL_SECS=0.2 INSTALL_BUDGET_SECS=9999999 "$WAITER" "$S3" "$A1" > "$ROOT/aro-t3-ovfbudget3.out" 2>&1; T3RC=$?
assert "aro_t3_waiter_maxbudget_accept_rc" 0 "$T3RC" "$(cat "$ROOT/aro-t3-ovfbudget3.out")"
assert_contains "aro_t3_waiter_maxbudget_accept_line" "RECEIPT-FOUND $A1 installed" "$(cat "$ROOT/aro-t3-ovfbudget3.out")"
rm -f "$S3/install_receipt.json"   # keep the late-suite served-dir state as cells left it

# --- (8) delta r3 MED regression: lockopen:*/lockflock:* explicit-FATAL classification ---
# The aid-lock critical section emits `lockopen:<errno>` (os.open fault) and
# `lockflock:<errno>` (flock fault OUTSIDE the EWOULDBLOCK/EAGAIN contention tuple);
# the case arm maps BOTH to the explicit "intent attempt-id lock fault" FATAL (rc 2,
# fail-closed). Only REAL contention may take the "held" branch. Until this section the
# harness exercised ONLY that contention leg (cell 6a), so collapsing the errno tuple
# back into a bare `except OSError -> held` would silently reintroduce the misdiagnosis
# (a healthy scheduler on a filesystem without real flock would refuse as "held").
# Fixture knobs (FK_* pattern): per-run PATH shims named `python3` that behave like the
# real interpreter EXCEPT on the aid-lock invocation (its command env is the ONLY one
# carrying AID_LOCK+INTENT_IN), where the heredoc body is re-executed with os.open
# (AIDLOCK_FAIL_OPEN=1 -> EACCES) or fcntl.flock (AIDLOCK_FAIL_FLOCK=1 -> ENOLCK)
# patched to raise — so the REAL errno classifiers run, never a bypass. A knob-free
# control run proves the patching is knob-gated and the surviving attempt_id is still
# reused end-to-end.
t3_reset_knobs
AID_LOCK="$ROOT/aro-t3-bind/served/.lig-intent-aid.lock"
BEFORE_AID=$(python3 -c 'import json,sys;print(str(json.load(open(sys.argv[1])).get("attempt_id","")))' "$ROOT/aro-t3-bind/served/install_intent.json" 2>/dev/null)
[ -n "$BEFORE_AID" ] || BEFORE_AID="__MISSING__"   # never compare empty==empty (MED-4 discipline)
# fail LOUD on a broken precondition (MED-3 shape): (8) rides the (5)/(6) served dir, whose
# intent carries a SURVIVING attempt_id — without it the untouched/control asserts below
# could compare sentinels, not contract state.
assert "aro_t3_aidlock_precondition_surviving_aid" "ok" \
  "$(python3 -c 'import re,sys;print("ok" if re.match(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$",sys.argv[1]) else "bad")' "$BEFORE_AID")" \
  "(8) needs the (5)/(6) surviving attempt_id on the fixture intent"
AIDLOCK_SCHED_SH="$HERE/install_scheduler.sh"; export AIDLOCK_SCHED_SH
AIDLOCK_REAL_PYTHON="$(command -v python3)"; export AIDLOCK_REAL_PYTHON
# fixture preconditions, fail LOUD: the real interpreter must resolve (the shims exec it
# for every non-aid-lock python call), and the injection anchor must be UNIQUE in the
# scheduler (a second occurrence would patch the wrong heredoc).
assert "aro_t3_aidlock_fixture_real_python_resolves" "1" "$(python3 -c 'import os,sys;p=os.environ.get("AIDLOCK_REAL_PYTHON","");print(1 if p and os.path.isfile(p) else 0)' 2>/dev/null)"
assert "aro_t3_aidlock_fixture_anchor_unique" "1" "$(grep -cF 'import errno, fcntl, json, os, uuid' "$AIDLOCK_SCHED_SH")"
mkdir -p "$ROOT/bin-aidlockopen" "$ROOT/bin-aidlockflock"
{ printf '#!%s\n' "$AIDLOCK_REAL_PYTHON"; cat <<'PY'
import os, sys
REAL = os.environ.get("AIDLOCK_REAL_PYTHON", "")
if not REAL or not os.path.isfile(REAL):
    sys.stderr.write("AIDLOCK fixture: real python not resolvable\n"); sys.exit(97)
if not (os.environ.get("AID_LOCK") and os.environ.get("INTENT_IN")):
    os.execv(REAL, [REAL] + sys.argv[1:])   # any other python call: pure passthrough
SCHED = os.environ.get("AIDLOCK_SCHED_SH", "")
try:
    src = open(SCHED).read()
except OSError:
    sys.stderr.write("AIDLOCK fixture: cannot read scheduler script\n"); sys.exit(97)
anchor = "import errno, fcntl, json, os, uuid\n"
if src.count(anchor) != 1:
    sys.stderr.write("AIDLOCK fixture: anchor missing/not unique in install_scheduler.sh\n"); sys.exit(99)
start = src.index(anchor) + len(anchor)
end = src.index("\nPY\n", start)
inject = """\
import errno as _errno, os as _os
_real_open = _os.open
def _patched_open(*a, **k):
    if _os.environ.get('AIDLOCK_FAIL_OPEN') == '1':
        raise OSError(_errno.EACCES, 'Permission denied')
    return _real_open(*a, **k)
_os.open = _patched_open
"""
prog = anchor + inject + src[start:end]   # patch BEFORE the body: the real classifiers run
exec(compile(prog, SCHED, "exec"), {"__name__": "__main__"})
PY
} > "$ROOT/bin-aidlockopen/python3"
{ printf '#!%s\n' "$AIDLOCK_REAL_PYTHON"; cat <<'PY'
import os, sys
REAL = os.environ.get("AIDLOCK_REAL_PYTHON", "")
if not REAL or not os.path.isfile(REAL):
    sys.stderr.write("AIDLOCK fixture: real python not resolvable\n"); sys.exit(97)
if not (os.environ.get("AID_LOCK") and os.environ.get("INTENT_IN")):
    os.execv(REAL, [REAL] + sys.argv[1:])   # any other python call: pure passthrough
SCHED = os.environ.get("AIDLOCK_SCHED_SH", "")
try:
    src = open(SCHED).read()
except OSError:
    sys.stderr.write("AIDLOCK fixture: cannot read scheduler script\n"); sys.exit(97)
anchor = "import errno, fcntl, json, os, uuid\n"
if src.count(anchor) != 1:
    sys.stderr.write("AIDLOCK fixture: anchor missing/not unique in install_scheduler.sh\n"); sys.exit(99)
start = src.index(anchor) + len(anchor)
end = src.index("\nPY\n", start)
inject = """\
import errno as _errno, fcntl as _fcntl, os as _os
_real_flock = _fcntl.flock
def _patched_flock(*a, **k):
    if _os.environ.get('AIDLOCK_FAIL_FLOCK') == '1':
        raise OSError(_errno.ENOLCK, 'No locks available')
    return _real_flock(*a, **k)
_fcntl.flock = _patched_flock
"""
prog = anchor + inject + src[start:end]   # patch BEFORE the body: the real classifiers run
exec(compile(prog, SCHED, "exec"), {"__name__": "__main__"})
PY
} > "$ROOT/bin-aidlockflock/python3"
chmod +x "$ROOT/bin-aidlockopen/python3" "$ROOT/bin-aidlockflock/python3"
EACCES_N="$(python3 -c 'import errno;print(errno.EACCES)')"
ENOLCK_N="$(python3 -c 'import errno;print(errno.ENOLCK)')"
# (8a) os.open fault (EACCES-class) -> lockopen: -> explicit lock-fault FATAL, rc 2
AIDLOCK_FAIL_OPEN=1 PATH="$ROOT/bin-aidlockopen:$PATH" INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.2 INSTALL_BUDGET_SECS=2 \
  "$BASH" "$HERE/install_scheduler.sh" "$ROOT/aro-t3-bind/served" > "$ROOT/aro-t3-lockopen.out" 2>&1; T3RC=$?
assert "aro_t3_sched_lockopen_failclosed_rc" 2 "$T3RC" "$(cat "$ROOT/aro-t3-lockopen.out")"
assert_contains "aro_t3_sched_lockopen_line" "FATAL: intent attempt-id lock fault on $AID_LOCK (errno $EACCES_N)" "$(cat "$ROOT/aro-t3-lockopen.out")"
assert "aro_t3_sched_lockopen_not_held" "0" "$(grep -c 'another scheduler holds' "$ROOT/aro-t3-lockopen.out")"
# (8b) flock fault OUTSIDE the contention tuple (ENOLCK-class) -> lockflock: -> explicit FATAL, rc 2
AIDLOCK_FAIL_FLOCK=1 PATH="$ROOT/bin-aidlockflock:$PATH" INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.2 INSTALL_BUDGET_SECS=2 \
  "$BASH" "$HERE/install_scheduler.sh" "$ROOT/aro-t3-bind/served" > "$ROOT/aro-t3-lockflock.out" 2>&1; T3RC=$?
assert "aro_t3_sched_lockflock_failclosed_rc" 2 "$T3RC" "$(cat "$ROOT/aro-t3-lockflock.out")"
assert_contains "aro_t3_sched_lockflock_line" "FATAL: intent attempt-id lock fault on $AID_LOCK (errno $ENOLCK_N)" "$(cat "$ROOT/aro-t3-lockflock.out")"
assert "aro_t3_sched_lockflock_not_held" "0" "$(grep -c 'another scheduler holds' "$ROOT/aro-t3-lockflock.out")"
# BOTH fault legs must leave the intent attempt_id UNTOUCHED (fail-closed BEFORE write-back).
AFTER_FAULT_AID=$(python3 -c 'import json,sys;print(str(json.load(open(sys.argv[1])).get("attempt_id","")))' "$ROOT/aro-t3-bind/served/install_intent.json" 2>/dev/null)
[ -n "$AFTER_FAULT_AID" ] || AFTER_FAULT_AID="__MISSING__"
assert "aro_t3_sched_lockfaults_intent_untouched" "$BEFORE_AID" "$AFTER_FAULT_AID"
# (8c) knob-free control (normal PATH, no AIDLOCK_FAIL_*): the normal single-flight path,
# rc 0, the fresh receipt carries the SAME surviving attempt_id — the shims are inert
# without their knobs and the fault legs ran against an otherwise-healthy section.
INSTALL_TEST_MODE=1 INSTALL_ATTEMPTS=1 INSTALL_POLL_SECS=0.2 INSTALL_BUDGET_SECS=2 \
  "$BASH" "$HERE/install_scheduler.sh" "$ROOT/aro-t3-bind/served" > "$ROOT/aro-t3-run6.out" 2>&1; RUN6RC=$?
CONTROL_AID=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("attempt_id",""))' "$ROOT/aro-t3-bind/served/install_receipt.json" 2>/dev/null)
[ -n "$CONTROL_AID" ] || CONTROL_AID="__MISSING__"
assert "aro_t3_sched_aidlock_control_rc" 0 "$RUN6RC" "$(tail -n 1 "$ROOT/aro-t3-run6.out")"
assert "aro_t3_sched_aidlock_control_reuses_surviving_id" "$BEFORE_AID" "$CONTROL_AID" "run6=$(tail -n 1 "$ROOT/aro-t3-run6.out")"

# ============================== canon-fix: canonical campaign identity ==============================
# Contract (aro_canon_fix.md): ONE canonical id per served dir, resolved ONCE — the served
# CAMPAIGN_ID pin when present/non-empty, else the served CAMPAIGN_CHAT_ID pin; NO literal
# 'aro' fallback anywhere; ambient ARO_CAMPAIGN_ID is never read. Consumers (all must agree):
# identity gate (campaign_env), CRON_NAME_PREFIX (`aro-<CANON>-`), the cron prompt text, the
# ownership-stamp comparison and the delete-by-prefix cron cleanup.
#
# canon_canon_env: append canonical-id pins to THIS fixture's served env file (served channel
# only — the controller never trusts ambient identity env, mirroring pin_install_test_mode).
# (r3 H-2: CRON_NAME_PREFIX_RETURN deleted — the marker content is written by the CONTROLLER
# now; the test-side per-cell self-write that consumed this variable made H-1 vacuous.)
canon_canon_env() {  # canon_canon_env [CAMPAIGN_ID] — always pins CAMPAIGN_CHAT_ID; adds CAMPAIGN_ID when arg non-empty
  printf "CAMPAIGN_CHAT_ID='%s'\n" "${1:-}" >> "$S/campaign-chat.env"
  [ -z "${2:-}" ] || printf "CAMPAIGN_ID='%s'\n" "$2" >> "$S/campaign-chat.env"
}
# canon_11fake <hermes-script-name> <own-id> <sibling-id>: writes a cron-listing fake hermes
# whose listing carries the FIRED own 11:01 one-shot (`aro-<own>-return-1101`, schedule 2h in
# the past — forces the removal+re-arm leg) plus a SIBLING campaign's job with a FUTURE
# schedule (`aro-<sibling>-return-1101`). Records every cron remove/create invocation.
canon_11fake() {  # canon_11fake <bin-name> <own-id> <sibling-id>
  local own="$2" sib="$3"
  PAST_WHEN=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=2)).isoformat())')
  FUT_WHEN=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=3)).isoformat())')
  fake_cron_body "$1" \
    '[["a4f3ce91b2d8","aro-'"$own"'-return-1101","'"$PAST_WHEN"'"],["9c01bb47e5a2","aro-'"$sib"'-return-1101","'"$FUT_WHEN"'"]]' \
    "" "" ""
}
# cron-host-fix (aro t4): fake-hermes builders gain a HOST mode reproducing the real table
# surface (`cron list` = 2-space records + indented Name/Schedule/Next run lines; `--json`
# exits rc 2 usage) NEXT TO the old --json mode — BOTH must stay green. fake_cron_body
# writes ONE script that serves both surfaces; HOST_FAKE_JSON=1 (test-side local) flips the
# builder to emit the rc-2-usage host dialect instead.
fake_cron_body() {  # fake_cron_body <bin-name> <jobs-json-literal> <flag-file-stub> <create-side-effect> <remove-side-effect>
  local bname="$1" jobs="$2" flagstub="$3" createfx="$4" removefx="$5"
  if [ "${HOST_FAKE_JSON:-}" = "1" ]; then
    cat > "$BIN/$bname" <<CH
#!/bin/bash
CALLS="$ROOT/canon-calls"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list --json"*)
    echo "usage: hermes [-h] [--version] [-z PROMPT] [--provider PROVIDER] [-t TOOLSETS] [--resume SESSION] [--cli] [--dev]" >&2
    exit 2;;
  *"cron list"*)
    HOST_FAKE_JOBS='$jobs' python3 -c '
import os, json
print("|  Scheduled Jobs (profile: default)")
for j in json.loads(os.environ["HOST_FAKE_JOBS"]):
    jid, name, sched = j[0], j[1], j[2]
    jid = (jid * 12)[:12]   # cron-host-fix r2 M-1: HOST-mode fidelity = the documented 12-hex id surface (matches the hand-rolled chf fakes; the old 2-char ids exercised an opener the strict parser could never match)
    print("  %s [active]" % jid)
    print("    Name:      %s" % name)
    print("    Schedule:  %s" % sched)
    print("    Next run:  2026-12-18T11:01:00+01:00")
';;
  *"cron create"*) $createfx printf '{"result": "created"}\n'; exit 0;;
  *"cron remove"*) $removefx printf '{"result": "removed"}\n'; exit 0;;
  *) echo "FATAL: unexpected hermes call: \$*" >&2; exit 2;;
esac
CH
  else
    cat > "$BIN/$bname" <<CF
#!/bin/bash
CALLS="$ROOT/canon-calls"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list"*)
    HOST_FAKE_JOBS='$jobs' python3 -c '
import os, json
jobs = [{"id": j[0], "name": j[1], "schedule": j[2]} for j in json.loads(os.environ["HOST_FAKE_JOBS"])]
print(json.dumps({"result": {"jobs": jobs}}))
'
    exit 0;;
  *"cron create"*) $createfx printf '{"result": "created"}\n'; exit 0;;
  *"cron remove"*) $removefx printf '{"result": "removed"}\n'; exit 0;;
  *) echo "FATAL: unexpected hermes call: \$*" >&2; exit 2;;
esac
CF
  fi
  chmod +x "$BIN/$bname"
}
# canon-cron cell: FIRED own one-shot + SIBLING job present -> identity ok, sibling NEVER
# listed/touched (own prefix filter), own job removed by id, re-arm re-recorded; prompt
# carries the campaign's OWN canonical id.
canon_cron_cell() {  # canon_cron_cell <tag> <chat-pin> <campaign-pin-or-empty> <stamp-campaign> — STATE campaign.id seeded from the pin, else the chat pin (r2)
  local tag="$1" chatp="$2" cid="$3" stamp="$4"
  recon_reset
  INSTR=$(instr_for "canon-$tag")
  new_fixture "" ""
  if [ -n "$cid" ]; then seed_state_lifecycle executing "$cid"; else seed_state_lifecycle executing "$chatp"; fi
  pin_install_test_mode
  canon_canon_env "$chatp" "$cid"
  printf '{"campaign_id": "%s", "created_at": "2026-12-16T00:00:00Z"}' "$stamp" > "$S/ownership_stamp.json"
  local ownid; [ -n "$cid" ] && ownid="$cid" || ownid="$chatp"
  canon_11fake "hermes-$tag" "$ownid" beta
  printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-$tag" >> "$S/campaign-chat.env"
  rm -f "$ROOT/canon-calls" "$S/.cron_1101_armed"
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
    FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
    SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/canon-$tag.out" 2>&1; RC=$?
  assert "canon_${tag}_rc" 0 "$RC" "$(tail -n 3 "$ROOT/canon-$tag.out")"
  assert_contains "canon_${tag}_identity_ok" "IDENTITY: ok (session surface" "$(cat "$ROOT/canon-$tag.out")"
  assert_contains "canon_${tag}_fired_removed" "fired/expired 11:01 one-shot removed — re-arming" "$(cat "$ROOT/canon-$tag.out")"
  assert_contains "canon_${tag}_rearm_testmode" "test mode: arm recorded in served marker only" "$(cat "$ROOT/canon-$tag.out")"
  assert "canon_${tag}_no_sibling_remove" "0" "$(grep -c 'cron remove 9c01bb47e5a2' "$ROOT/canon-calls" 2>/dev/null)" "the sibling beta job must never be listed for removal (own-prefix filter)"   # M-1: grep -c prints 0 regardless; `|| echo 0` appended a second 0 (double-print, never equal). r2 M-1: the seed ids are 12-hex now (HOST-surface fidelity; the old `jf`/`js` seeds never matched the strict hex opener).
  assert "canon_${tag}_remove_own_only" "1" "$(grep -c 'cron remove' "$ROOT/canon-calls" 2>/dev/null)" "exactly ONE removal: own fired one-shot only"   # M-1: same double-print idiom removed
  # H-2 (r3): assert the CONTROLLER-written marker. reconcile_cron_state's test-mode branch
  # records the canonical name it stands for (r3: printf '%s' "$want11"), so the cell-level
  # marker assertions below read the controller's own output — never overwrite the marker
  # after the run (the r2 self-write made canon_{alpha,beta,legacy}_calls_own_name vacuous:
  # a regression recording a legacy aro-aro- name would have passed silently). The live
  # cron create --name leg stays proven by cell (c7).
}
# (c1) ALPHA: CAMPAIGN_ID=alpha pin — prefix `aro-alpha-`, own stamp matches, sibling beta
# job untouched; NO produced name/prompt/prefix carries the literal standalone id `aro`.
# H-1 (r2): under INSTALL_TEST_MODE the re-arm records the served marker WITHOUT a
# `cron create` call, and the fired one-shot is removed by JOB ID — so the calls log can
# never carry the own NAME. What the surface guarantees is asserted instead: (a) the test-mode
# marker was recorded for THIS campaign's canonical name (marker content pins the want11
# name `aro-alpha-return-1101`), and (b) the removal targeted a JOB ID resolved from the
# own-prefix listing (`cron remove a4f3ce91b2d8` = the own fixture job; the sibling `9c01bb47e5a2` is never
# removed — canon_${tag}_no_sibling_remove). The live `cron create --name` leg is proven
# separately by the non-test-mode cell (c7) below.
canon_cron_cell alpha test-chat alpha alpha
canon_calls=$(cat "$ROOT/canon-calls" 2>/dev/null)
assert_contains "canon_alpha_calls_own_name" "aro-alpha-return-1101" "$(cat "$S/.cron_1101_armed" 2>/dev/null)" "the CONTROLLER-written test-mode re-arm marker records THIS campaign's canonical one-shot name (H-1/H-2 r3: written by reconcile_cron_state, never by this test)"
case "$canon_calls" in *'aro-beta'*|*'aro-aro'*) FAIL=$((FAIL+1)); echo "FAIL canon_alpha_no_foreign_literal: calls carry a foreign/legacy id — $canon_calls";; *) PASS=$((PASS+1)); echo "PASS canon_alpha_no_foreign_literal";; esac
grep -v '^IDENTITY' "$ROOT/canon-alpha.out" | grep -Eq '(^|[^A-Za-z0-9_-])aro([^A-Za-z0-9_-]|$)' \
  && { FAIL=$((FAIL+1)); echo "FAIL canon_alpha_no_standalone_aro: output carries the literal standalone id 'aro' — $(grep -En '(^|[^A-Za-z0-9_-])aro([^A-Za-z0-9_-]|$)' "$ROOT/canon-alpha.out" | head -3)"; } \
  || { PASS=$((PASS+1)); echo "PASS canon_alpha_no_standalone_aro"; }

# (c2) BETA: CAMPAIGN_ID=beta — the alpha-named sibling job is NOT touched; own prefix differs.
canon_cron_cell beta test-chat beta beta
canon_calls=$(cat "$ROOT/canon-calls" 2>/dev/null)
case "$canon_calls" in *'aro-alpha'*) FAIL=$((FAIL+1)); echo "FAIL canon_beta_no_alpha_touch: beta cleanup touched an alpha-named job — $canon_calls";; *) PASS=$((PASS+1)); echo "PASS canon_beta_no_alpha_touch";; esac
assert_contains "canon_beta_calls_own_name" "aro-beta-return-1101" "$(cat "$S/.cron_1101_armed" 2>/dev/null)" "the CONTROLLER-written marker records beta's own canonical one-shot name (H-1/H-2 r3)"

# (c3) LEGACY: NO CAMPAIGN_ID pin — canonical id falls back to CAMPAIGN_CHAT_ID: cron prefix
# `aro-test-chat-`, no FATAL, no 'aro' literal anywhere in the produced names.
canon_cron_cell legacy test-chat "" test-chat
canon_calls=$(cat "$ROOT/canon-calls" 2>/dev/null)
assert_contains "canon_legacy_calls_own_name" "aro-test-chat-return-1101" "$(cat "$S/.cron_1101_armed" 2>/dev/null)" "the CONTROLLER-written marker records the chat-id fallback canonical name (H-1/H-2 r3)"
case "$canon_calls" in *'aro-aro'*|*'aro-alpha'*|*'aro-beta'*) FAIL=$((FAIL+1)); echo "FAIL canon_legacy_no_literal: legacy fallback produced a literal/foreign id — $canon_calls";; *) PASS=$((PASS+1)); echo "PASS canon_legacy_no_literal";; esac
case "$(cat "$ROOT/canon-legacy.out")" in *FATAL*) FAIL=$((FAIL+1)); echo "FAIL canon_legacy_no_fatal: legacy run emitted FATAL — $(tail -n 3 "$ROOT/canon-legacy.out")";; *) PASS=$((PASS+1)); echo "PASS canon_legacy_no_fatal";; esac

# (c1h–c3h, cron-host-fix) The SAME canon matrix re-run with the fake in HOST mode (plain-table
# listing + `--json` rc 2 usage): the once-per-invocation feature-detect arms the table
# fallback, the survey/classifier/migration consume the normalized shape unchanged, and all
# canon asserts must stay green — proving BOTH fake surfaces are supported.
HOST_FAKE_JSON=1 canon_cron_cell alpha-host test-chat alpha alpha
HOST_FAKE_JSON=1 canon_cron_cell beta-host test-chat beta beta
HOST_FAKE_JSON=1 canon_cron_cell legacy-host test-chat "" test-chat
HOST_FAKE_JSON=""   # knob reset: the canon cells below keep the old --json fake mode (M1 invariant class)

# (c4) MISMATCH (H-2, r2): alpha env vs ownership stamp `campaign: beta` -> the cron-surface
# identity gate REFUSES (exit 2), no send, no writes (loop row untouched, no cron arm marker,
# no hermes call). The stamp-vs-CANON_ID comparison lives ONLY in identity_gate's cron branch
# (the session branch never reads the stamp), so the cell runs RECONCILE_SURFACE=cron with NO
# session env (a cron wake must not carry HERMES_SESSION_*).
recon_reset
INSTR=$(instr_for canon-mismatch)
new_fixture "" ""
seed_state_lifecycle executing alpha
pin_install_test_mode
canon_canon_env test-chat alpha
printf '{"campaign_id": "beta", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
canon_11fake hermes-mismatch alpha beta
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-mismatch" >> "$S/campaign-chat.env"
rm -f "$ROOT/canon-calls" "$S/.cron_1101_armed"
ROW_BEFORE=$(sqlite3 "$FXSTATE" "SELECT key||'='||value FROM state_meta ORDER BY key;")
env RECONCILE_SURFACE=cron FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  "$CC" "$S" reconcile cron "$INSTR" 1m > "$ROOT/canon-mismatch.out" 2>&1; RC=$?
assert "canon_mismatch_rc" 2 "$RC" "$(cat "$ROOT/canon-mismatch.out")"
assert_contains "canon_mismatch_refused_line" "REFUSED: cron stamp campaign id beta != alpha" "$(cat "$ROOT/canon-mismatch.out")"
assert "canon_mismatch_no_send" "1" "$(send_logged "$S/send_ledger.jsonl")" "no send attempt may be logged on identity refusal"
ROW_AFTER=$(sqlite3 "$FXSTATE" "SELECT key||'='||value FROM state_meta ORDER BY key;")
assert "canon_mismatch_db_untouched" "$ROW_BEFORE" "$ROW_AFTER" "zero durable writes on identity refusal"
assert "canon_mismatch_no_arm_marker" "0" "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "no cron arm on a refused identity (marker ABSENT)"
assert "canon_mismatch_no_cron_calls" "0" "$([ -f "$ROOT/canon-calls" ] && { wc -l < "$ROOT/canon-calls" | tr -d ' '; } || echo 0)" "identity refusal runs BEFORE any cron mutation (M-2: existence-guarded count — the calls file is never created on this path)"

# (c5) PREFIX SPACING negative: the fixture fake carries `aro-alphax-return-1101` (a SUPERSTRING
# name); the own-prefix filter (`aro-alpha-`) must NOT classify it as own — the fired-one-shot
# removal must never fire against it.
recon_reset
INSTR=$(instr_for canon-spacing)
new_fixture "" ""
seed_state_lifecycle executing alpha
pin_install_test_mode
canon_canon_env test-chat alpha
printf '{"campaign_id": "alpha", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
PAST_WHEN=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=2)).isoformat())')
cat > "$BIN/hermes-spacing" <<CS
#!/bin/bash
CALLS="$ROOT/canon-calls"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list"*)
    printf '{"result": {"jobs": [{"id": "6e0d4b83f259", "name": "aro-alphax-return-1101", "schedule": "$PAST_WHEN"}]}}\n'
    exit 0;;
  *"cron remove"*) printf '{"result": "removed"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
CS
chmod +x "$BIN/hermes-spacing"
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-spacing" >> "$S/campaign-chat.env"
rm -f "$ROOT/canon-calls" "$S/.cron_1101_armed"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/canon-spacing.out" 2>&1; RC=$?
assert "canon_spacing_rc" 0 "$RC" "$(tail -n 3 "$ROOT/canon-spacing.out")"
assert "canon_spacing_no_superstring_remove" "0" "$(grep -c 'cron remove' "$ROOT/canon-calls" 2>/dev/null)" "a superstring name (aro-alphax-) is a FOREIGN job — exact-name matching must never remove it"   # M-1: double-print idiom removed
assert "canon_spacing_not_present_line_present" "0" "$(grep -c '11:01 return one-shot present' "$ROOT/canon-spacing.out")" "the superstring job must not count as the own 11:01 one-shot"

# (c6) AMBIENT-NEGATIVE: ambient ARO_CAMPAIGN_ID=beta (env, outside the served file) must NOT
# steer identity or the cron prefix for an alpha-pinned fixture — RED on af9c7e8 (beta stamp +
# ambient beta PASSED while the served pin said alpha; prefix collided as aro-aro-).
recon_reset
INSTR=$(instr_for canon-ambient)
new_fixture "" ""
seed_state_lifecycle executing alpha
pin_install_test_mode
canon_canon_env test-chat alpha
printf '{"campaign_id": "alpha", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
canon_11fake hermes-ambient alpha beta
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-ambient" >> "$S/campaign-chat.env"
rm -f "$ROOT/canon-calls" "$S/.cron_1101_armed"
env ARO_CAMPAIGN_ID=beta RECONCILE_SURFACE=session HERMES_SESSION_CHAT_ID=test-chat HERMES_SESSION_ID=local-abc \
  FK_NODE_LOG="" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/canon-ambient.out" 2>&1; RC=$?
assert "canon_ambient_rc" 0 "$RC" "$(tail -n 3 "$ROOT/canon-ambient.out")"
assert_contains "canon_ambient_identity_ok" "IDENTITY: ok (session surface" "$(cat "$ROOT/canon-ambient.out")"
canon_calls=$(cat "$ROOT/canon-calls" 2>/dev/null)
assert_contains "canon_ambient_calls_own_name" "aro-alpha-return-1101" "$(cat "$S/.cron_1101_armed" 2>/dev/null)" "ambient ARO_CAMPAIGN_ID must never steer the cron prefix (H-1: the CONTROLLER-written marker records the canonical name)"

# (c7) H-1 (r2): LIVE arm leg WITHOUT INSTALL_TEST_MODE — `cron create --name
# aro-alpha-return-1101` IS invoked and logged, proving the canonical NAME reaches the cron
# surface (the test-mode cells above assert the marker/name resolution instead). The served
# env carries NO INSTALL_TEST_MODE pin here.
recon_reset
INSTR=$(instr_for canon-livename)
new_fixture "" ""
seed_state_lifecycle executing alpha
canon_canon_env test-chat alpha
printf '{"campaign_id": "alpha", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
PAST_WHEN=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=2)).isoformat())')
FUT_WHEN=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=3)).isoformat())')
cat > "$BIN/hermes-livename" <<CL
#!/bin/bash
CALLS="$ROOT/canon-calls"
ARMED="$ROOT/canon-live-armed"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list"*)
    if [ -f "\$ARMED" ]; then
      printf '{"result": {"jobs": [{"id": "c77d2e10a934", "name": "aro-alpha-return-1101", "schedule": "$FUT_WHEN"}]}}\n'
    else
      printf '{"result": {"jobs": [{"id": "a4f3ce91b2d8", "name": "aro-alpha-return-1101", "schedule": "$PAST_WHEN"}, {"id": "9c01bb47e5a2", "name": "aro-beta-return-1101", "schedule": "$FUT_WHEN"}]}}\n'
    fi
    exit 0;;
  *"cron remove"*) printf '{"result": "removed"}\n'; exit 0;;
  *"cron create"*) : > "\$ARMED"; printf '{"result": "created"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
CL
chmod +x "$BIN/hermes-livename"
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-livename" >> "$S/campaign-chat.env"
rm -f "$ROOT/canon-calls" "$ROOT/canon-live-armed" "$S/.cron_1101_armed"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/canon-livename.out" 2>&1; RC=$?
assert "canon_livename_rc" 0 "$RC" "$(tail -n 3 "$ROOT/canon-livename.out")"
assert_contains "canon_livename_create_name_arg" "cron create --name aro-alpha-return-1101" "$(cat "$ROOT/canon-calls" 2>/dev/null)" "the LIVE arm carries THIS campaign's canonical one-shot name to the cron surface (H-1: non-test-mode leg)"
assert_contains "canon_livename_confirmed_line" "11:01 return one-shot ARMED + installation confirmed" "$(cat "$ROOT/canon-livename.out")"
assert "canon_livename_create_once" "1" "$(grep -c 'cron create' "$ROOT/canon-calls" 2>/dev/null)" "exactly one live cron create"
case "$(cat "$ROOT/canon-calls" 2>/dev/null)" in *'aro-beta'*) FAIL=$((FAIL+1)); echo "FAIL canon_livename_no_foreign_name: create carries a foreign campaign name";; *) PASS=$((PASS+1)); echo "PASS canon_livename_no_foreign_name";; esac

# (m3-legacy, M-3 r2): LEGACY MIGRATION — a NO-CAMPAIGN_ID dir whose listing carries the old
# ambient-regime one-shot `aro-aro-return-1101` (FIRED) plus a foreign alpha job:
# - the fired LEGACY one-shot is recognised as this campaign's own (MIGRATION note) and removed
#   by JOB ID through the NORMAL fired/expired leg, then re-armed under the NEW canonical name;
# - the foreign `aro-alpha-*` job is never touched;
# - the MIGRATION note is written once (marker file), not duplicated on the next run.
recon_reset
INSTR=$(instr_for canon-m3legacy)
new_fixture "" ""
seed_state_lifecycle executing test-chat   # legacy regime: canonical id = chat-id fallback
pin_install_test_mode
canon_canon_env test-chat ""            # NO CAMPAIGN_ID pin — the legacy regime
printf '{"campaign_id": "aro", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"   # old-regime stamp
# LOW (ocr r2 delta, self-containment): define the cell's OWN timestamps — the r2 heredoc
# consumed c7's locals (~40 lines upstream), so a reorder/split of c7 silently emptied the
# schedules here and the fired classifier flipped the legacy job to FUTURE far from the cause.
PAST_WHEN=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=2)).isoformat())')
FUT_WHEN=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=3)).isoformat())')
cat > "$BIN/hermes-m3legacy" <<CM
#!/bin/bash
CALLS="$ROOT/canon-calls"
FLAG="$ROOT/canon-m3-removed"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list"*)
    if [ -f "\$FLAG" ]; then
      # r3 (ocr r2 delta): the SECOND run's listing KEEPS a legacy job (relisted as FUTURE —
      # a fired one-shot would be removed again and the calls log would grow). With the job
      # still listed, note suppression on run 2 is attributable to the MARKER alone: the
      # un-gated r2 emission would have re-printed the note here.
      printf '{"result": {"jobs": [{"id": "8f2e5c94a361", "name": "aro-alpha-return-1101", "schedule": "$FUT_WHEN"}, {"id": "b35a6d07c872", "name": "aro-aro-return-1101", "schedule": "$FUT_WHEN"}]}}\n'
    else
      printf '{"result": {"jobs": [{"id": "b35a6d07c872", "name": "aro-aro-return-1101", "schedule": "$PAST_WHEN"}, {"id": "8f2e5c94a361", "name": "aro-alpha-return-1101", "schedule": "$FUT_WHEN"}]}}\n'
    fi
    exit 0;;
  *"cron remove"*) : > "\$FLAG"; printf '{"result": "removed"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
CM
chmod +x "$BIN/hermes-m3legacy"
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-m3legacy" >> "$S/campaign-chat.env"
rm -f "$ROOT/canon-calls" "$ROOT/canon-m3-removed" "$S/.cron_legacy_migration_noted" "$S/.cron_1101_armed"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/canon-m3legacy.out" 2>&1; RC=$?
assert "canon_m3legacy_rc" 0 "$RC" "$(tail -n 3 "$ROOT/canon-m3legacy.out")"
assert_contains "canon_m3legacy_migration_note" "MIGRATION: legacy-prefix one-shot recognised" "$(cat "$ROOT/canon-m3legacy.out")"
assert "canon_m3legacy_fired_removed_by_id" "1" "$(grep -c 'cron remove b35a6d07c872' "$ROOT/canon-calls" 2>/dev/null)" "the FIRED legacy one-shot is removed by its own job id through the normal fired leg"
assert "canon_m3legacy_foreign_alpha_untouched" "0" "$(grep -c 'cron remove 8f2e5c94a361' "$ROOT/canon-calls" 2>/dev/null)" "the alpha-named job stays FOREIGN even in a no-pin dir — never removed"
assert_contains "canon_m3legacy_rearm_new_name" "test mode: arm recorded in served marker only" "$(cat "$ROOT/canon-m3legacy.out")"
assert "canon_m3legacy_note_lines" "1" "$(grep -c 'MIGRATION: legacy-prefix one-shot recognised' "$ROOT/canon-m3legacy.out")" "exactly ONE MIGRATION note line on the first run"
# second run (marker present): the MIGRATION note must NOT be re-logged (one-time semantics)
rm -f "$ROOT/canon-calls"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/canon-m3legacy2.out" 2>&1; RC2=$?
assert "canon_m3legacy_second_rc" 0 "$RC2" "$(tail -n 3 "$ROOT/canon-m3legacy2.out")"
# r3 H-1: with the legacy job STILL listed on run 2 (now FUTURE), the fired leg must NOT
# remove anything — the one-shot-present early-return keeps the FUTURE job standing.
assert "canon_m3legacy_second_no_remove" "0" "$(CHF_N=$(grep -c 'cron remove' "$ROOT/canon-calls" 2>/dev/null); echo "${CHF_N:-0}")" "a FUTURE legacy one-shot on run 2 stands untouched — no removal on the marker-present pass"
# r3 H-2/M-3: run 2 classified the relisted legacy job PRESENT (FUTURE) -> early return ->
# no NEW re-arm; the marker still holds run 1's controller-written canonical name.
assert_contains "canon_m3legacy_second_marker_name" "aro-test-chat-return-1101" "$(cat "$S/.cron_1101_armed" 2>/dev/null)" "the re-arm marker carries the CONTROLLER-written canonical name (H-2 r3: no test-side write anywhere in this cell)"
assert "canon_m3legacy_note_once_only" "0" "$(CHF_N=$(grep -c 'MIGRATION: legacy-prefix one-shot recognised' "$ROOT/canon-m3legacy2.out" 2>/dev/null); echo "${CHF_N:-0}")" "the MIGRATION note is logged ONCE per served dir — the legacy job REMAINS LISTED on run 2, so suppression here is attributable to the marker alone"
assert "canon_m3legacy_marker_file_json" "0" "$(python3 -c 'import json,sys
try:
    d = json.load(open(sys.argv[1]))
    print(0 if d.get("legacy_prefix") == "aro-aro-" and d.get("canonical_id") == "test-chat" else 1)
except Exception:
    print(1)' "$S/.cron_legacy_migration_noted" 2>/dev/null)" "the migration marker records the legacy prefix and the canonical id as JSON"

# (chf-h1, cron-host-fix H1) HOST-TABLE SURVEY: the fake serves the REAL host `cron list`
# table (records `  <12-hex> [active]` + indented Name/Schedule/Next run lines; `--json`
# = rc 2 usage error). The survey must parse it into the canonical three-field rows:
# the FIRED canonical own one-shot (ISO schedule) is removed by id, the FOREIGN alpha job
# and the LEGACY `aro-aro-` one-shot (cron-expression schedule, unparsable by the fired
# classifier) stand untouched; the test-mode arm records the canonical name. Repro shape of
# the coordinator's 22:52 CET finding: on the pre-fix controller the same listing FAULTs
# ("list parse: FAULT", rc 2 usage swallowed) and the arm is never confirmed.
recon_reset
INSTR=$(instr_for cronhosttable)
new_fixture "" ""
seed_state_lifecycle executing test-chat   # no CAMPAIGN_ID pin: the legacy aro-aro- job is recognisable, proving mixed listings parse
pin_install_test_mode
canon_canon_env test-chat ""
printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
cat > "$BIN/hermes-hosttable" <<HT
#!/bin/bash
CALLS="$ROOT/chf-calls"
FLAG="$ROOT/chf-removed"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list --json"*)
    echo "usage: hermes [-h] [--version] [-z PROMPT] [--provider PROVIDER] [-t TOOLSETS] [--resume SESSION] [--cli] [--dev]" >&2
    exit 2;;
  *"cron list"*)
    if [ -f "\$FLAG" ]; then
      printf '  9f9f9f9f9f9f [active]\n    Name:      someone-elses-job\n    Schedule:  0 9 * * *\n    Next run:  2026-12-21T09:00:00+01:00\n\n  e0e0e0e0e0e0 [active]\n    Name:      aro-aro-return-1101\n    Schedule:  1 11 18 12 *\n    Next run:  2026-12-18T11:01:00+01:00\n'
    else
      printf '  b4b4b4b4b4b4 [active]\n    Name:      aro-test-chat-return-1101\n    Schedule:  2026-01-01T20:00:00+00:00\n    Next run:  None\n\n  9f9f9f9f9f9f [active]\n    Name:      someone-elses-job\n    Schedule:  0 9 * * *\n    Next run:  2026-12-21T09:00:00+01:00\n\n  e0e0e0e0e0e0 [active]\n    Name:      aro-aro-return-1101\n    Schedule:  1 11 18 12 *\n    Next run:  2026-12-18T11:01:00+01:00\n'
    fi
    exit 0;;
  *"cron remove"*) : > "\$FLAG"; printf '{"result": "removed"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
HT
chmod +x "$BIN/hermes-hosttable"
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-hosttable" >> "$S/campaign-chat.env"
rm -f "$ROOT/chf-calls" "$ROOT/chf-removed" "$S/.cron_1101_armed" "$S/.cron_legacy_migration_noted"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/chf-h1.out" 2>&1; RC=$?
assert "chf_h1_rc" 0 "$RC" "$(tail -n 3 "$ROOT/chf-h1.out")"
assert_contains "chf_h1_list_parse_ok" "list parse: ok" "$(cat "$ROOT/chf-h1.out")" "the HOST-table listing must parse ok — the pre-fix controller FAULTs here (22:52 CET live repro)"
assert_contains "chf_h1_fired_removed_by_id" "fired/expired 11:01 one-shot removed — re-arming" "$(cat "$ROOT/chf-h1.out")" "the FIRED canonical one-shot (ISO schedule from the table) classifies past and is removed by id"
assert "chf_h1_removed_exact_own" "1" "$(CHF_N=$(grep -c 'cron remove b4b4b4b4b4b4' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "removal targets the canonical own job id exactly once (12-hex HOST-surface id, M-1 fidelity)"
assert "chf_h1_foreign_untouched" "0" "$(CHF_N=$(grep -c 'cron remove 9f9f9f9f9f9f' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "the foreign alpha-class job is never listed for mutation (F4)"
assert "chf_h1_legacy_future_untouched" "0" "$(CHF_N=$(grep -c 'cron remove e0e0e0e0e0e0' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "the FUTURE legacy one-shot stands untouched (cron-expression schedule classifies fail-safe PRESENT)"
assert_contains "chf_h1_arm_marker_name" "aro-test-chat-return-1101" "$(cat "$S/.cron_1101_armed" 2>/dev/null)" "the test-mode arm records the canonical name after the HOST-table parse"
# r2 H-2 (repro: OCR 4794): the probe runs BEFORE the removal leg can flip the fake's state:
# after the reconcile run above the fake serves the POST-removal table (the removal handler
# touches $FLAG), so the pre-removal needle exists only when the flag is CLEARED first — the
# former unconditional probe read the wrong branch and could never pass.
rm -f "$ROOT/chf-removed"
assert_contains "chf_h1_table_render_shape" "Name:      aro-test-chat-return-1101" "$("$BIN/hermes-hosttable" cron list)" "the fake renders the real host table shape (record line + indented Name lines)"

# (chf-h2, cron-host-fix H2) PROBE ONCE PER INVOCATION: reconcile_cron_state feature-detects
# the cron surface EXACTLY once at entry (hermes_cron_surface in the MAIN shell — the listing
# helpers run inside $( ) subshells and cannot carry the cache). The run above performs
# ONE detect (`cron list --json` probe) + N table listings; with ~4 own/legacy listings in
# this leg the probe count must stay EXACTLY 1 — a per-poll probe would re-fire rc 2 usage
# probes on every poll (test-side twin of the brief's "no repeated probe" acceptance).
assert "chf_h2_probe_exactly_once" "1" "$(CHF_N=$(grep -c 'cron list --json' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "the --json feature-detect probe fires EXACTLY once per controller invocation (LIVE FACT A: the probe is stderr-silent, so the table fallback is the PRIMARY surface on this host)"
# r2 M-1 (repro: OCR 4803): count PURE-table lines (`cron list$` — never matches the probe
# line itself), explicit 0 fallbacks (no `|| echo 0` double-zero), comparison via awk
# (robust against a missing/empty ledger file).
CHF_PROBE_N=$(grep -c 'cron list --json' "$ROOT/chf-calls" 2>/dev/null); CHF_PROBE_N=${CHF_PROBE_N:-0}
CHF_TABLE_N=$(grep -c 'cron list$' "$ROOT/chf-calls" 2>/dev/null); CHF_TABLE_N=${CHF_TABLE_N:-0}
assert "chf_h2_table_listings_present" "1" "$(awk -v a="$CHF_PROBE_N" -v b="$CHF_TABLE_N" 'BEGIN { print (b > a) ? 1 : 0 }')" "the fallback table listings outnumber the single probe — the table surface carries every poll"

# (chf-h3, cron-host-fix H3) LIVE ARM under HOST mode (no INSTALL_TEST_MODE): listing starts
# without the own one-shot -> `cron create` fires with the HOST-supported flag set, the
# confirm listing renders the new one-shot FUTURE from the table, verdict = "ARMED +
# installation confirmed". Harness-side twin of the c7 json-mode proof.
recon_reset
INSTR=$(instr_for cronhostarm)
new_fixture "" ""
seed_state_lifecycle executing test-chat
canon_canon_env test-chat ""
printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
cat > "$BIN/hermes-hostarm" <<HA
#!/bin/bash
CALLS="$ROOT/chf-calls"
ARMED="$ROOT/chf-armed"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list --json"*)
    echo "usage: hermes [-h] [--version] [-z PROMPT] [--provider PROVIDER] [-t TOOLSETS] [--resume SESSION] [--cli] [--dev]" >&2
    exit 2;;
  *"cron list"*)
    if [ -f "\$ARMED" ]; then
      printf '  d1d1d1d1d1d1 [active]\n    Name:      aro-test-chat-return-1101\n    Schedule:  30 5 19 12 *\n    Next run:  2026-12-19T05:30:00+01:00\n'
    else
      printf '  9f9f9f9f9f9f [active]\n    Name:      someone-elses-job\n    Schedule:  0 9 * * *\n    Next run:  2026-12-21T09:00:00+01:00\n'
    fi
    exit 0;;
  *"cron create"*) : > "\$ARMED"; printf '{"result": "created"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
HA
chmod +x "$BIN/hermes-hostarm"
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-hostarm" >> "$S/campaign-chat.env"
rm -f "$ROOT/chf-calls" "$ROOT/chf-armed" "$S/.cron_1101_armed" "$S/.cron_legacy_migration_noted"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/chf-h3.out" 2>&1; RC=$?
assert "chf_h3_rc" 0 "$RC" "$(tail -n 3 "$ROOT/chf-h3.out")"
assert_contains "chf_h3_armed_confirmed_line" "11:01 return one-shot ARMED + installation confirmed" "$(cat "$ROOT/chf-h3.out")" "the HOST-table confirm listing must classify the new one-shot PRESENT — the json-only controller prints arm FAILED/UNCONFIRMED here"
assert "chf_h3_created_once" "1" "$(CHF_N=$(grep -c 'cron create' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "the live arm fires exactly one cron create"
assert "chf_h3_create_host_flags" "1" "$(CHF_N=$(grep -c 'cron create --name aro-test-chat-return-1101 --timezone Europe/Warsaw --deliver' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "the create invocation carries ONLY host-supported flags for a ONCE schedule (name/timezone/deliver — LIVE FACT C 18.12: the host REJECTS --grace-minutes for 'once' kind, so the flag must be absent)"
# r3 LIVE FACT B (11:01 delivery failure): 'local' is NOT a valid deliver target on this host
# — the arm must create the deliver target in the `platform:<chat_id>` form, never bare/local.
assert "chf_h3_deliver_origin_form" "1" "$(CHF_N=$(grep -c -- '--deliver origin' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "deliver target is origin - captured at create from the session env pair (HERMES_SESSION_PLATFORM + HERMES_SESSION_CHAT_ID), the proven working wake form (LIVE FACTS B/D: platform: is metasyntax that never delivers, repro jobs a3821eb7a8de/26fdbe2b9c25)"
assert "chf_h3_deliver_never_local_or_platform" "0" "$(CHF_N=$(grep -cE -- '--deliver (local|platform:)' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "no bare/local or metasyntax platform: deliver target is ever created"
assert "chf_h3_probe_once_here_too" "1" "$(CHF_N=$(grep -c 'cron list --json' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "the live-arm path probes the json surface exactly once as well"

# (chf-h4..h6, cron-host-fix r2 M-1) NEGATIVE HOST-mode legs: the fail-closed FAULT verdicts
# the table fallback must produce — each with NO arm (no marker write, no cron create) and
# rc 0 (the cron leg is fail-soft by contract: the fault is the verdict, not an abort).
chf_host_negative() {  # chf_host_negative <tag> <listing-render-fragment|@EMPTY|@DEAD> — one fixture, one reconcile, FAULT-class asserts
  local tag="$1" render="$2"
  recon_reset
  INSTR=$(instr_for "chfhostneg-$tag")
  new_fixture "" ""
  seed_state_lifecycle executing test-chat
  pin_install_test_mode
  canon_canon_env test-chat ""
  printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
  printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
  cat > "$BIN/hermes-chfneg-$tag" <<NG
#!/bin/bash
CALLS="$ROOT/chf-calls"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list --json"*)
    echo "usage: hermes [-h] [--version] [-z PROMPT] [--provider PROVIDER] [-t TOOLSETS] [--resume SESSION] [--cli] [--dev]" >&2
    exit 2;;
  *"cron list"*)
$( [ "$render" = "@EMPTY" ] && printf '    exit 0;;\n' || { [ "$render" = "@DEAD" ] && printf '    echo "hermes: cron list backend unavailable" >&2\n    exit 7;;\n' || printf '    cat <<"TBL"\n%s\nTBL\n    ;;\n' "$render"; } )
  *) echo "FATAL: unexpected hermes call: \$*" >&2; exit 2;;
esac
NG
  chmod +x "$BIN/hermes-chfneg-$tag"
  bash -n "$BIN/hermes-chfneg-$tag" || { echo "FATAL: fake hermes-chfneg-$tag fails to parse (heredoc generator broken)"; exit 2; }
  printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-chfneg-$tag" >> "$S/campaign-chat.env"
  rm -f "$ROOT/chf-calls" "$S/.cron_1101_armed" "$S/.cron_legacy_migration_noted"
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
    FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
    SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/chf-$tag.out" 2>&1; RC=$?
  assert "chf_${tag}_rc" 0 "$RC" "$(tail -n 3 "$ROOT/chf-$tag.out")"
  # r3 H-2/M-3: the legs assert their FAULT CLASS — the verdict line names format drift vs
  # surface failure, so each negative leg pins its own class (malform/drift = class 1,
  # dead listing surface = class 2). On the r2 controller both printed the same generic line
  # (the dead class case), so this pair was unprovable.
  case "$render" in
    @DEAD) local wantcls="SURFACE FAULT (listing fetch failed)";;
    *)     local wantcls="PARSE FAULT (format drift)";;
  esac
  assert_contains "chf_${tag}_fault_class" "$wantcls" "$(cat "$ROOT/chf-$tag.out")"
  assert_contains "chf_${tag}_fault_verdict" "cron listing" "$(cat "$ROOT/chf-$tag.out")"
  assert "chf_${tag}_no_arm" "0" "$(CHF_N=$(grep -c 'test mode: arm recorded' "$ROOT/chf-$tag.out" 2>/dev/null); echo "${CHF_N:-0}")" "the FAULT verdict must SKIP the 11:01 arm (fail-closed survey)"
  assert "chf_${tag}_no_create" "0" "$(CHF_N=$(grep -c 'cron create' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "no cron create on a FAULTed survey"
  assert "chf_${tag}_no_marker" "1" "$([ -f "$S/.cron_1101_armed" ] && echo 0 || echo 1)" "the served arm marker must stay ABSENT"
}

# (chf-h4) MALFORMED LISTING: a record line with NO indented Name/Schedule lines — the
# strict parser yields an id-only record (empty name) → field-drift FAULT. On the pre-r2
# controller the same table parses "fine" and the arm proceeds blind.
chf_host_negative malform '  b4b4b4b4b4b4 [active]
Name:      aro-test-chat-return-1101
Schedule:  2026-01-01T20:00:00+00:00'

# (chf-h5) FORMAT DRIFT: uppercase-hex ids + a status token the strict opener never accepts
# (real-drift repro class from the coordinator finding: "uppercase hex ids, new status token").
chf_host_negative drift '  B4B4B4B4B4B4 [waiting]
    Name:      aro-test-chat-return-1101
    Schedule:  2026-01-01T20:00:00+00:00
    Next run:  None'

# (chf-h6) DEAD LISTING SURFACE: plain `cron list` itself fails (rc 7, usage on stderr) —
# the survey must FAULT, never serve the empty masquerade to the arm.
chf_host_negative dead '@DEAD'

# (chf-h6b) EMPTY LISTING (negative-adjacent CONTROL): a clean, empty table is legitimate —
# NO FAULT, the standard absent-arm path proceeds (marker recorded in test mode). This pins
# the boundary the h4-h6 FAULTs depend on: empty is not drift.
recon_reset
INSTR=$(instr_for chfhostneg-empty)
new_fixture "" ""
seed_state_lifecycle executing test-chat
pin_install_test_mode
canon_canon_env test-chat ""
printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
cat > "$BIN/hermes-chfneg-empty" <<NE
#!/bin/bash
CALLS="$ROOT/chf-calls"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list --json"*)
    echo "usage: hermes [-h] [--version] [-z PROMPT] [--provider PROVIDER] [-t TOOLSETS] [--resume SESSION] [--cli] [--dev]" >&2
    exit 2;;
  *"cron list"*)
    printf '|  Scheduled Jobs (profile: default)\n'
    exit 0;;
  *"cron create"*) printf '{"result": "created"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
NE
chmod +x "$BIN/hermes-chfneg-empty"
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-chfneg-empty" >> "$S/campaign-chat.env"
rm -f "$ROOT/chf-calls" "$S/.cron_1101_armed" "$S/.cron_legacy_migration_noted"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/chf-empty.out" 2>&1; RC=$?
assert "chf_empty_rc" 0 "$RC" "$(tail -n 3 "$ROOT/chf-empty.out")"
assert_contains "chf_empty_clean_parse" "list parse: ok" "$(cat "$ROOT/chf-empty.out")"
assert_contains "chf_empty_testmode_arm" "test mode: arm recorded in served marker only" "$(cat "$ROOT/chf-empty.out")"

# (chf-leak-arm, MEDIUM r2) ARM-PATH NO-LEAK leg: a LIVE arm reconcile (no INSTALL_TEST_MODE —
# create + confirm both fire, like the chf-h3 leg) must leave NO owned chf-list-rc.* record in
# its sandbox. Pre-fix, the arm-confirm listing (cron_arm_confirm at the reconcile tail) was a
# POST-sweep fetch: the r3b sweep exempts this run's own $$ key, so the confirm's freshly
# published class record survived the leg — the asymmetry the coordinator fence caught at
# 4caaf67 (chf_rca_record_published expected 0 got 1). The controller now runs
# rc_clear_after_fetch (parse_rc_clear) after every post-fetch exit, so the owned count is 0.
# PID-known wrapper (M-2 pattern): exec preserves the wrapper's pid, so every fetch record of
# this run lands at "$sandbox/chf-list-rc.<that-pid>" — a pre-fix controller ends the run with
# exactly that file present (count 1), a fixed one with none (count 0). Leg-start -newer guard
# makes the count immune to records from earlier runs sharing the sandbox dir.
CHF_LEAK_SB="$(mktemp -d "$ROOT/chf-leak-sandbox.XXXXXXXX")" || { echo "FATAL: chf-leak sandbox mktemp failed"; exit 2; }
CHF_LEAK_T0="$(mktemp)"; touch "$CHF_LEAK_T0"   # leg-start marker for the -newer count
recon_reset
INSTR=$(instr_for chfleakarm)
new_fixture "" ""
seed_state_lifecycle executing test-chat
canon_canon_env test-chat ""
printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
cat > "$BIN/hermes-chfleakarm" <<LK
#!/bin/bash
CALLS="$ROOT/chf-calls"
ARMED="$ROOT/chf-armed"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list --json"*)
    echo "usage: hermes [-h] [--version] [-z PROMPT] [--provider PROVIDER] [-t TOOLSETS] [--resume SESSION] [--cli] [--dev]" >&2
    exit 2;;
  *"cron list"*)
    if [ -f "\$ARMED" ]; then
      printf '  d1d1d1d1d1d1 [active]\n    Name:      aro-test-chat-return-1101\n    Schedule:  30 5 19 12 *\n    Next run:  2026-12-19T05:30:00+01:00\n'
    else
      printf '  9f9f9f9f9f9f [active]\n    Name:      someone-elses-job\n    Schedule:  0 9 * * *\n    Next run:  2026-12-21T09:00:00+01:00\n'
    fi
    exit 0;;
  *"cron create"*) : > "\$ARMED"; printf '{"result": "created"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
LK
chmod +x "$BIN/hermes-chfleakarm"
bash -n "$BIN/hermes-chfleakarm" || { echo "FATAL: fake hermes-chfleakarm fails to parse"; exit 2; }
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-chfleakarm" >> "$S/campaign-chat.env"
rm -f "$ROOT/chf-calls" "$ROOT/chf-armed" "$S/.cron_1101_armed" "$S/.cron_legacy_migration_noted"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env bash -c 'export TMPDIR="$5"
echo $$ > "$4"
exec "$2" "$3" reconcile session "$1" 1m' _ "$INSTR" "$CC" "$S" "$CHF_LEAK_SB/chf-leak.pid" "$CHF_LEAK_SB" > "$ROOT/chf-leak-arm.out" 2>&1; RC=$?
assert "chf_leak_arm_rc" 0 "$RC" "$(tail -n 3 "$ROOT/chf-leak-arm.out")"
assert_contains "chf_leak_arm_confirmed" "11:01 return one-shot ARMED + installation confirmed" "$(cat "$ROOT/chf-leak-arm.out")" "the leg exercised the LIVE arm path (create + confirm fired, no INSTALL_TEST_MODE) — the no-leak claim below is about the arm reconcile"
assert "chf_leak_arm_created_once" "1" "$(CHF_N=$(grep -c 'cron create' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "exactly one cron create — the arm/confirm tail (the post-sweep fetch the fix clears) really ran"
CHF_LEAK_N=$(find "$CHF_LEAK_SB" -maxdepth 1 -name 'chf-list-rc.*' -user "$(id -u)" -newer "$CHF_LEAK_T0" 2>/dev/null | wc -l | tr -d ' ')
assert "chf_leak_arm_record_published" "0" "${CHF_LEAK_N:-0}" "MEDIUM r2 NO-LEAK: a live arm-path reconcile must leave NO owned chf-list-rc.* record in its sandbox (pre-fix: the arm-confirm listing is a POST-sweep fetch — the sweep exempts this run's \$\$ key, so the confirm's class record survived; count>0 = leak)"
rm -f "$CHF_LEAK_T0" 2>/dev/null || true
rm -rf "$CHF_LEAK_SB" 2>/dev/null || true

# (chf-rc-a, r3c M-2a) HEALTHY-HOST RECORD PATH (r3b M coverage): with chf-list-rc.* records
# PLANTED in the controller's CHF_RC_DIR — one STALE (touched to 2001: a dead-run leak) and
# one FRESH (a concurrent healthy run's younger-mtime record) — a healthy verdict run must
# parse clean, arm, sweep EXACTLY the stale leak, and publish its own $$-keyed class record
# (content 0). A foreign-OWNED planted record (chown via root/sudo when available) must be
# ignored by the read gate AND stand through the uid-filtered sweep.
# MEDIUM M-1 (test-only): the plants AND the controller run below target a PER-RUN mktemp
# SANDBOX instead of the real shared ${TMPDIR:-/tmp} (573 stale records at fix time; a
# concurrent controller between plant and assert shifted the sweep counts — 98 vs 6
# observed). The controller resolves CHF_RC_DIR from its INHERITED TMPDIR
# (campaign_controller.sh:571; the served env file never touches TMPDIR on this path), so
# the wrapper exports TMPDIR=$CHF_SANDBOX for the invocation and EVERY record write lands
# in the sandbox; the leg removes the sandbox WHOLE (rm -rf) and the suite's own EXIT trap
# removes $ROOT (the sandbox's parent) even on interrupt — a killed run leaves at most one
# sandbox that nothing reads. NO fixed record name is ever created in a shared dir.
CHF_SANDBOX="$(mktemp -d "$ROOT/chf-rc-sandbox.XXXXXXXX")" || { echo "FATAL: chf-rc sandbox mktemp failed"; exit 2; }
CHF_RCDIR="$CHF_SANDBOX"
CHF_RCDIR_PHYS="$(cd "$CHF_SANDBOX" 2>/dev/null && pwd -P)"   # find must be handed the PHYSICAL path (the /tmp-symlink lesson, r3b M)
CHF_REALDIR="$(cd "${TMPDIR:-/tmp}" 2>/dev/null && pwd -P)"
CHF_RCA_T0="$(mktemp)"; touch "$CHF_RCA_T0"   # leg-start marker for the real-dir isolation assert below
CHF_MYUID="$(id -u)"
: > "$CHF_RCDIR/chf-list-rc.rcastale"; touch -t 200101010000 "$CHF_RCDIR/chf-list-rc.rcastale" 2>/dev/null || true
: > "$CHF_RCDIR/chf-list-rc.rcafresh"; touch -t 203101010000 "$CHF_RCDIR/chf-list-rc.rcafresh" 2>/dev/null || true   # FUTURE mtime: the sweep's cutoff is THIS process's start, so only a YOUNGER record models a live concurrent run (a pre-start file is a leak by definition and must sweep)
CHF_ROOT_OK=0
[ "$(id -u)" = "0" ] && CHF_ROOT_OK=1
if [ "$CHF_ROOT_OK" = "0" ] && command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then CHF_ROOT_OK=1; fi
if [ "$CHF_ROOT_OK" = "1" ]; then
  printf '2\n' > "$CHF_RCDIR/chf-list-rc.rcafor"   # worst-case content: the class a hostile planter would want read
  touch -t 203101010001 "$CHF_RCDIR/chf-list-rc.rcafor" 2>/dev/null || { touch -d '2031-01-01 00:00:01' "$CHF_RCDIR/chf-list-rc.rcafor" 2>/dev/null || true; }   # FUTURE mtime: a hostile plant YOUNGER than the sweep cutoff (a live concurrent planter) must STAND — rootless (self-owned) this pins the -newermt spare; under root/sudo the chown below additionally pins the -user filter
  chown nobody "$CHF_RCDIR/chf-list-rc.rcafor" 2>/dev/null || sudo -n chown nobody "$CHF_RCDIR/chf-list-rc.rcafor" 2>/dev/null || CHF_ROOT_OK=0
fi
CHF_SCHED_QUIESCE() { pkill -HUP -f "install_scheduler.sh $ROOT" 2>/dev/null; sleep 2; }   # r2-fix: leftover detached schedulers from earlier legs tick with the REAL TMPDIR — a tick landing inside a realdir-isolation assert window shifts its count (run3 got 4). HUP them and let any in-flight controller settle (it self-clears its record) before the leg snapshots.
recon_reset
INSTR=$(instr_for chfrc-a)
new_fixture "" ""
seed_state_lifecycle executing test-chat
pin_install_test_mode
canon_canon_env test-chat ""
printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
cat > "$BIN/hermes-chfrc-a" <<RC
#!/bin/bash
CALLS="$ROOT/chf-calls"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list --json"*)
    echo "usage: hermes [-h] [--version] [-z PROMPT] [--provider PROVIDER] [-t TOOLSETS] [--resume SESSION] [--cli] [--dev]" >&2
    exit 2;;
  *"cron list"*)
    printf '  9f9f9f9f9f9f [active]\n    Name:      someone-elses-job\n    Schedule:  0 9 * * *\n    Next run:  2026-12-21T09:00:00+01:00\n'
    exit 0;;
  *"cron create"*) printf '{"result": "created"}\n'; exit 0;;
  *"cron remove"*) printf '{"result": "removed"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
RC
chmod +x "$BIN/hermes-chfrc-a"
bash -n "$BIN/hermes-chfrc-a" || { echo "FATAL: fake hermes-chfrc-a fails to parse"; exit 2; }
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-chfrc-a" >> "$S/campaign-chat.env"
rm -f "$ROOT/chf-calls" "$S/.cron_1101_armed" "$S/.cron_legacy_migration_noted"
# PID-KNOWN WRAPPER (M-2): bash -c records its own pid, then EXECs the controller — exec
# preserves the pid, so the controller's $$ equals the pidfile content and this leg (and
# the chf_rcpos_/chf_rcneg_ controls below) can address the EXACT
# "$CHF_RC_DIR/chf-list-rc.$$" targets parse_rc_class reads. TMPDIR is exported INSIDE the
# wrapper so the controller (post-exec) resolves CHF_RC_DIR to the sandbox.
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env bash -c 'export TMPDIR="$5"
echo $$ > "$4"
exec "$2" "$3" reconcile session "$1" 1m' _ "$INSTR" "$CC" "$S" "$CHF_SANDBOX/chf-rca.pid" "$CHF_SANDBOX" > "$ROOT/chf-rca.out" 2>&1; RC=$?
assert "chf_rca_rc" 0 "$RC" "$(tail -n 3 "$ROOT/chf-rca.out")"
assert_contains "chf_rca_clean_parse" "list parse: ok" "$(cat "$ROOT/chf-rca.out")" "a healthy listing with planted chf-list-rc.* records present must still parse ok (the record path never corrupts the verdict)"
assert_contains "chf_rca_testmode_arm" "test mode: arm recorded in served marker only" "$(cat "$ROOT/chf-rca.out")" "the healthy verdict arms through the record-path machinery"
assert "chf_rca_stale_swept" "0" "$([ -e "$CHF_RCDIR/chf-list-rc.rcastale" ] && echo 1 || echo 0)" "the stale owned leak (mtime << process start) must be swept by the r3b cleanup"
assert "chf_rca_fresh_stands" "1" "$([ -e "$CHF_RCDIR/chf-list-rc.rcafresh" ] && echo 1 || echo 0)" "a concurrent run's younger-mtime record must STAND (only dead-run leaks are swept)"
# chf_rca_record_published (r3c; MEDIUM r4 observability): a healthy run PUBLISHES its own
# class-0 record (chf_rc_write) and parse_rc_clear REMOVES it before the verdict probe
# (controller :1090) — the healthy path therefore leaves NO owned record, and publication
# itself is invisible on this leg. It is pinned by ASYMMETRY against the pre-planted STALE
# (mtime 2001 << the wrapper controller's CHF_RC_START) class-0 record: fetches STOMP
# chf-list-rc.$$ (chf_rc_write: rm -f + ln onto the $$ name), so ANY fetch this run would
# have DESTROYED the stale plant before parse_rc_clear deleted it. The plant surviving with
# content 0 PROVES zero fetch-record writes happened in this window — i.e. the healthy
# run's own publication-then-clear left nothing (a controller that stopped publishing-or-
# clearing, or one whose record write grew teeth and aborted the fetch, flips this to 1).
# (Direct read observability: chf_rcpos_read_applied below; the fault legs chf_h4-h6 pin
# the planted-record-read path end to end.)
CHF_OWN_ZERO=$(find "$CHF_RCDIR_PHYS" -maxdepth 1 -name 'chf-list-rc.*' -user "$CHF_MYUID" ! -name 'chf-list-rc.rcafresh' ! -name 'chf-list-rc.rcafor' -newer "$CHF_RCA_T0" -exec grep -l '^0$' {} + 2>/dev/null | wc -l | tr -d ' ')
assert "chf_rca_record_published" "0" "${CHF_OWN_ZERO:-0}" "published-then-cleaned contract, observable: the pre-planted STALE class-0 record must SURVIVE untouched (any fetch-record write stomps the \$\$ name, parse_rc_clear then deletes it) — count>0 means a record was written or left behind in the verdict window (a leak, or a stopped publication/clear)"
if [ "$CHF_ROOT_OK" = "1" ]; then
  assert "chf_rca_foreign_stands" "1" "$([ -e "$CHF_RCDIR/chf-list-rc.rcafor" ] && echo 1 || echo 0)" "the hostile planted record must STAND (root/sudo: foreign-OWNED, the sweep's -user filter never matches it; rootless: self-owned with a FUTURE mtime, spared by the -newermt cutoff); the verdict above stayed clean"
else
  SKIP=$((SKIP+1)); echo "SKIP chf_rca_foreign_stands: cannot chown to nobody without root/sudo (the foreign-UID variant of the hostile-plant leg needs it; the rootless future-mtime variant ran above)"
fi
# M-1 teardown + isolation proof: the REAL shared TMPDIR must be untouched — no
# chf-list-rc.* record appeared there during this leg (every write went to the sandbox),
# so a concurrent controller's counts can never shift this suite (nor vice versa). Then
# remove the sandbox WHOLE: rm -rf of the dir is the interrupt-safe cleanup (plants, the
# pidfile and anything the controller leaked vanish together; the future-mtime rcafresh
# plant would evade every sweep, so per-name rm is not enough).
CHF_REAL_LEAK=$(find "$CHF_REALDIR" -maxdepth 1 -name 'chf-list-rc.*' -newer "$CHF_RCA_T0" 2>/dev/null | wc -l | tr -d ' ')
assert "chf_rca_realdir_untouched" "0" "${CHF_REAL_LEAK:-0}" "M-1 isolation: the leg must plant and steer records ONLY inside its per-run sandbox — the REAL shared TMPDIR gains no chf-list-rc.* record during the leg"
rm -f "$CHF_RCA_T0" 2>/dev/null || true
rm -rf "$CHF_SANDBOX" 2>/dev/null || true
[ -e "$CHF_SANDBOX" ] || { PASS=$((PASS+1)); echo "PASS chf_rca_sandbox_removed"; } || { FAIL=$((FAIL+1)); echo "FAIL chf_rca_sandbox_removed: sandbox survived rm -rf"; }

# (chf-rc-b, r3c M-2b) ADVISORY-FAILURE record path: an UNWRITABLE CHF_RC_DIR (mode 555:
# cd/pwd -P succeed so the r3b physical-path resolution pins the controller to THIS dir,
# mktemp inside it fails) must NOT flip a healthy listing into a FAULT — the class record is
# pure telemetry (every failure mode || true), so parse stays ok, the verdict stays clean,
# and the 11:01 arm PROCEEDS. The dir gains NO record files (the write fails silently).
# Non-root operator: permission bits are enforced, the leg is real; under a root harness
# the 555 gate is unenforceable — SKIP, never a vacuous pass.
CHF_BADTMP="$ROOT/chf-rc-nowrite"
mkdir -p "$CHF_BADTMP"
chmod 555 "$CHF_BADTMP"
if [ "$(id -u)" = "0" ]; then
  SKIP=$((SKIP+1)); echo "SKIP chf_rcb_advisory_leg: a root harness ignores the 555 permission gate (the leg would be vacuous)"
else
  recon_reset
  INSTR=$(instr_for chfrc-b)
  new_fixture "" ""
  seed_state_lifecycle executing test-chat
  pin_install_test_mode
  canon_canon_env test-chat ""
  printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
  printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
  cat > "$BIN/hermes-chfrc-b" <<RB
#!/bin/bash
CALLS="$ROOT/chf-calls"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list --json"*)
    echo "usage: hermes [-h] [--version] [-z PROMPT] [--provider PROVIDER] [-t TOOLSETS] [--resume SESSION] [--cli] [--dev]" >&2
    exit 2;;
  *"cron list"*)
    printf '  9f9f9f9f9f9f [active]\n    Name:      someone-elses-job\n    Schedule:  0 9 * * *\n    Next run:  2026-12-21T09:00:00+01:00\n'
    exit 0;;
  *"cron create"*) printf '{"result": "created"}\n'; exit 0;;
  *"cron remove"*) printf '{"result": "removed"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
RB
  chmod +x "$BIN/hermes-chfrc-b"
  bash -n "$BIN/hermes-chfrc-b" || { echo "FATAL: fake hermes-chfrc-b fails to parse"; exit 2; }
  printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-chfrc-b" >> "$S/campaign-chat.env"
  printf "TMPDIR='%s'\n" "$CHF_BADTMP" >> "$S/campaign-chat.env"   # the served env pins CHF_RC_DIR to the unwritable dir (sourcing reassigns the exported TMPDIR)
  rm -f "$ROOT/chf-calls" "$S/.cron_1101_armed" "$S/.cron_legacy_migration_noted"
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
    FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
    SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/chf-rcb.out" 2>&1; RC=$?
  assert "chf_rcb_rc" 0 "$RC" "$(tail -n 3 "$ROOT/chf-rcb.out")"
  assert_contains "chf_rcb_clean_parse" "list parse: ok" "$(cat "$ROOT/chf-rcb.out")" "an unwritable CHF_RC_DIR must NOT flip a healthy listing into a FAULT (advisory record, || true everywhere)"
  assert "chf_rcb_no_fault" "0" "$(grep -c 'FAULT' "$ROOT/chf-rcb.out" 2>/dev/null)" "no FAULT verdict anywhere in the output"
  assert_contains "chf_rcb_testmode_arm" "test mode: arm recorded in served marker only" "$(cat "$ROOT/chf-rcb.out")" "the arm proceeds — the data path is unaffected by the record-write failure"
  assert "chf_rcb_no_create" "0" "$(CHF_N=$(grep -c 'cron create' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "no cron create on this healthy absent-arm path (test mode records the marker only)"
  CHF_RC_LEAK=$(find "$CHF_BADTMP" -maxdepth 1 -name 'chf-list-rc.*' 2>/dev/null | wc -l | tr -d ' ')
  assert "chf_rcb_dir_untouched" "0" "${CHF_RC_LEAK:-0}" "the unwritable record dir must gain NO record files (advisory write failed silently)"
fi
chmod 755 "$CHF_BADTMP" 2>/dev/null || true   # restore before suite cleanup (rm -rf needs the write bit on this dir)

# (chf-rc-pos/chf-rc-neg, MEDIUM M-2) NON-VACUOUS OWNERSHIP COVERAGE: the pre-MEDIUM suite
# never opened a PID-KEYED record through parse_rc_class's ownership gate
# (campaign_controller.sh:585: a present, NON-EMPTY record is consumed ONLY when
# chf_stat_uid == this uid) — every plant had a non-numeric name, so a chf_stat_uid
# regression to always-"?" passed the whole suite. BOTH controls make the controller's pid
# KNOWABLE (bash -c 'echo $$ > pid; exec "$CC" …' — exec preserves the pid) and plant at
# "$sandbox/chf-list-rc.<that-pid>".
#   r2-fix (MEDIUM r2; the 4caaf67 fence never saw any of this — its :5176 crash killed these
#   legs before they ran, and two original asserts were born-broken anyway):
#   (a) every wrapper invocation gets a FRESH pid — harness-side planting named run-N-1's pid
#       while run N opened chf-list-rc.<run-N-pid>, so pid-keyed asserts could never pass;
#       the plant therefore moves INSIDE the wrapper (after `echo $$`, before exec) and carries
#       the exec'd controller's OWN pid by construction;
#   (b) the class record CANNOT steer a session-surface verdict at all: reconcile_cron_state's
#       verdict window runs parse_rc_clear (controller :1095) BEFORE the probe fetch — any
#       $$-keyed plant is deleted by the controller itself before the verdict's own fetch can
#       read it (the probe's record is the only class ever consumed there, and this round's
#       leak-fix clears it at every exit). The READ seam is the CRON surface (m3-pin pattern:
#       no session env): own_cron_jobs ANNOUNCES the recovered class on STDERR
#       ("PARSE-SURFACE-FAULT"/"PARSE-FAULT", controller :704-707) from the gate-read record —
#       captured 2>&1, it is the direct observable of the ownership gate.
# The 555 write-gate arms INSIDE the wrapper (chmod LAST, before exec): while armed, the
# controller's record writes (mktemp) and clears (rm) fail silently (|| true) while
# cat/os.stat still READ — the rc-b observability asymmetry, never vacuous (a root harness
# ignores 555, hence SKIP like rc-b).
#   POSITIVE (chf_rcpos, r5 RESTORED — the MEDIUM-r2 retirement was resolved by the frozen
#   checks' in-wrapper plant, fc2 pattern): the pid-keyed plant is fabricated INSIDE the
#   wrapper at the exec'd controller's OWN pid (echo $$ -> plant -> chmod 555 -> exec), so
#   run 2 and run 3 (KEEP-2) address exactly the name parse_rc_class opens. The fake serves
#   a DRIFT table: the fetch's own class-1 record write fails against the 555 dir, so
#   parse_fault_class recovers the class from the PLANT (2) — the verdict must name a
#   SURFACE fault and FAIL-CLOSE (no arm, no cron create) on both gated runs, and the plant
#   must stand byte-identical. Kills the always-"?" mutation (record unread -> drift class
#   1 -> 'PARSE FAULT', arm proceeds).
#   NEGATIVE (chf_rcneg): plant the $$-record as a DANGLING SYMLINK (os.stat raises ->
#   chf_stat_uid returns "?") with hostile content only behind the link -> the gate must
#   treat the record as ABSENT: healthy verdict, arm proceeds, the sweep never cleans it.
#   Kills the dropped-ownership-check mutation (a gate trusting the unreadable plant would
#   FAULT this healthy run).
# MUTATION-KILLS (verified by probe at fix time, r4/r2):
#   chf_stat_uid -> always-?  => chf_h6's chf_dead_fault_class FAILS ('PARSE FAULT' announced
#   instead of SURFACE: the run's own record degrades to absent under the broken gate) AND
#   chf_rcpos_read_applied FAILS (the gated plant is unread -> 'PARSE FAULT' + arm proceeds).
#   gate drops the != uid check => chf_rcneg_verdict_clean FAILS (the dangling plant steers
#   the verdict); chf_rcneg_dangling_stands + chf_rcpos_record_stands pin that unreadable
#   records are never consumed NOR cleaned.
chf_rc_control() {  # chf_rc_control <pos|neg> — two-phase CRON-surface runs (pid discovered from run 1's OWN published record)
  local mode="$1"; local tag="chf-rc-$mode"   # r2-fix: ONE declaration per local — `local mode="$1" tag="chf-rc-$mode"` expands $mode BEFORE local assigns it, so under set -u the whole M-2 control leg aborted (4caaf67: "mode: unbound variable") and the controls never ran
  local sb rc K CHF_N
  sb="$(mktemp -d "$ROOT/$tag-sandbox.XXXXXXXX")" || { echo "FATAL: $tag sandbox mktemp failed"; exit 2; }
  recon_reset
  INSTR=$(instr_for "$tag")   # r2-fix: the rewrite dropped this — the leg inherited the PREVIOUS leg's instruction (chfrc-b) and its reconcile ran the wrong restore class
  # (m3-pin pattern) CRON surface: no session env may exist; the served stamp carries the id.
  new_fixture "" ""
  seed_state_lifecycle executing test-chat   # STATE pin + runtime_shas hash-pin (verify_hash_record refuses without the pin record)
  canon_canon_env test-chat ""
  pin_install_test_mode   # r5 restore: the neg leg's arm_proceeds/no_create asserts observe the TEST-MODE arm (served marker, no live cron create); the pos leg FAULTs before the testmode check — the pin is inert there
  printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
  printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
  if [ "$mode" = "neg" ]; then
    cat > "$BIN/hermes-$tag" <<RC
#!/bin/bash
CALLS="$ROOT/chf-calls"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list --json"*)
    echo "usage: hermes [-h] [--version] [-z PROMPT] [--provider PROVIDER] [-t TOOLSETS] [--resume SESSION] [--cli] [--dev]" >&2
    exit 2;;
  *"cron list"*)
    printf '|  Scheduled Jobs (profile: default)\n'
    exit 0;;
  *"cron create"*) printf '{"result": "created"}\n'; exit 0;;
  *"cron remove"*) printf '{"result": "removed"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
RC
  else
    # POS serves a DRIFT table (class-1 fetch): the fetch's OWN record write (mktemp) fails
    # against the 555 dir, so parse_fault_class recovers the class from the PLANT (2) — the
    # verdict must name it a SURFACE fault. (A healthy listing would never consult the
    # record: the class is read ONLY on a faulted fetch — probe-verified 23.12.)
    cat > "$BIN/hermes-$tag" <<RC
#!/bin/bash
CALLS="$ROOT/chf-calls"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list --json"*)
    echo "usage: hermes [-h] [--version] [-z PROMPT] [--provider PROVIDER] [-t TOOLSETS] [--resume SESSION] [--cli] [--dev]" >&2
    exit 2;;
  *"cron list"*)
    printf '  B4B4B4B4B4B4 [waiting]\n    Name:      aro-test-chat-return-1101\n    Schedule:  2026-01-01T20:00:00+00:00\n    Next run:  None\n'
    exit 0;;
  *"cron create"*) printf '{"result": "created"}\n'; exit 0;;
  *"cron remove"*) printf '{"result": "removed"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
RC
  fi
  chmod +x "$BIN/hermes-$tag"
  bash -n "$BIN/hermes-$tag" || { echo "FATAL: fake hermes-$tag fails to parse"; exit 2; }
  printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-$tag" >> "$S/campaign-chat.env"
  # --- RUN 1 (PID-NAME DISCOVERY, writable dir): the record NAME is keyed by the
  # controller's REAL $$, which this sandbox FABRICATES across exec (t1 §A4 residual,
  # probe-verified 23.12: parse_rc_class opened chf-list-rc.<kernel-pid> while the wrapper's
  # `echo $$` had written a fabricated value) — so the harness must learn the name from a
  # process INSIDE the controller's own process tree: the fake hermes snapshots every
  # chf-list-rc.* name it can see in ITS TMPDIR (== the sandbox) on every listing call; the
  # survey/probe fetches publish the record under the real $$ between those calls. Discovery
  # is also the ESTABLISHMENT run for the verdict asserts below.
  python3 - "$BIN/hermes-$tag" "$sb/discovered" <<'P'
import sys
p, disc = sys.argv[1], sys.argv[2]
src = open(p).read()
# anchor on the POST-EXPANSION fake text: the heredoc delimiter is UNQUOTED (<<RC), so the
# harness-written file carries the EXPANDED $ROOT path and literal-ized \$* -> "$*"; the
# static seam is the calls-ledger line as the fake actually runs.
needle = "printf '%s\\n' \"$*\" >> \"$CALLS\"\n"
add = ("for _f in \"$TMPDIR\"/chf-list-rc.*; do [ -e \"$_f\" ] && "
       "printf '%s\\n' \"${_f##*/}\" >> " + repr(disc) + " 2>/dev/null; done\n")
assert needle in src, "fake template lacks CALLS anchor (unquoted-heredoc expansion drifted)"
open(p, "w").write(src.replace(needle, add, 1))
P
  bash -n "$BIN/hermes-$tag" || { echo "FATAL: fake hermes-$tag disc patch broke parse"; exit 2; }
  rm -f "$ROOT/chf-calls" "$sb/discovered" "$S/.cron_1101_armed" "$S/.cron_legacy_migration_noted"
  env RECONCILE_SURFACE=cron FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
    FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
    SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
    bash -c 'export TMPDIR="$4"
exec "$2" "$3" reconcile cron "$1" 1m' _ "$INSTR" "$CC" "$S" "$sb" > "$ROOT/$tag-1.out" 2>&1
  rc=$?
  K="$sb/$(tail -1 "$sb/discovered" 2>/dev/null)"
  # harness guard (FC6 d4aeb89 inventory — the runtime names are chf-rc-pos_harness / chf-rc-neg_harness)
  if [ "$rc" -ne 0 ] || [ ! -d "$sb" ] || [ ! -f "$sb/discovered" ] || [ ! -n "${K##*/}" ]; then
    FAIL=$((FAIL+1)); echo "FAIL ${tag}_harness: discovery rc=$rc record=[$K] — $(tail -n 3 "$ROOT/$tag-1.out")"
    rm -rf "$sb" 2>/dev/null || true
    return 0
  fi
  if [ "$(id -u)" = "0" ]; then
    SKIP=$((SKIP+1)); echo "SKIP ${tag}_*: a root harness ignores the 555 record-write gate (the controller would STOMP the planted \$\$-record; the control would be vacuous)"
    rm -rf "$sb" 2>/dev/null || true
    return 0
  fi
  rm -f "$ROOT/chf-calls" "$S/.cron_1101_armed" "$S/.cron_legacy_migration_noted"
  if [ "$mode" = "pos" ]; then
    # RUN 2 (PLANT + GATE, r5 restored): the pid-keyed plant is fabricated INSIDE the
    # wrapper at the exec'd controller's OWN pid — a cross-run plant is unaddressable in a
    # pid-fabricating sandbox, an in-wrapper plant is exact by construction (fc2 pattern,
    # operator-confirmed r5). Drift fake + 555 gate: the fetch's own class-1 record write
    # fails against the armed dir, so parse_fault_class recovers the class from the PLANT
    # (2) — the verdict must NAME a SURFACE fault and fail-close (no arm, no create).
    rm -f "$ROOT/chf-calls" "$S/.cron_1101_armed" "$S/.cron_legacy_migration_noted"
    FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
      FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
      SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
      bash -c 'export TMPDIR="$4"
printf "2" > "$4/chf-list-rc.$$"
printf "%s" "$$" > "$4/chf-rcpos.pid"
chmod 555 "$4"
exec "$2" "$3" reconcile cron "$1" 1m' _ "$INSTR" "$CC" "$S" "$sb" > "$ROOT/$tag-2.out" 2>&1
    rc=$?
    chmod 755 "$sb" 2>/dev/null || true
    assert "chf-rc-pos_rc" 0 "$rc" "$(tail -n 3 "$ROOT/$tag-2.out")"
    assert_contains "chf_rcpos_read_applied" "SURFACE FAULT (listing fetch failed)" "$(cat "$ROOT/$tag-2.out")" "M-2 POSITIVE (kills chf_stat_uid->always-?): the self-owned REAL-\$\$-keyed unreadable plant MUST be READ through the ownership gate — its class 2 must NAME the verdict a SURFACE fault (record unread -> the fetch's own drift class 1 would print 'PARSE FAULT' instead; the class record is consulted ONLY on a faulted fetch, so the fake serves a DRIFT listing)"
    assert "chf_rcpos_no_arm" "0" "$(CHF_N=$(grep -c 'test mode: arm recorded' "$ROOT/$tag-2.out" 2>/dev/null); echo "${CHF_N:-0}")" "the planted surface class must fail-close the survey (no 11:01 arm on a FAULT verdict)"
    assert "chf_rcpos_no_create" "0" "$(CHF_N=$(grep -c 'cron create' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "no cron create on a FAULTed survey"
    # KEEP-2: a SECOND gated run (fresh in-wrapper plant at ITS OWN pid) must reproduce the
    # fail-close — the gate never deletes a record it cannot trust; the controller's own
    # clears (parse_rc_clear, rc_clear_after_fetch) fail against the 555 dir like every
    # other write, so the plant stands byte-identical at the end of its own run.
    rm -f "$ROOT/chf-calls" "$S/.cron_1101_armed" "$S/.cron_legacy_migration_noted"
    FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
      FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
      SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
      bash -c 'export TMPDIR="$4"
printf "2" > "$4/chf-list-rc.$$"
printf "%s" "$$" > "$4/chf-rcpos.pid"
chmod 555 "$4"
exec "$2" "$3" reconcile cron "$1" 1m' _ "$INSTR" "$CC" "$S" "$sb" > "$ROOT/$tag-3.out" 2>&1
    rc=$?
    chmod 755 "$sb" 2>/dev/null || true
    assert "chf-rc-pos_keep2_rc" 0 "$rc" "$(tail -n 3 "$ROOT/$tag-3.out")"
    assert_contains "chf_rcpos_class_kept" "SURFACE FAULT (listing fetch failed)" "$(cat "$ROOT/$tag-3.out")" "KEEP-2: the planted class-2 record still STEERS the third run (read again through the gate; the armed 555 gate blocked every write/clear, including this round's rc_clear_after_fetch) — and it was never deleted by any sweep or clear"
    K="$sb/chf-list-rc.$(cat "$sb/chf-rcpos.pid" 2>/dev/null)"
    assert "chf_rcpos_record_stands" "1" "$([ "$(cat "$K" 2>/dev/null)" = "2" ] && echo 1 || echo 0)" "the run's OWN unreadable plant survives its run byte-identical (content 2, at the REAL \$\$ name captured from inside the wrapper): unreadable records are never cleaned NOR overwritten by the run that owns them"
    assert "chf_rcpos_no_create_keep2" "0" "$(CHF_N=$(grep -c 'cron create' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "the third run fail-closed on the plant again — no cron create"
  else
  # NEGATIVE plant (r5: fabricated INSIDE the wrapper — the pid-fabricating sandbox makes a
  # harness-side plant at the DISCOVERED run-1 name unaddressable for run 2): the exec'd
  # controller's OWN $$ record becomes a DANGLING SYMLINK behind the 555 gate (os.stat
  # raises -> chf_stat_uid '?'; the gate also blocks the run's own rm/ln publish, so the
  # plant STANDS all run). Hostile class lives ONLY behind the link.
  env RECONCILE_SURFACE=cron FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
    FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
    SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
    bash -c 'export TMPDIR="$4"
ln -sf /nonexistent/chf-hostile-target "$4/chf-list-rc.$$"
printf "%s" "$$" > "$4/chf-rcneg.pid"
chmod 555 "$4"
exec "$2" "$3" reconcile cron "$1" 1m' _ "$INSTR" "$CC" "$S" "$sb" > "$ROOT/$tag-2.out" 2>&1
  rc=$?
  chmod 755 "$sb" 2>/dev/null || true
  K="$sb/chf-list-rc.$(cat "$sb/chf-rcneg.pid" 2>/dev/null)"   # the plant name = run 2's OWN \$\$ key (in-wrapper fabrication), never run 1's
  assert "chf-rc-neg_rc" 0 "$rc" "$(tail -n 3 "$ROOT/$tag-2.out")"
  assert_contains "chf_rcneg_verdict_clean" "list parse: ok" "$(cat "$ROOT/$tag-2.out")" "M-2 NEGATIVE (no root; kills the dropped-ownership-check mutation): the \$\$-record is a DANGLING SYMLINK — os.stat raises, chf_stat_uid returns '?', the gate must treat the record as ABSENT: healthy verdict, the hostile class only reachable BEHIND the link is never applied (a gate that trusted the unreadable plant would FAULT this healthy run)"
  assert "chf_rcneg_arm_proceeds" "1" "$(CHF_N=$(grep -c 'test mode: arm recorded' "$ROOT/$tag-2.out" 2>/dev/null); echo "${CHF_N:-0}")" "the verdict is unaffected — the record path degrades to absent and the absent-arm path proceeds (test mode records the marker only)"
  assert "chf_rcneg_no_create" "0" "$(CHF_N=$(grep -c 'cron create' "$ROOT/chf-calls" 2>/dev/null); echo "${CHF_N:-0}")" "healthy arm path: no cron create (test mode records the marker only)"
  assert "chf_rcneg_dangling_stands" "1" "$([ -L "$K" ] && echo 1 || echo 0)" "the dangling plant must STAND the run (the 555 gate blocked the run's rm+ln publish; the sweep targets owned REGULAR leaks — a hostile unreadable plant is never cleaned nor consumed)"
  # read-path isolation control: the hostile class must be reachable ONLY via the \$\$-keyed
  # name (parse_rc_class opens chf-list-rc.\$\$ only). Fresh fixture, WRITABLE sandbox: the
  # controller publishes/clears its OWN \$\$-record normally; the planted non-\$\$ name must
  # never be opened.
  recon_reset
  INSTR=$(instr_for "$tag-iso")
  new_fixture "" ""
  seed_state_lifecycle executing test-chat
  canon_canon_env test-chat ""
  pin_install_test_mode   # r5: the isolation run's arm_proceeds observable is the TEST-MODE marker (same seam as the main neg run)
  printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
  printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
  printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-$tag" >> "$S/campaign-chat.env"
  printf '2\n' > "$sb/chf-list-rc.999999"
  rm -f "$ROOT/chf-calls" "$S/.cron_1101_armed" "$S/.cron_legacy_migration_noted"
  env RECONCILE_SURFACE=cron TMPDIR="$sb" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
    FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
    SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
    "$CC" "$S" reconcile cron "$INSTR" 1m > "$ROOT/$tag-3.out" 2>&1
  rc=$?
  assert "chf-rc-neg_isolated_rc" 0 "$rc" "$(tail -n 3 "$ROOT/$tag-3.out")"
  assert_contains "chf_rcneg_content_isolated" "list parse: ok" "$(cat "$ROOT/$tag-3.out")" "the hostile content at a NON-\$\$ name must never be read (parse_rc_class opens chf-list-rc.\$\$ only) — clean verdict with the plant beside the reader"
  assert "chf_rcneg_plant_survives_isolation" "1" "$([ "$(cat "$sb/chf-list-rc.999999" 2>/dev/null)" = "2" ] && echo 1 || echo 0)" "the planted non-\$\$ name stands untouched (never a sweep/clear target)"
  fi   # r5: closes the pos/neg branch (the pos form is restored, not early-returned)
  rm -rf "$sb" 2>/dev/null || true   # whole-sandbox teardown (M-1 pattern): plants + pidfile vanish together
}
chf_rc_control pos
chf_rc_control neg

# (m3-pin, M-3 r2): NEW-REGIME NEGATIVE — the SAME legacy listing against a CAMPAIGN_ID=alpha
# dir: NO legacy tolerance. The stamp "aro" REFUSES (exit 2) BEFORE any hermes call; even with
# a matching alpha stamp the `aro-aro-` job must not be recognised (no migration note, no
# removal) — CAMPAIGN_ID-bearing dirs get no legacy cleanup.
recon_reset
INSTR=$(instr_for canon-m3pin)
new_fixture "" ""
seed_state_lifecycle executing alpha
pin_install_test_mode
canon_canon_env test-chat alpha
printf '{"campaign_id": "aro", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"   # foreign legacy stamp
canon_11fake hermes-m3pin aro beta   # own "legacy" job named aro-aro-return-1101 must NOT be recognised here
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-m3pin" >> "$S/campaign-chat.env"
rm -f "$ROOT/canon-calls" "$S/.cron_legacy_migration_noted" "$S/.cron_1101_armed"
env RECONCILE_SURFACE=cron FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  "$CC" "$S" reconcile cron "$INSTR" 1m > "$ROOT/canon-m3pin.out" 2>&1; RC=$?
assert "canon_m3pin_stamp_refused_rc" 2 "$RC" "$(cat "$ROOT/canon-m3pin.out")"
assert_contains "canon_m3pin_stamp_refused_line" "REFUSED: cron stamp campaign id aro != alpha" "$(cat "$ROOT/canon-m3pin.out")"
assert "canon_m3pin_no_calls" "0" "$([ -f "$ROOT/canon-calls" ] && { wc -l < "$ROOT/canon-calls" | tr -d ' '; } || echo 0)" "the legacy-stamp refusal fires BEFORE any hermes call (M-2 guard)"
# same dir, MATCHING stamp: the aro-aro- job is still NOT this dir's job (no tolerance under a pin)
printf '{"campaign_id": "alpha", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
rm -f "$ROOT/canon-calls" "$S/.cron_legacy_migration_noted" "$S/.cron_1101_armed"
env RECONCILE_SURFACE=cron FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
  "$CC" "$S" reconcile cron "$INSTR" 1m > "$ROOT/canon-m3pinb.out" 2>&1; RC=$?
assert "canon_m3pinb_rc" 0 "$RC" "$(tail -n 3 "$ROOT/canon-m3pinb.out")"
assert "canon_m3pinb_no_migration" "0" "$(grep -c 'MIGRATION: legacy-prefix' "$ROOT/canon-m3pinb.out")" "a CAMPAIGN_ID-bearing dir gets NO legacy-prefix recognition"
assert "canon_m3pinb_no_remove" "0" "$(grep -c 'cron remove' "$ROOT/canon-calls" 2>/dev/null)" "the aro-aro- one-shot is foreign to a pinned dir — never listed for removal"
assert "canon_m3pinb_no_note_marker" "0" "$([ -f "$S/.cron_legacy_migration_noted" ] && echo 1 || echo 0)" "no migration marker written for a pinned dir"

echo
echo "== fixround2: defect 1 — explicit restore-interval derivation =="
# (fr2-d1a) ABSENT row WITHOUT history, defaulted tick arg (the live r2cb 21:57 repro):
# the arm must proceed with the approved 30m DEFAULT token — never the old
# "REFUSED: restore/replace interval '' unusable" exit-3 dead end.
recon_reset
INSTR=$(instr_for fr2absent)
new_fixture "" ""
seed_state_lifecycle executing
LOG="$ROOT/fr2-d1a"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 30m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" > "$ROOT/fr2-d1a.out" 2>&1; RC=$?
assert "fr2_absent_default_arm_rc" 0 "$RC" "$(cat "$ROOT/fr2-d1a.out")"
assert_contains "fr2_absent_default_arm_restored" "VERDICT: restored" "$(cat "$ROOT/fr2-d1a.out")"
assert "fr2_absent_default_arm_sent" 0 "$(send_logged "$LOG")"
assert_contains "fr2_absent_default_arm_30m" "/loop 30m Run the ACD watch-shift" "$(cat "$LOG")"
I_D1A=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.interval_seconds') FROM state_meta WHERE key='loop:local-abc';")
assert "fr2_absent_default_durable_1800" "1800.0" "$I_D1A"

# (fr2-d1b) CLEARED row WITH durable history -> arms with the DURABLE token (60s row -> 60s).
recon_reset
INSTR=$(instr_for fr2cleared)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"\", \"status\": \"cleared\", \"mode\": \"interval\", \"interval_seconds\": 60.0}'));"
LOG="$ROOT/fr2-d1b"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" > "$ROOT/fr2-d1b.out" 2>&1; RC=$?
assert "fr2_cleared_durable_arm_rc" 0 "$RC" "$(cat "$ROOT/fr2-d1b.out")"
assert_contains "fr2_cleared_durable_arm_verdict" "VERDICT: restored" "$(cat "$ROOT/fr2-d1b.out")"
assert_contains "fr2_cleared_durable_token" "/loop 60s Run the ACD watch-shift" "$(cat "$LOG")"

# (fr2-d1c) EXPLICIT VALID interval -> used verbatim on an absent row (P1 wins over P3).
recon_reset
INSTR=$(instr_for fr2expl)
new_fixture "" ""
seed_state_lifecycle executing
LOG="$ROOT/fr2-d1c"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 5m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 5m > "$ROOT/fr2-d1c.out" 2>&1; RC=$?
assert "fr2_explicit_valid_verbatim_rc" 0 "$RC" "$(cat "$ROOT/fr2-d1c.out")"
assert_contains "fr2_explicit_valid_verdict" "VERDICT: restored" "$(cat "$ROOT/fr2-d1c.out")"
assert_contains "fr2_explicit_valid_token" "/loop 5m Run the ACD watch-shift" "$(cat "$LOG")"

# (fr2-d1d) EXPLICIT INVALID interval -> refused fail-closed WITH the diagnostic, never
# silently defaulted; no send; durable row untouched.
recon_reset
INSTR=$(instr_for fr2inval)
new_fixture "" ""
seed_state_lifecycle executing
LOG="$ROOT/fr2-d1d"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" nonsense > "$ROOT/fr2-d1d.out" 2>&1; RC=$?
assert "fr2_explicit_invalid_refuse_rc" 3 "$RC" "$(cat "$ROOT/fr2-d1d.out")"
assert_contains "fr2_explicit_invalid_refuse_line" "REFUSED: unusable reconcile interval 'nonsense'" "$(cat "$ROOT/fr2-d1d.out")"
assert "fr2_explicit_invalid_no_send" 1 "$(send_logged "$LOG")"
I_D1D=$(sqlite3 "$FXSTATE" "SELECT count(*) FROM state_meta WHERE key='loop:local-abc';")
assert "fr2_explicit_invalid_row_absent" "0" "$I_D1D"

# (fr2-d1e) EXPLICIT below-minimum interval on an absent row -> same fail-closed refusal
# (an explicit arg is never rescued by the durable/default legs once invalid).
recon_reset
INSTR=$(instr_for fr2submin)
new_fixture "" ""
seed_state_lifecycle executing
LOG="$ROOT/fr2-d1e"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" 10s > "$ROOT/fr2-d1e.out" 2>&1; RC=$?
assert "fr2_submin_refuse_rc" 3 "$RC" "$(cat "$ROOT/fr2-d1e.out")"
assert_contains "fr2_submin_refuse_line" "below loops.min_interval_seconds" "$(cat "$ROOT/fr2-d1e.out")"
assert "fr2_submin_no_send" 1 "$(send_logged "$LOG")"

# (fr2-d1f) FOREIGN row -> untouched (existing F4 semantics preserved; the new derivation
# must not reach across a foreign row).
recon_reset
INSTR=$(instr_for fr2foreign)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"p\", \"status\": \"active\", \"mode\": \"interval\", \"interval_seconds\": 120.0, \"route\": {\"chat_id\": \"someone-elses-chat\"}}'));"
LOG="$ROOT/fr2-d1f"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" > "$ROOT/fr2-d1f.out" 2>&1; RC=$?
assert "fr2_foreign_row_rc" 0 "$RC" "$(cat "$ROOT/fr2-d1f.out")"
assert_contains "fr2_foreign_row_line" "ROW: foreign" "$(cat "$ROOT/fr2-d1f.out")"
I_D1F=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.interval_seconds') FROM state_meta WHERE key='loop:local-abc';")
assert "fr2_foreign_row_untouched" "120.0" "$I_D1F"
assert "fr2_foreign_no_send" 1 "$(send_logged "$LOG")"

# (fr2-d1g) CLEARED row WITH a valid durable interval (90s >= 30s min) and NO explicit arg:
# the DURABLE token wins over the 30m default (P2 > P3 — an automated tick never rewrites
# the operator's configured interval), and the arm proceeds.
recon_reset
INSTR=$(instr_for fr2submindur)
new_fixture "" ""
seed_state_lifecycle executing
sqlite3 "$FXSTATE" "INSERT INTO state_meta VALUES('loop:local-abc', json('{\"prompt\": \"\", \"status\": \"cleared\", \"mode\": \"interval\", \"interval_seconds\": 90.0}'));"
LOG="$ROOT/fr2-d1g"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 90s): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" > "$ROOT/fr2-d1g.out" 2>&1; RC=$?
assert "fr2_durable_token_rc" 0 "$RC" "$(cat "$ROOT/fr2-d1g.out")"
assert_contains "fr2_durable_token_verdict" "VERDICT: restored" "$(cat "$ROOT/fr2-d1g.out")"
assert_contains "fr2_durable_token_90s" "/loop 90s Run the ACD watch-shift" "$(cat "$LOG")"

# (fr2-d1h) FIX-ROUND-2 r2 LOW (P1 integer assumption): a VALID FRACTIONAL explicit interval
# ("1.5m" -> parse_interval_secs 90.0) must take P1 VERBATIM — the bare integer `[ -ge ]`
# treated "90.0" as a fault and demoted a valid arg to the fail-closed leg. The arm proceeds
# with the verbatim token and the durable row carries the fractional value (90.0, exactly
# what the gateway writes for it).
recon_reset
INSTR=$(instr_for fr2fract)
new_fixture "" ""
seed_state_lifecycle executing
LOG="$ROOT/fr2-d1h"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 1.5m): Run the ACD watch-shift' FK_WIRE_SECS="90" \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1.5m > "$ROOT/fr2-d1h.out" 2>&1; RC=$?
assert "fr2_frac_p1_verbatim_rc" 0 "$RC" "$(cat "$ROOT/fr2-d1h.out")"
assert_contains "fr2_frac_p1_verdict" "VERDICT: restored" "$(cat "$ROOT/fr2-d1h.out")"
assert_contains "fr2_frac_p1_verbatim_token" "/loop 1.5m Run the ACD watch-shift" "$(cat "$LOG")" "a valid fractional explicit interval is NOT demoted to fail-closed — P1 verbatim"
I_D1H=$(sqlite3 "$FXSTATE" "SELECT json_extract(value,'\$.interval_seconds') FROM state_meta WHERE key='loop:local-abc';")
assert "fr2_frac_p1_durable_90_0" "90.0" "$I_D1H" "the durable row carries the fractional interval exactly"

# (fr2-d1i) the GARBAGE control for d1h: a real garbage explicit arg is STILL refused
# fail-closed with the loud diagnostic — the fractional relaxation never opened the door.
recon_reset
INSTR=$(instr_for fr2fractbad)
new_fixture "" ""
seed_state_lifecycle executing
LOG="$ROOT/fr2-d1i"; rm -f "$LOG"
recon_env FK_NODE_LOG="$LOG" "$CC" "$S" reconcile session "$INSTR" wat > "$ROOT/fr2-d1i.out" 2>&1; RC=$?
assert "fr2_frac_garbage_refuse_rc" 3 "$RC" "$(cat "$ROOT/fr2-d1i.out")"
assert_contains "fr2_frac_garbage_refuse_line" "REFUSED: unusable reconcile interval 'wat'" "$(cat "$ROOT/fr2-d1i.out")"
assert "fr2_frac_garbage_no_send" 1 "$(send_logged "$LOG")" "real garbage stays refused — the fractional fix is not a parse relaxation"

echo
echo "== fixround2: defect 2 — cron-present classification by enabled/state/deliver =="
# Shared fake-hermes builder for the defect-2 matrix: JSON surface, one own row with
# configurable enabled/status fields, optional extra rows (foreign-campaign token).
fr2_cron_hermes() {  # fr2_cron_hermes <name> <own-json-fields> [foreign]
  local name="$1" fields="$2" foreign="${3:-}"
  local frow=""
  [ "$foreign" = "foreign" ] && frow=', {"id": "aa11bb22cc33", "name": "aro-beta-return-1101", "schedule": "2099-01-01T11:01:00+01:00", "enabled": false, "status": "paused"}'
  cat > "$BIN/$name" <<FH2
#!/bin/bash
REMOVED="$ROOT/fr2-$name-removed"
case "\$*" in
  *"cron list"*)
    if [ -f "\$REMOVED" ]; then
      printf '{"result": {"jobs": []}}\n'
    else
      printf '{"result": {"jobs": [{"id": "5f3a9c11d7e2", "name": "aro-test-chat-return-1101", "schedule": "2099-01-01T11:01:00+01:00", $fields}$frow]}}\n'
    fi
    exit 0;;
  *"cron remove"*) : > "\$REMOVED"; printf '{"result": "removed"}\n'; exit 0;;
  *"cron create"*) : > "$S/.cron_1101_armed" 2>/dev/null; printf '{"result": "created"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
FH2
  chmod +x "$BIN/$name"
}
fr2_cron_cell() {  # fr2_cron_cell <tag> <fields> [foreign] [session-platform] — fresh fixture + one reconcile
  local tag="$1" fields="$2" foreign="${3:-}" sessplat="${4:-}"
  recon_reset
  [ -n "$sessplat" ] && HERMES_SESSION_PLATFORM="$sessplat"   # fr2 r2: set AFTER the reset (the reset clears the knob)
  INSTR=$(instr_for "fr2cron-$tag")
  new_fixture "" ""
  seed_state_lifecycle executing
  pin_install_test_mode
  printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
  printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
  fr2_cron_hermes "hermes-fr2-$tag" "$fields" "$foreign"
  printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-fr2-$tag" >> "$S/campaign-chat.env"
  rm -f "$S/.cron_1101_armed"
  FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
    FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
    SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/fr2-$tag.out" 2>&1; RC=$?
}
# (fr2-d2a) active + enabled -> present (unchanged verdict; NO re-arm marker, no create).
fr2_cron_cell "d2a" '"enabled": true, "status": "active"'
assert "fr2_d2a_rc" 0 "$RC" "$(cat "$ROOT/fr2-d2a.out")"
assert_contains "fr2_d2a_present_line" "11:01 return one-shot present" "$(cat "$ROOT/fr2-d2a.out")"
assert "fr2_d2a_no_marker" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "an active-and-enabled one-shot must NOT re-arm"
# (fr2-d2b) paused -> NEW dormant verdict + no duplicate create (test-mode marker absent).
fr2_cron_cell "d2b" '"enabled": true, "status": "paused"'
assert "fr2_d2b_rc" 0 "$RC" "$(cat "$ROOT/fr2-d2b.out")"
assert_contains "fr2_d2b_dormant_line" "CRON: return one-shot present but PAUSED/DISABLED — chain dormant (manual pause wins; no duplicate re-arm)" "$(cat "$ROOT/fr2-d2b.out")"
assert "fr2_d2b_no_marker" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "a dormant one-shot must never trigger a duplicate create"
assert_contains "fr2_d2b_degraded_pre_send" "CHAIN: DEGRADED — return one-shot dormant" "$(cat "$ROOT/fr2-d2b.out")"
assert_contains "fr2_d2b_restored_after" "VERDICT: restored" "$(cat "$ROOT/fr2-d2b.out")"
# (fr2-d2c) disabled (enabled=false, status active) -> dormant verdict + no duplicate create.
fr2_cron_cell "d2c" '"enabled": false, "status": "active"'
assert "fr2_d2c_rc" 0 "$RC" "$(cat "$ROOT/fr2-d2c.out")"
assert_contains "fr2_d2c_dormant_line" "CRON: return one-shot present but PAUSED/DISABLED — chain dormant (manual pause wins; no duplicate re-arm)" "$(cat "$ROOT/fr2-d2c.out")"
assert "fr2_d2c_no_marker" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "a disabled one-shot must never trigger a duplicate create"
# (fr2-d2d) completed -> the re-arm path (test-mode marker recorded; no dormant verdict).
fr2_cron_cell "d2d" '"enabled": true, "status": "completed"'
assert "fr2_d2d_rc" 0 "$RC" "$(cat "$ROOT/fr2-d2d.out")"
assert_contains "fr2_d2d_completed_rearm" "11:01 return one-shot COMPLETED — treated as absent, re-arming (dir 19)" "$(cat "$ROOT/fr2-d2d.out")"
assert "fr2_d2d_marker" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 0 || echo 1)" "a completed one-shot must take the re-arm path (test-mode marker recorded)"
# (fr2-d2e) ABSENT (empty listing) -> arm path (test-mode marker recorded; no DEGRADED).
fr2_cron_cell "d2e" '"enabled": true, "status": "active"' none
cat > "$BIN/hermes-fr2-d2e" <<FH3
#!/bin/bash
case "\$*" in
  *"cron list"*)
    printf '{"result": {"jobs": []}}\n'
    exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
FH3
chmod +x "$BIN/hermes-fr2-d2e"
rm -f "$S/.cron_1101_armed"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/fr2-d2e.out" 2>&1; RC=$?
assert "fr2_d2e_rc" 0 "$RC" "$(cat "$ROOT/fr2-d2e.out")"
assert_contains "fr2_d2e_not_present" "11:01 return one-shot NOT present" "$(cat "$ROOT/fr2-d2e.out")"
assert "fr2_d2e_marker" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 0 || echo 1)" "an absent one-shot must take the arm path"
assert "fr2_d2e_no_degraded" 0 "$(grep -c 'CHAIN: DEGRADED' "$ROOT/fr2-d2e.out")" "a successful test-mode arm is a modeled mechanism — no DEGRADED"
# (fr2-d2f) a FOREIGN campaign's job (aro-beta- prefix, same one-shot shape) -> not counted
# (ownership check): no dormant misclassification from someone else's disabled/paused row.
# FIX-ROUND-2 r2 LOW (vacuous-leg rebuild): the previous build OVERWROTE the fake with a
# foreign-only listing BEFORE the assert — the MIXED listing (own-active + foreign-paused)
# was never exercised and the ownership ROW-SELECTION was never proven. Rebuilt: ONE fake
# serving the mixed listing, driven through fr2_cron_cell (the builder's `foreign` arg is
# no longer overridden post-hoc); the ownership row-selection is asserted directly on the
# survey the classifier consumed (awk $2 == want must pick the OWN row — never the foreign
# one), so a prefix/substring match drift fails this leg loudly.
fr2_cron_cell "d2f" '"enabled": true, "status": "active"' foreign
assert "fr2_d2f_rc" 0 "$RC" "$(cat "$ROOT/fr2-d2f.out")"
# the mixed listing is REALLY what the fake serves (vacuous-leg guard: own-active AND foreign-paused rows)
assert "fr2_d2f_mixed_listing_shape" "2 1" \
  "$(printf '%s' "$("$BIN/hermes-fr2-d2f" cron list --json)" | python3 -c 'import sys,json; d=json.load(sys.stdin); jobs=d["result"]["jobs"]; print(len(jobs), sum(1 for j in jobs if j["name"]=="aro-beta-return-1101" and j["status"]=="paused"))')" \
  "the fake must serve the MIXED listing (1 own-active row + 1 foreign-paused row) — the leg's premise"
# the classifier's row-selection: the OWN row is picked by EXACT name-field match out of the mixed listing
assert "fr2_d2f_row_selection_own" "5f3a9c11d7e2" \
  "$(printf '%s' "$("$BIN/hermes-fr2-d2f" cron list --json)" | python3 -c 'import sys,json; d=json.load(sys.stdin); print([j["id"] for j in d["result"]["jobs"] if j["name"]=="aro-test-chat-return-1101"][0])')" \
  "the own-row id resolves from the same listing the classifier consumes"
FR2_D2F_JSON="$("$BIN/hermes-fr2-d2f" cron list --json)"
FR2_D2F_ROWS=$(printf '%s' "$FR2_D2F_JSON" | python3 -c 'import sys,json; d=json.load(sys.stdin); [print(j["id"], j["name"], "1" if j.get("enabled") else "0", j.get("status",""), j.get("deliver","-"), j.get("schedule","")) for j in d["result"]["jobs"]]')
FR2_D2F_FOUND=$(printf '%s\n' "$FR2_D2F_ROWS" | awk -v w="aro-test-chat-return-1101" '$2 == w { print; exit }')
assert "fr2_d2f_row_selection_exact" "5f3a9c11d7e2 aro-test-chat-return-1101 1 active - 2099-01-01T11:01:00+01:00" "$FR2_D2F_FOUND" "awk \$2 == w selects the OWN ACTIVE row from the mixed listing — ownership row-selection asserted (not the foreign paused row)"
# the CLASSIFICATION consumed the OWN row: the own active+enabled one-shot classifies PRESENT
# (a foreign-paused-driven classification would have printed the dormant verdict instead)
assert_contains "fr2_d2f_present_verdict" "11:01 return one-shot present (5f3a9c11d7e2 aro-test-chat-return-1101 1 active -" "$(cat "$ROOT/fr2-d2f.out")" "the OWN active row is the classified row out of the mixed listing — the foreign paused row never drove the verdict"
assert "fr2_d2f_no_dormant" 0 "$(grep -c 'PAUSED/DISABLED' "$ROOT/fr2-d2f.out")" "a foreign-campaign paused job is never classified as this campaign's"
assert "fr2_d2f_marker" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "a present own one-shot never re-arms (marker stays absent)"

# (fr2-en-*) FIX-ROUND-2 r2 MEDIUM (enabled-parse hole): the JSON enabled field may be a
# BOOLEAN or a STRING — the classifier accepts ONLY boolean true / string in
# (true|yes|1|enabled, case-insensitive); EVERYTHING else (string false/no/0/disabled/
# unknown, other types) = NOT enabled -> dormant. Same matrix pins the (2) status/
# deliver fail-open legs: case-variant statuses (Paused/PAUSED), unknown statuses, and
# non-matching deliver targets all classify dormant (never present).
fr2_en_cell() {  # fr2_en_cell <tag> <fields-json> — one classification cell; asserts rc only
  fr2_cron_cell "en-$1" "$2"
  assert "fr2_en_$1_rc" 0 "$RC" "$(tail -n 3 "$ROOT/fr2-en-$1.out")"
}
# --- string-form enabled: POSITIVE forms classify PRESENT ---
fr2_en_cell strtrue '"enabled": "true", "status": "active"'
assert_contains "fr2_en_strtrue_present" "11:01 return one-shot present" "$(cat "$ROOT/fr2-en-strtrue.out")"
assert "fr2_en_strtrue_no_marker" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "string 'true' is enabled — present verdict, no re-arm"
fr2_en_cell strcaseyes '"enabled": "YES", "status": "active"'
assert_contains "fr2_en_strcaseyes_present" "11:01 return one-shot present" "$(cat "$ROOT/fr2-en-strcaseyes.out")"
fr2_en_cell strcaseenab '"enabled": "Enabled", "status": "active"'
assert_contains "fr2_en_strcaseenab_present" "11:01 return one-shot present" "$(cat "$ROOT/fr2-en-strcaseenab.out")"
fr2_en_cell str1 '"enabled": "1", "status": "active"'
assert_contains "fr2_en_str1_present" "11:01 return one-shot present" "$(cat "$ROOT/fr2-en-str1.out")"
# --- string-form enabled: NEGATIVE forms (and non-string junk) classify DORMANT ---
fr2_en_cell strfalse '"enabled": "false", "status": "active"'
assert_contains "fr2_en_strfalse_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/fr2-en-strfalse.out")"
assert "fr2_en_strfalse_no_marker" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "string 'false' is NOT enabled — dormant, no duplicate create"
fr2_en_cell strFALSEcase '"enabled": "FALSE", "status": "active"'
assert_contains "fr2_en_strFALSEcase_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/fr2-en-strFALSEcase.out")"
fr2_en_cell strno '"enabled": "no", "status": "active"'
assert_contains "fr2_en_strno_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/fr2-en-strno.out")"
fr2_en_cell str0 '"enabled": "0", "status": "active"'
assert_contains "fr2_en_str0_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/fr2-en-str0.out")"
fr2_en_cell strdisabled '"enabled": "disabled", "status": "active"'
assert_contains "fr2_en_strdisabled_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/fr2-en-strdisabled.out")"
fr2_en_cell strjunk '"enabled": "maybe", "status": "active"'
assert_contains "fr2_en_strjunk_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/fr2-en-strjunk.out")" "an unknown enabled string is NOT enabled (fail-closed)"
fr2_en_cell int0 '"enabled": 0, "status": "active"'
assert_contains "fr2_en_int0_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/fr2-en-int0.out")" "integer 0 is NOT enabled"
# --- status fail-open legs: case-variants and unknown statuses are NEVER present ---
fr2_en_cell stpausedcase '"enabled": true, "status": "Paused"'
assert_contains "fr2_en_stpausedcase_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/fr2-en-stpausedcase.out")" "status case-variant 'Paused' is still a pause (manual pause wins)"
assert "fr2_en_stpausedcase_no_marker" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "a case-variant paused one-shot must never trigger a duplicate create"
fr2_en_cell stPAUSEDcase '"enabled": true, "status": "PAUSED"'
assert_contains "fr2_en_stPAUSEDcase_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/fr2-en-stPAUSEDcase.out")"
fr2_en_cell stunknown '"enabled": true, "status": "error"'
assert_contains "fr2_en_stunknown_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/fr2-en-stunknown.out")" "an unknown status (error) is NOT present — dormant direction"
assert "fr2_en_stunknown_no_marker" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "an unknown-status one-shot must never trigger a duplicate create"
fr2_en_cell stcancelled '"enabled": true, "status": "cancelled"'
assert_contains "fr2_en_stcancelled_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/fr2-en-stcancelled.out")"
# --- deliver fail-open legs: empty / foreign-channel deliver is INAPPLICABLE ---
fr2_en_cell dlempty '"enabled": true, "status": "active", "deliver": ""'
assert_contains "fr2_en_dlempty_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/fr2-en-dlempty.out")" "an empty deliver target never delivers — dormant, not present"
fr2_en_cell dlws '"enabled": true, "status": "active", "deliver": "  "'
assert_contains "fr2_en_dlws_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/fr2-en-dlws.out")" "a whitespace-bearing deliver is inapplicable"
# (repair-3 MEDIUM contract): the fr2 matrix runs WITHOUT session-platform evidence
# (fr2_cron_cell never sets HERMES_SESSION_PLATFORM), so a SPECIFIC platform: token can
# never be proven foreign here — classify_own_deliver treats it as UNKNOWN (missing
# evidence, never a match-nothing token) and the verdict is the honest ADDRESSEE
# UNVERIFIABLE diagnostic: no silent present, no dormant bin, no duplicate create. The
# PROVEN foreign-mismatch-dormant path (platform KNOWN via session evidence) stays
# covered by the r3_dlmismatch leg below (deliver=platform:other-chat + sessplat
# ac5test -> dormant).
fr2_en_cell dlforeign '"enabled": true, "status": "active", "deliver": "platform:garbage-chat"'
assert "fr2_en_dlforeign_rc" 0 "$RC" "$(tail -n 3 "$ROOT/fr2-en-dlforeign.out")"
assert_contains "fr2_en_dlforeign_dormant" "CRON: return one-shot listed but ADDRESSEE UNVERIFIABLE on this surface (deliver=platform:garbage-chat with no own-platform evidence (HERMES_SESSION_PLATFORM absent) — the row may be our own; the surface cannot prove it) — no silent present, no dormant bin, no duplicate create; the session-surface reconcile (the arm's own identity) is the verifier" "$(cat "$ROOT/fr2-en-dlforeign.out")" "a specific platform token with NO own-platform evidence is UNKNOWN — the honest diagnostic, never a silent present (fail-closed both ways)"
assert "fr2_en_dlforeign_no_marker" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "the unverifiable row never triggers a duplicate create"
# positive control: the campaign's OWN channel class (platform:<HERMES_SESSION_PLATFORM>,
# 'local' on every recon_env fixture) IS applicable -> present (never over-blocked).
fr2_cron_cell "en-dlown" '"enabled": true, "status": "active", "deliver": "platform:local"' "" local
assert "fr2_en_dlown_rc" 0 "$RC" "$(tail -n 3 "$ROOT/fr2-en-dlown.out")"
assert_contains "fr2_en_dlown_present" "11:01 return one-shot present" "$(cat "$ROOT/fr2-en-dlown.out")" "the own-channel deliver (platform:local = session platform) is applicable"

# ============================== repair-3: own-deliver/addressee classification ==============================
# Contract (repair-3 HIGH-2/MEDIUM): the arm's own created form deliver=origin classifies
# PRESENT on the session surface (the create-origin witness); deliver=origin on a surface
# with no resolvable own target (cron wake) and a platform: token with NO own-platform
# evidence are ADDRESSEE UNVERIFIABLE (honest diagnostic — never a silent present, never
# the dormant-bin wording, never a duplicate create); a mismatching platform token stays
# dormant (fail-closed); a table row that LOST the deliver field is never a silent
# confirmation. Both surfaces (JSON + table) and the arm->classify->re-reconcile cycle.
r3_cl_hermes() {  # r3_cl_hermes <name> <mode> <fields-json> [jobname] — hermes stub: json|table listing, records create calls
  local name="$1" mode="$2" fields="$3" jobname="${4:-aro-test-chat-return-1101}"
  cat > "$BIN/$name" <<RH
#!/bin/bash
CALLS="$ROOT/r3cl-calls-$name"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list --json"*)
    [ "$mode" = "table" ] && exit 1
    printf '{"result": {"jobs": [{"id": "5f3a9c11d7e2", "name": "$jobname", "schedule": "2099-01-01T11:01:00+01:00", $fields}]}}\n'
    exit 0;;
  *"cron list"*)
    [ "$mode" = "table" ] || exit 2
    printf 'Scheduled jobs:\n  5f3a9c11d7e2 [%s]\n    Name: $jobname\n    Schedule: 2099-01-01T11:01:00+01:00\n' "\${R3_TBL_STATUS:-active}"
    exit 0;;
  *"cron create"*) : > "$S/.cron_1101_armed" 2>/dev/null; printf '{"result": "created"}\n'; exit 0;;
  *"cron remove"*) printf '{"result": "removed"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
RH
  chmod +x "$BIN/$name"
}
r3_cl_cell() {  # r3_cl_cell <tag> <mode> <fields> [sessplat] [cron-surface] — fresh fixture + one reconcile
  local tag="$1" mode="$2" fields="$3" sessplat="${4:-}" cron_surf="${5:-}"
  recon_reset
  [ -n "$sessplat" ] && HERMES_SESSION_PLATFORM="$sessplat"
  INSTR=$(instr_for "r3cl-$tag")
  new_fixture "" ""
  seed_state_lifecycle executing
  pin_install_test_mode
  printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
  printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
  r3_cl_hermes "hermes-r3-$tag" "$mode" "$fields"
  printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-r3-$tag" >> "$S/campaign-chat.env"
  rm -f "$S/.cron_1101_armed"
  if [ "$cron_surf" = "cron" ]; then
    # cron surface: NO session env (the wake carrier is the served stamps). The row decision
    # for this fixture is absent->arm-once, so the reconcile rides the restore-send confirm;
    # the FK_* row-write knobs are forwarded EXPLICITLY onto the env line (recon_env does the
    # same on the session surface; a bare function-call prefix is NOT exported, so `env`
    # would drop it — the fixture-7 bug class). The gateway-emulated durable write lands and
    # the send CONFIRMS hermetically. INSTALL_TEST_MODE stays a SERVED PIN ONLY
    # (pin_install_test_mode above): the controller unsets the ambient var before sourcing
    # campaign-chat.env (r4 M4), so an ambient prefix is inert and must not be relied on.
    env RECONCILE_SURFACE=cron FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
      FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
      SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 \
      "$CC" "$S" reconcile cron "$INSTR" 1m > "$ROOT/r3-$tag.out" 2>&1; RC=$?
  else
    FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
      FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
      SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/r3-$tag.out" 2>&1; RC=$?
  fi
}
# (r3-1) HIGH-2: the arm's OWN created form deliver=origin on the session surface -> PRESENT.
r3_cl_cell jsonorigin json '"enabled": true, "status": "active", "deliver": "origin"' ac5test
assert "r3_jsonorigin_rc" 0 "$RC" "$(tail -n 3 "$ROOT/r3-jsonorigin.out")"
assert_contains "r3_jsonorigin_present" "CRON: 11:01 return one-shot present (5f3a9c11d7e2 aro-test-chat-return-1101 1 active origin 2099-01-01T11:01:00+01:00)" "$(cat "$ROOT/r3-jsonorigin.out")" "deliver=origin — the form THIS controller's own arm creates — classifies PRESENT incl. its origin deliver"
assert "r3_jsonorigin_no_degraded" "0" "$(grep -c 'CHAIN: DEGRADED' "$ROOT/r3-jsonorigin.out")" "no false-dormancy self-non-repair loop"
assert "r3_jsonorigin_no_marker" "0" "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "present = no re-arm, no duplicate create"
# (r3-2) HIGH-2: deliver=origin on the CRON surface (no session env = no create-origin
# witness) -> ADDRESSEE UNVERIFIABLE diagnostic, never present, never dormant-bin.
r3_cl_cell jsonorigcron json '"enabled": true, "status": "active", "deliver": "origin"' "" cron
assert "r3_jsonorigcron_rc" 0 "$RC" "$(tail -n 3 "$ROOT/r3-jsonorigcron.out")"
assert_contains "r3_jsonorigcron_verdict" "ADDRESSEE UNVERIFIABLE" "$(cat "$ROOT/r3-jsonorigcron.out")" "origin without a resolvable own target (cron wake) — the honest diagnostic"
assert "r3_jsonorigcron_no_present" "0" "$(grep -c 'return one-shot present' "$ROOT/r3-jsonorigcron.out")" "no silent confirm of an unverifiable addressee"
assert "r3_jsonorigcron_no_dormant" "0" "$(grep -c 'PAUSED/DISABLED — chain dormant' "$ROOT/r3-jsonorigcron.out")" "unverifiable is NOT dormant-binned"
assert "r3_jsonorigcron_no_marker" "0" "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "the unverifiable row never triggers a duplicate create"
# (r3-3) MEDIUM: absent HERMES_SESSION_PLATFORM + a genuine own-platform row -> UNVERIFIABLE
# (never the match-nothing "platform:" dormant-bin).
r3_cl_cell noplatform json '"enabled": true, "status": "active", "deliver": "platform:ac5test"' ""
assert "r3_noplatform_rc" 0 "$RC" "$(tail -n 3 "$ROOT/r3-noplatform.out")"
assert_contains "r3_noplatform_verdict" "ADDRESSEE UNVERIFIABLE" "$(cat "$ROOT/r3-noplatform.out")" "absent platform = unknown, not a match-nothing token"
assert "r3_noplatform_no_dormant" "0" "$(grep -c 'PAUSED/DISABLED — chain dormant' "$ROOT/r3-noplatform.out")" "no silent dormant-bin of a possibly-own row"
assert "r3_noplatform_no_present" "0" "$(grep -c 'return one-shot present' "$ROOT/r3-noplatform.out")" "and never a silent confirm either (fail-closed both ways)"
# (r3-4) fail-closed direction kept: a FOREIGN platform token WITH evidence -> dormant.
r3_cl_cell dlmismatch json '"enabled": true, "status": "active", "deliver": "platform:other-chat"' ac5test
assert "r3_dlmismatch_rc" 0 "$RC" "$(tail -n 3 "$ROOT/r3-dlmismatch.out")"
assert_contains "r3_dlmismatch_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/r3-dlmismatch.out")" "a foreign channel with OWN-platform evidence is inapplicable — dormant direction preserved"
# (r3-5) paused row: dormant (fail-closed, no duplicate) — the exact JSON surface shape.
r3_cl_cell paused json '"enabled": true, "status": "paused", "deliver": "origin"' ac5test
assert "r3_paused_rc" 0 "$RC" "$(tail -n 3 "$ROOT/r3-paused.out")"
assert_contains "r3_paused_dormant" "PAUSED/DISABLED — chain dormant" "$(cat "$ROOT/r3-paused.out")" "a paused own row stays dormant (manual pause wins) even on the own origin form"
assert "r3_paused_no_marker" "0" "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "paused row never duplicate-created"
# (r3-6) FOREIGN origin row: a foreign-prefixed job with deliver=origin is never listed as
# own (prefix filter) — the arm proceeds, the foreign id is never touched.
recon_reset
HERMES_SESSION_PLATFORM=ac5test
INSTR=$(instr_for r3cl-foreign)
new_fixture "" ""
seed_state_lifecycle executing
pin_install_test_mode
printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
r3_cl_hermes "hermes-r3-foreign" json '"enabled": true, "status": "active", "deliver": "origin"' "aro-beta-return-1101"
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-r3-foreign" >> "$S/campaign-chat.env"
rm -f "$S/.cron_1101_armed" "$ROOT/r3cl-calls-hermes-r3-foreign"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/r3-foreign.out" 2>&1; RC=$?
assert "r3_foreign_rc" 0 "$RC" "$(tail -n 3 "$ROOT/r3-foreign.out")"
assert "r3_foreign_no_touch" "0" "$(grep -c 'cron remove' "$ROOT/r3cl-calls-hermes-r3-foreign" 2>/dev/null)" "the foreign origin row is a read-only fact — never removed"
assert "r3_foreign_armed" "1" "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "with no own row listed the arm proceeds (the foreign origin row never satisfies presence)"
assert "r3_foreign_not_present" "0" "$(grep -c '5f3a9c11d7e2' "$ROOT/r3-foreign.out")" "the foreign job's id never surfaces as own presence"
# (r3-7) TABLE surface: lost deliver + [paused] bracket -> ADDRESSEE UNVERIFIABLE (no
# silent confirm — the honest diagnostic), never the dormant wording.
R3_TBL_STATUS=paused r3_cl_cell tblpaused table '"enabled": true, "status": "active", "deliver": "origin"' ac5test
assert "r3_tblpaused_rc" 0 "$RC" "$(tail -n 3 "$ROOT/r3-tblpaused.out")"
assert_contains "r3_tblpaused_verdict" "ADDRESSEE UNVERIFIABLE" "$(cat "$ROOT/r3-tblpaused.out")" "table fallback honesty: lost deliver + non-active bracket = unverifiable diagnostic"
assert "r3_tblpaused_no_silent_confirm" "0" "$(grep -c 'return one-shot present' "$ROOT/r3-tblpaused.out")" "a table row that lost its deliver is NEVER a silent present"
# (r3-8) TABLE surface bracket-active row: the fc1-frozen pre-fix shape stands WITH the
# loud addressee caveat (never a silent confirm); repeated reconcile -> no duplicates.
R3_TBL_STATUS=active r3_cl_cell tblactive table '"enabled": true, "status": "active", "deliver": "origin"' ac5test
assert "r3_tblactive_rc" 0 "$RC" "$(tail -n 3 "$ROOT/r3-tblactive.out")"
assert_contains "r3_tblactive_present" "11:01 return one-shot present" "$(cat "$ROOT/r3-tblactive.out")" "bracket-active table row keeps the pre-fix applicable shape (fc1)"
assert_contains "r3_tblactive_caveat" "addressee unconfirmed" "$(cat "$ROOT/r3-tblactive.out")" "the present verdict carries the loud addressee caveat on the table surface — never a silent confirm"
assert "r3_tblactive_no_marker" "0" "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "present = no re-arm"
# (r3-9) own arm -> created job -> listing -> classification -> re-reconcile: exactly one
# create, no false DEGRADED, no duplicates (JSON surface, deliver=origin, LIVE arm path).
recon_reset
HERMES_SESSION_PLATFORM=ac5test
INSTR=$(instr_for r3cl-cycle)
new_fixture "" ""
seed_state_lifecycle executing
# NO INSTALL_TEST_MODE pin: the LIVE arm path (cron create + confirm).
printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
cat > "$BIN/hermes-r3-cycle" <<CH
#!/bin/bash
CALLS="$ROOT/r3cl-calls-cycle"
ARMED="$ROOT/r3-cycle-armed"
printf '%s\n' "\$*" >> "\$CALLS"
case "\$*" in
  *"cron list --json"*)
    if [ -f "\$ARMED" ]; then
      printf '{"result": {"jobs": [{"id": "aaaaaaaaaaaa", "name": "aro-test-chat-return-1101", "schedule": "2099-01-01T11:01:00+01:00", "enabled": true, "status": "active", "deliver": "origin"}]}}\n'
    else
      printf '{"result": {"jobs": []}}\n'
    fi
    exit 0;;
  *"cron create"*) : > "\$ARMED"; printf '{"result": "created"}\n'; exit 0;;
  *"cron remove"*) printf '{"result": "removed"}\n'; exit 0;;
esac
echo "FATAL: unexpected hermes call: \$*" >&2
exit 2
CH
chmod +x "$BIN/hermes-r3-cycle"
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-r3-cycle" >> "$S/campaign-chat.env"
rm -f "$ROOT/r3cl-calls-cycle" "$ROOT/r3-cycle-armed" "$S/.cron_1101_armed"
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/r3-cycle1.out" 2>&1; RC=$?
assert "r3_cycle1_rc" 0 "$RC" "$(tail -n 3 "$ROOT/r3-cycle1.out")"
assert_contains "r3_cycle1_armed" "ARMED + installation confirmed" "$(cat "$ROOT/r3-cycle1.out")" "the arm's own deliver=origin create CONFIRMS on the session surface (cron_arm_confirm classifies origin applicable)"
assert "r3_cycle1_no_degraded" "0" "$(grep -c 'CHAIN: DEGRADED' "$ROOT/r3-cycle1.out")" "no false DEGRADED on the arm cycle"
assert "r3_cycle1_create_once" "1" "$(grep -c 'cron create' "$ROOT/r3cl-calls-cycle" 2>/dev/null)" "exactly one create (no duplicates on arm)"
# re-reconcile: the created origin row classifies PRESENT — no second create, no duplicates.
FK_READ_TEXT='↻ Loop set (every 1m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" 1m > "$ROOT/r3-cycle2.out" 2>&1; RC=$?
assert "r3_cycle2_rc" 0 "$RC" "$(tail -n 3 "$ROOT/r3-cycle2.out")"
assert_contains "r3_cycle2_present" "return one-shot present (aaaaaaaaaaaa aro-test-chat-return-1101 1 active origin" "$(cat "$ROOT/r3-cycle2.out")" "the created origin row classifies PRESENT on re-reconcile"
assert "r3_cycle2_no_second_create" "1" "$(grep -c 'cron create' "$ROOT/r3cl-calls-cycle" 2>/dev/null)" "repeated reconcile creates NO duplicate"
assert "r3_cycle2_no_degraded" "0" "$(grep -c 'CHAIN: DEGRADED' "$ROOT/r3-cycle2.out")" "no false DEGRADED on the re-reconcile (self-non-repair loop closed)"

echo
echo "== fixround2: combo leg — absent loop + dead watcher + disabled return cron + interrupted prior turn =="
# (fr2-combo) END-TO-END fixture reproducing the observed combination: NO loop row, DEAD
# watcher pidfile, own return one-shot listed DISABLED, and an INTERRUPTED prior restore
# turn (the send faults mid-flight: FK_EXIT1_NOTOKEN=1 -> send failed, no confirmation).
# Contract: the dormant verdict, the chain-DEGRADED line with the dormant reason, a
# truthful dead-watcher WATCHER leg, and NO healthy-autonomy claim ("reconciled"-as-healthy
# phrasing without the degraded markers).
recon_reset
INSTR=$(instr_for fr2combo)
new_fixture "" ""
seed_state_lifecycle executing
pin_install_test_mode
printf '{"campaign_id": "test-chat", "created_at": "2026-12-16T00:00:00Z"}' > "$S/ownership_stamp.json"
printf '{"campaign_id": "test-chat"}' > "$S/cron_identity.json"
fr2_cron_hermes "hermes-fr2-combo" '"enabled": false, "status": "active"'
printf "CAMPAIGN_HERMES_BIN='%s'\n" "$BIN/hermes-fr2-combo" >> "$S/campaign-chat.env"
printf '999999\n' > "$S/watcher.pid"   # dead pid: no live watcher mechanism
printf '1700000000\n' > "$S/watcher.started"   # stamp present (dead-pid read must stay well-formed under set -e)
rm -f "$S/.cron_1101_armed"
LOG="$ROOT/fr2-combo"; rm -f "$LOG"
# attempt 1: interrupted prior turn — the send faults (exit 1, no VERDICT token;
# A8_ROOT is the fake-node counter root — without it the knob never fires).
A8_ROOT="$ROOT" FK_EXIT1_NOTOKEN=1 FK_NODE_LOG="$LOG" recon_env "$CC" "$S" reconcile session "$INSTR" > "$ROOT/fr2-combo-a.out" 2>&1; RC_A=$?
assert "fr2_combo_sendfail_rc" 1 "$RC_A" "$(cat "$ROOT/fr2-combo-a.out")"
assert_contains "fr2_combo_sendfail_line" "send failed (exit 1)" "$(cat "$ROOT/fr2-combo-a.out")"
# attempt 2: the interrupted prior turn released the budget — the reconcile re-runs the
# absent-row arm; the disabled one-shot verdicts dormant, the watcher leg reports dead.
recon_reset
INSTR=$(instr_for fr2combo)   # same instruction: a fresh reconcile after the interrupted turn
LOG="$ROOT/fr2-combo"; rm -f "$LOG"
FK_NODE_LOG="$LOG" FK_READ_TEXT='↻ Loop set (every 30m): Run the ACD watch-shift' \
  FK_DB="$FXSTATE" FK_WIRE_STATUS=active FK_MUTATE_DB="loop:local-abc|prompt|@WIRE_PROMPT" \
  SET_CONFIRM_POLL_N=1 SET_CONFIRM_POLL_SECS=0 recon_env "$CC" "$S" reconcile session "$INSTR" > "$ROOT/fr2-combo.out" 2>&1; RC=$?
assert "fr2_combo_rc" 0 "$RC" "$(cat "$ROOT/fr2-combo.out")"
assert_contains "fr2_combo_row_armed" "ROW: absent — arm once" "$(cat "$ROOT/fr2-combo.out")"
assert_contains "fr2_combo_dormant" "CRON: return one-shot present but PAUSED/DISABLED — chain dormant (manual pause wins; no duplicate re-arm)" "$(cat "$ROOT/fr2-combo.out")"
assert_contains "fr2_combo_degraded" "CHAIN: DEGRADED — return one-shot dormant (paused/disabled; manual pause wins, no duplicate created), no active loop, no live watcher — autonomy degraded, operator return NOT scheduled" "$(cat "$ROOT/fr2-combo.out")"
assert_contains "fr2_combo_watcher_truthful" "WATCHER: arm REFUSED watcher-env-missing (dead pidfile stands — no served arm_watcher_wrapper.sh to re-arm through; operator arms per the START checklist)" "$(cat "$ROOT/fr2-combo.out")"
assert "fr2_combo_no_reconciled_claim" 0 "$(grep -c 'no-op: own loop active and correct' "$ROOT/fr2-combo.out")" "no healthy-autonomy no-op claim may appear in the combo output"
# FIX-ROUND-2 r2 LOW: the MARKER (served .cron_1101_armed) is the re-arm record — a re-arm
# past the manual pause writes the marker with clean stdout, so the stdout grep can never
# prove absence; the no-duplicate-create claim keys on the FILE's absence.
assert "fr2_combo_no_duplicate_create" 0 "$([ -f "$S/.cron_1101_armed" ] && echo 1 || echo 0)" "the dormant one-shot must never trigger a duplicate create (marker-absence proof, not the stdout grep)"
# FIX-ROUND-2 r2 LOW: pin the ORDERING — the DEGRADED verdict line must precede the restore
# send (line-position assert, not presence-only) so the reason stays visible in the verdict
# window before the arm proceeds.
COMBO_DEG_LINE=$(grep -n 'CHAIN: DEGRADED' "$ROOT/fr2-combo.out" | head -1 | cut -d: -f1)
COMBO_SEND_LINE=$(grep -n '^== send to campaign chat' "$ROOT/fr2-combo.out" | head -1 | cut -d: -f1)
assert "fr2_combo_degraded_pre_send_order" 1 "$([ -n "$COMBO_DEG_LINE" ] && [ -n "$COMBO_SEND_LINE" ] && [ "$COMBO_DEG_LINE" -lt "$COMBO_SEND_LINE" ] && echo 1 || echo 0)" "DEGRADED line $COMBO_DEG_LINE vs send line $COMBO_SEND_LINE — the DEGRADED reason must precede the restore send"
assert "fr2_combo_send_landed" 0 "$(send_logged "$LOG")" "the absent-row arm proceeds through the derived 30m default"

# ==================== REPAIR-4: condensed frozen-matrix mirror (r4) ====================
# Condensed representative mirror of the FROZEN repair4 RED matrix (aro_evidence/t4/
# repair4_red/matrix_red.sh, never modified): V,V,V / mixed partials / all-dash /
# all-empty on BOTH paths (provision instantiation + controller arm through an existing
# wrapper) + the migration re-provision + duty-present-wrapper-absent honesty. Hermetic
# FK stubs only, no desktop gating, bounded output.
R4V="$ROOT/r4-valid-tree"                    # a valid run-tree VALUE (existence not required by G1/G2)
r4_provision() {  # r4_provision <tag> <rt> <jl> <hd> -> R4RC/R4OUT/nowrap-set
  r4_mk
  R4OUT=$(bash "$PROV" provision "$PSERV" "$2" "$3" "$4" test-chat 2>&1); R4RC=$?
  R4NOWRAP=0; [ -f "$PSERV/arm_watcher_wrapper.sh" ] || R4NOWRAP=1
}
r4_mk() {  # fresh served fixture for one provision cell
  f1prov_fixture
  : > "$ROOT/r4-writer.jsonl" 2>/dev/null || : > /dev/null
}
# --- P-path: wrapper instantiated ONLY on V,V,V; mixed partials/all-empty refuse loudly;
# all-dash = honest NO-DUTY (rc 0, no wrapper, NO 'PROVISION-OK' false-ok claim).
r4_provision vvv "$R4V" "$ROOT/r4-writer.jsonl" handle-v
assert "r4p_vvv_wrap" "1" "$([ "$R4NOWRAP" = 0 ] && echo 1 || echo 0)"
assert "r4p_vvv_rc" "0" "$R4RC" "$(printf '%s' "$R4OUT" | tail -2)"
assert "r4p_vvv_nodash" "0" "$(grep -c -- '-|-' "$PSERV/arm_watcher_wrapper.sh" 2>/dev/null)"
assert_contains "r4p_vvv_ok" "PROVISION-OK" "$(printf '%s' "$R4OUT")"
# LEGACY all-dash provision (6921): intended NO-DUTY per contract — rc0, NO wrapper, NO
# pins, no PROVISION-OK claim; exactly what the three legs below assert. Unchanged.
r4_provision ddd "-" "-" "-"
assert "r4p_ddd_nowrap" "1" "$R4NOWRAP" "all-dash: honest no-duty -> NO wrapper"
assert "r4p_ddd_rc" "0" "$R4RC" "$(printf '%s' "$R4OUT" | tail -2)"
assert "r4p_ddd_no_false_ok" "0" "$(grep -c 'PROVISION-OK' <<<"$(printf '%s' "$R4OUT")")" "all-dash NEVER claims the full provision-time OK token"
assert_contains "r4p_ddd_noduty_line" "PROVISION-NO-DUTY" "$(printf '%s' "$R4OUT")"
# LEGACY dash/empty triplet calls (dvd/dee/edv below): intended INCOMPLETE-TRIPLET
# refuse per contract — rc2 loud, no wrapper, no pins; each leg asserts exactly that.
# Not all-dash, so no no-duty path applies. Behavior unchanged.
r4_provision dvd "$R4V" "-" "handle-v"
assert "r4p_dvd_nowrap" "1" "$R4NOWRAP" "mixed triplet (V,D,V): NO wrapper"
assert "r4p_dvd_refuse_rc" "2" "$R4RC"
assert_contains "r4p_dvd_loud" "incomplete duty triplet" "$(printf '%s' "$R4OUT")"
r4_provision eee "" "" ""
assert "r4p_eee_nowrap" "1" "$R4NOWRAP" "all-empty triplet: NO wrapper"
assert "r4p_eee_refuse_rc" "2" "$R4RC"
assert_contains "r4p_eee_loud" "incomplete duty triplet" "$(printf '%s' "$R4OUT")"
r4_provision dee "$R4V" "-" ""
assert "r4p_dee_refuse_rc" "2" "$R4RC"
r4_provision edv "" "-" "handle-v"
assert "r4p_edv_refuse_rc" "2" "$R4RC"
# missing mandatory ARGS -> usage refuse rc 3, no wrapper, no artifacts
r4_mk
OUT=$(bash "$PROV" provision "$PSERV" "$R4V" 2>&1); MRC=$?
assert "r4p_missing_args_refuse" "3" "$MRC" "out: $OUT"
assert "r4p_missing_args_nowrap" "1" "$([ -f "$PSERV/arm_watcher_wrapper.sh" ] && echo 0 || echo 1)"
# C-path: arm through an EXISTING wrapper — armed ONLY on V,V,V; any '-'/empty/missing
# field -> loud verdict, never armed, never a silent no-duty claim.
r4_arm() {  # r4_arm <tag> <rt> <jl> <hd> -> RC/OUT
  f1prov_fixture
  cat > "$PSERV/arm_watcher_wrapper.sh" <<WRAP
#!/bin/bash
WATCHER_WATCHED="$2|$3|$4" SERVED_DIR="$PSERV"
echo "\$\$" > "$PSERV/watcher.pid"
date +%s > "$PSERV/watcher.started"
exec sleep 3600
WRAP
  chmod 700 "$PSERV/arm_watcher_wrapper.sh"
  printf '999999\n' > "$PSERV/watcher.pid"; printf '1766080860\n' > "$PSERV/watcher.started"
  INSTR=$(instr_for r4c-$1)
  S="$PSERV"; FXSTATE="$PDIR/state.db"
  "$CC" "$PSERV" hash-pin >/dev/null 2>&1
  f1_run
}
r4_arm vvv "$R4V" "$ROOT/r4-writer.jsonl" handle-v
assert "r4c_vvv_armed" "1" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")" "$(tail -3 "$ROOT/f1-out")"
kill "$(cat "$PSERV/watcher.pid" 2>/dev/null)" 2>/dev/null || true
r4_arm vvd "$R4V" "$ROOT/r4-writer.jsonl" "-"
assert "r4c_vvd_no_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")"
assert "r4c_vvd_loud" "1" "$(grep -cE 'REFUSED|DEGRADED|no-duty|not readiness|incomplete' "$ROOT/f1-out")"
r4_arm eve "$R4V" "" ""
assert "r4c_eve_no_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")"
assert "r4c_eve_loud" "1" "$(grep -cE 'REFUSED|DEGRADED|no-duty|not readiness|incomplete' "$ROOT/f1-out")"
# LEGACY all-dash arms (ddd/mig below): intended NO-DUTY per contract — the arm through
# an existing wrapper must never arm on a dash triplet and must stay LOUD
# (REFUSED/DEGRADED/incomplete); both legs assert exactly that. Unchanged.
r4_arm ddd "-" "-" "-"
assert "r4c_ddd_no_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")"
assert "r4c_ddd_loud" "1" "$(grep -cE 'REFUSED|DEGRADED|no-duty|not readiness|incomplete' "$ROOT/f1-out")"
r4_arm ede "-" "" "handle-v"
assert "r4c_ede_no_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")"
assert "r4c_ede_loud" "1" "$(grep -cE 'REFUSED|DEGRADED|no-duty|not readiness|incomplete' "$ROOT/f1-out")"
# --- migration: old defective wrapper ('-|-|-') + full-triplet re-provision -> the
# wrapper is UPGRADED in place (single WATCHER_WATCHED line, real values, no duplicates)
# and the SAME reconcile arms through it.
# LEGACY migration arm (mig): the dash triplet wrapper is the OLD DEFECTIVE shape; the
# contract intent is loud no-arm, then the full re-provision below upgrades it in place.
# The leg asserts exactly that (no armed + loud + upgrade). Unchanged.
r4_arm mig "-" "-" "-"
assert "r4m_mig_no_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")"
assert "r4m_mig_loud" "1" "$(grep -cE 'REFUSED|DEGRADED|not readiness|incomplete|defective' "$ROOT/f1-out")"
OUT=$(bash "$PROV" provision "$PSERV" "$R4V" "$ROOT/r4-writer.jsonl" handle-v test-chat 2>&1)
assert "r4m_wrap" "1" "$([ -f "$PSERV/arm_watcher_wrapper.sh" ] && echo 1 || echo 0)"
assert "r4m_nodash" "0" "$(grep -c -- '-|-' "$PSERV/arm_watcher_wrapper.sh" 2>/dev/null)"
assert "r4m_single_line" "1" "$(grep -c 'WATCHER_WATCHED=' "$PSERV/arm_watcher_wrapper.sh")"
assert "r4m_real_values" "1" "$(grep -c "WATCHER_WATCHED=\"$R4V|$ROOT/r4-writer.jsonl|handle-v\"" "$PSERV/arm_watcher_wrapper.sh")"
printf '999999\n' > "$PSERV/watcher.pid"; printf '1766080860\n' > "$PSERV/watcher.started"
f1_run
assert "r4m_rearmed" "1" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")" "$(tail -3 "$ROOT/f1-out")" "after a full valid re-provision (in-place re-pin) the arm succeeds"
kill "$(cat "$PSERV/watcher.pid" 2>/dev/null)" 2>/dev/null || true
# --- duty-present + wrapper-absent = pending duty, NEVER a no-duty claim (G2 honesty)
f1prov_fixture
printf "ARO_WATCH_RUN_TREE='%s'\n" "$R4V" >> "$PSERV/campaign-chat.env"
printf "ARO_WATCH_WRITER_JSONL='%s'\n" "$ROOT/r4-writer.jsonl" >> "$PSERV/campaign-chat.env"
printf "ARO_WATCH_WRITER_HANDLE='%s'\n" "handle-v" >> "$PSERV/campaign-chat.env"
printf '999999\n' > "$PSERV/watcher.pid"; printf '1766080860\n' > "$PSERV/watcher.started"
INSTR=$(instr_for r4-duty)
S="$PSERV"; FXSTATE="$PDIR/state.db"
"$CC" "$PSERV" hash-pin >/dev/null 2>&1
f1_run
assert "r4d_not_noduty" "0" "$(grep -c 'no writer duty derivable' "$ROOT/f1-out")" "duty pins present -> the no-duty wording is FORBIDDEN"
assert "r4d_loud" "1" "$(grep -c 'pending duty' "$ROOT/f1-out")" "duty present + wrapper absent = ONE operator-actionable pending-duty verdict"
assert "r4d_not_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")"
# --- REPAIR-4 mini-fix legs (aro_evidence/t4/repair4_red/mini_red.sh mirror) ---
# (q) a duty-pin VALUE containing a single quote must REFUSE loudly BEFORE any artifact is
# written: rc!=0, NO wrapper instantiated, and the SERVED env file stays byte-sourceable
# (the hygiene case-pattern must match a REAL quote byte — an empty class never fires).
r4_mk
R4OUT=$(bash "$PROV" provision "$PSERV" "$R4V" "$ROOT/r4-writer.jsonl" "test'chat" test-chat 2>&1); R4RC=$?
assert "r4q_refuse_rc" "2" "$R4RC" "$(printf '%s' "$R4OUT" | tail -1)"
assert_contains "r4q_loud" "duty value for writer-handle is unrepresentable in the duty grammar" "$(printf '%s' "$R4OUT")" "the refuse names the offending field and the deny reason (REPAIR-6 duty-grammar validator message)"
assert "r4q_nowrap" "1" "$([ -f "$PSERV/arm_watcher_wrapper.sh" ] && echo 0 || echo 1)" "a refused quote-bearing value instantiates NOTHING"
assert "r4q_env_uncorrupted" "0" "$(bash -c ". '$PSERV/campaign-chat.env' >/dev/null 2>&1"; echo $?)" "the served env file must remain sourceable (no unterminated quote written)"
# (ci) INDENTED (real-template-shape, two-space) wrappers are classified by the SAME gate:
# a COMPLETE indented triplet ARMS (column-0 and indented forms treated equally); an
# INCOMPLETE indented triplet gets the loud wrapper-incomplete REFUSE naming the states.
r4_arm_ci() {  # r4_arm_ci <tag> <triplet> — indented wrapper in the template's exec-env shape
  f1prov_fixture
  cat > "$PSERV/arm_watcher_wrapper.sh" <<WRAP
#!/bin/bash
  WATCHER_WATCHED="$2" \
  echo "\$\$" > "$PSERV/watcher.pid"
  printf '%s' "\$(date +%s)" > "$PSERV/watcher.started"
  sleep 3600
WRAP
  chmod 700 "$PSERV/arm_watcher_wrapper.sh"
  printf '999999\n' > "$PSERV/watcher.pid"; printf '1766080860\n' > "$PSERV/watcher.started"
  INSTR=$(instr_for r4ci-$1)
  S="$PSERV"; FXSTATE="$PDIR/state.db"
  "$CC" "$PSERV" hash-pin >/dev/null 2>&1
  f1_run
}
r4_arm_ci ok "$R4V|$ROOT/r4-writer.jsonl|handle-v"
assert "r4ci_complete_armed" "1" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")" "$(tail -3 "$ROOT/f1-out")" "a COMPLETE indented triplet arms — column-0 and indented forms are treated equally"
kill "$(cat "$PSERV/watcher.pid" 2>/dev/null)" 2>/dev/null || true
r4_arm_ci bad "$R4V|-|handle-v"
assert "r4ci_incomplete_no_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")"
assert_contains "r4ci_incomplete_loud" "incomplete watcher duty triplet in existing wrapper" "$(cat "$ROOT/f1-out")" "an INCOMPLETE indented triplet is caught by the completeness gate, naming the field states"
# --- REPAIR-5 SYSTEMATIC duty-value legs (deny-set once per char; exact round-trip of a
# space/Cyrillic path; refuse-leaves-no-artifacts; export-prefix grammar parity) ---
# (5A) each deny-set char once: provision REFUSES rc!=0 naming the field, NO wrapper, no
# env append, env stays sourceable. Values ride printf %b so escapes are literal bytes.
r5_deny() {  # r5_deny <lbl> <bash-printf-escaped-value>
  r4_mk
  R5OUT=$(env -i PATH="$PATH" HOME="$HOME" bash "$PROV" provision "$PSERV" "$R4V" "$ROOT/r5-w.jsonl" "$(printf '%b' "$2")" test-chat 2>&1); R5RC=$?
  assert "r5A_${1}_refused_rc" "2" "$R5RC" "$(printf '%s' "$R5OUT" | tail -1)"
  assert_contains "r5A_${1}_named_field" "duty value for writer-handle" "$(printf '%s' "$R5OUT")" "the refuse names the offending field"
  assert "r5A_${1}_nowrap" "1" "$([ -f "$PSERV/arm_watcher_wrapper.sh" ] && echo 0 || echo 1)" "refuse mutates nothing: no wrapper"
  assert "r5A_${1}_no_pins" "0" "$(grep -c '^ARO_WATCH_' "$PSERV/campaign-chat.env" 2>/dev/null)" "refuse mutates nothing: no env duty-pin append"
  assert "r5A_${1}_env_sourceable" "0" "$(bash -c ". '$PSERV/campaign-chat.env' >/dev/null 2>&1"; echo $?)" "served env stays byte-sourceable after the refuse"
}
r5_deny dq   'va"lue'
r5_deny pipe 'va|lue'
r5_deny dollar 'va$lue'
r5_deny backtick 'va`lue'
r5_deny backslash 'va\\lue'
r5_deny cr   'va\rlue'
r5_deny lf   'va\nlue'
r5_deny sq   "va'lue"
r5_deny tab  'va\tlue'
# (5B) legit space/Cyrillic/unicode values PROVISION and round-trip EXACTLY: the sourced
# env pin and the wrapper WATCHER_WATCHED field both carry the identical original string.
r5_round() {  # r5_round <lbl> <jsonl-value> <handle-value>
  r4_mk
  R5OUT=$(bash "$PROV" provision "$PSERV" "$R4V" "$2" "$3" test-chat 2>&1); R5RC=$?
  assert "r5B_${1}_rc0" "0" "$R5RC" "$(printf '%s' "$R5OUT" | tail -2)"
  R5GOT=$(env -i bash -c ". '$PSERV/campaign-chat.env' >/dev/null 2>&1; printf '%s' \"\$ARO_WATCH_WRITER_JSONL\"")
  assert "r5B_${1}_env_roundtrip" "$2" "$R5GOT" "sourced env pin carries the EXACT original value"
  R5WW=$(grep -o 'WATCHER_WATCHED="[^"]*"' "$PSERV/arm_watcher_wrapper.sh" | head -1)
  assert "r5B_${1}_wrapper_line" "WATCHER_WATCHED=\"$R4V|$2|$3\"" "$R5WW" "wrapper duty line carries the EXACT original values"
}
r5_round space "/tmp/my-trees/дерево-путь.jsonl" "term-händle"
r5_round cyr    "/tmp/деревья/путь.jsonl" "handle-путь"
r5_round uni    "/tmp/ünïcodé.jsonl" "händlé"
# (5C) controller-side export-prefix classification parity: an EXISTING wrapper whose
# duty line is export-prefixed (any leading indent, optional trailing continuation) is
# classified by the SAME extraction grammar as the provisioner re-pin extractor: a
# COMPLETE triplet is NOT refused as 'unparsable/multi-line' — it passes the
# completeness gate and reaches the arm (the spawn fires; the export grammar itself
# cannot exec — bash consumes the command word after an export assignment as a NAME
# argument — so the arm's confirm window decides, honestly). An INCOMPLETE
# export-prefixed triplet gets the loud wrapper-incomplete REFUSE, never an arm.
r5_arm_exp() {  # r5_arm_exp <tag> <triplet> — export-prefixed wrapper, continuation form
  f1prov_fixture
  cat > "$PSERV/arm_watcher_wrapper.sh" <<WRAP
#!/bin/bash
  export WATCHER_WATCHED="$2" \
  exec "$BIN/fake-bounded"
WRAP
  chmod 700 "$PSERV/arm_watcher_wrapper.sh"
  printf '999999\n' > "$PSERV/watcher.pid"; printf '1766080860\n' > "$PSERV/watcher.started"
  INSTR=$(instr_for r5x-$1)
  S="$PSERV"; FXSTATE="$PDIR/state.db"
  "$CC" "$PSERV" hash-pin >/dev/null 2>&1
  f1_run
}
r5_arm_exp ok "$R4V|$ROOT/r4-writer.jsonl|handle-v"
assert "r5C_exp_complete_no_incomplete_refuse" "0" "$(grep -c 'incomplete watcher duty triplet in existing wrapper' "$ROOT/f1-out")" "a COMPLETE export-prefixed triplet is classified by the SAME grammar (not 'unparsable/multi-line')"
assert "r5C_exp_complete_spawn_fired" "1" "$(grep -cE 'WATCHER: (armed|arm REFUSED not-confirmed)' "$ROOT/f1-out")" "$(tail -3 "$ROOT/f1-out")" "the completeness gate PASSED the complete export-prefixed triplet — the arm reached the spawn/confirm window"
assert "r5C_exp_complete_no_unparsable" "0" "$(grep -c 'wrapper-unparsable' "$ROOT/f1-out")" "no foreign-shape refusal for a parsable export-prefixed line"
kill "$(cat "$PSERV/watcher.pid" 2>/dev/null)" 2>/dev/null || true
r5_arm_exp bad "$R4V|-|handle-v"
assert "r5C_exp_incomplete_no_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")"
assert_contains "r5C_exp_incomplete_loud" "incomplete watcher duty triplet in existing wrapper" "$(cat "$ROOT/f1-out")" "an export-prefixed INCOMPLETE triplet is classified by the SAME completeness gate (parity), never armed"
# --- REPAIR-6 (option B, operator-approved): STRICT IN-GRAMMAR duty validation ----------
# (6A) TWIN EQUIVALENCE (MANDATORY, NON-VACUOUS): the controller and provisioner carry
# duty validators whose duty_ok bodies must behave IDENTICALLY and match the approved
# per-cell contract. Extraction is a VERBATIM byte-range capture (awk line-range from
# `duty_ok() {` through the closing `}`) — NO de-indent, so the embedded multi-line
# python payload keeps its exact bytes (the previous whitespace-stripping extraction
# broke the payload's indentation -> IndentationError -> all-deny twins -> identical-but-
# meaningless verdicts: the vacuous-leg bug class). A payload-integrity guard makes that
# class a HARD leg FAIL; any extraction/sourcing/execution failure of EITHER twin is a
# leg FAIL (ERR), never interpreted as a legitimate deny. The matrix runs the SAME 16
# cells through BOTH twins: each twin must match the per-cell EXPECTED verdict AND the
# twins must agree with each other. Mutation proofs inside the leg context (isolated
# copies) show the machinery DETECTS: one allow-all twin (divergence), identical
# all-deny twins (expected-check failure), originals still passing (restore).
R6_PROV="$HERE/provision_served.sh"
r6_extract_twin() {  # r6_extract_twin <src> <out> -> rc0 iff a non-empty duty_ok body was captured verbatim
  awk '/duty_ok\(\) \{/{f=1} f{print} f&&/^[[:space:]]*\}[[:space:]]*$/{exit}' "$1" > "$2"
  [ -s "$2" ] && return 0 || return 1
}
R6_TDIR="$ROOT/r6-twin"; mkdir -p "$R6_TDIR"
r6_extract_twin "$CC" "$R6_TDIR/twin_controller.sh"; R6_CC_X=$?
r6_extract_twin "$R6_PROV" "$R6_TDIR/twin_provisioner.sh"; R6_PROV_X=$?
assert "r6A_twin_extraction_ok" "0" "$((R6_CC_X + R6_PROV_X))" "verbatim twin extraction succeeds in BOTH files (non-empty duty_ok body captured)"
R6_GUARD_BAD=0
for f in "$R6_TDIR/twin_controller.sh" "$R6_TDIR/twin_provisioner.sh"; do
  if ! grep -q '^    v = base64' "$f" || grep -q '^v = base64' "$f"; then R6_GUARD_BAD=$((R6_GUARD_BAD+1)); fi
done
assert "r6A_twin_payload_intact" "0" "$R6_GUARD_BAD" "python payload bytes intact in BOTH extracted bodies ('^    v = base64' present, '^v = base64' absent — de-indent would be the vacuous all-deny leg)"
r6_verdict() {  # r6_verdict <body-file> <raw-value> -> allow|deny|ERR (ERR = sourcing/execution failure — NEVER read as deny)
  local body="$1" v="$2" rc
  bash -n "$body" 2>/dev/null || { echo ERR; return; }
  . "$body" 2>/dev/null || { echo ERR; return; }
  duty_ok "$v" 2>/dev/null; rc=$?
  if [ "$rc" -eq 0 ]; then echo allow; elif [ "$rc" -eq 1 ]; then echo deny; else echo ERR; fi
}
# 16-cell shared matrix; EXPECTED per the approved contract: the allowlist class over
# Unicode letters/digits (+ / . _ ~ @ + , : % ( ) [ ]) — valid charset incl.
# Cyrillic/unicode letters -> allow; space, ', ", |, $, backtick, backslash, CR, LF, tab,
# EMPTY -> deny; '-' is the no-duty marker -> allow.
R6_VALS=(
  '/tmp/деревья-доказательство/сеанс-писатель.jsonl'   # 0 valid Cyrillic
  '/tmp/ünïcode-писатель.jsonl'                        # 1 valid unicode letters
  '/tmp/pl aces/w.jsonl'                               # 2 space
  'val"ue'                                             # 3 double quote
  "val'ue"                                             # 4 single quote
  'va|lue'                                             # 5 pipe
  'va$lue'                                             # 6 dollar
  'va`lue'                                             # 7 backtick
  'va\lue'                                             # 8 backslash
  $'va\rlue'                                           # 9 CR
  $'va\nlue'                                           # 10 LF
  $'va\tlue'                                           # 11 tab
  ''                                                   # 12 EMPTY (contract: DENY)
  '-'                                                  # 13 no-duty marker
  '/tmp/1234/refs.jsonl'                               # 14 plain valid
  '/tmp/w"[0-9].jsonl'                                 # 15 quote bytes in class chars
)
R6_EXP=( allow allow deny deny deny deny deny deny deny deny deny deny deny allow allow deny )
r6_matrix() {  # r6_matrix <body-file> -> "<i>:<verdict>" per cell
  local body="$1" i
  for i in "${!R6_VALS[@]}"; do echo "$i:$(r6_verdict "$body" "${R6_VALS[$i]}")"; done
}
R6_CC_M=$(r6_matrix "$R6_TDIR/twin_controller.sh")
R6_PROV_M=$(r6_matrix "$R6_TDIR/twin_provisioner.sh")
R6_CELL_FAIL=0
R6_DIVERGE=0
for i in "${!R6_VALS[@]}"; do
  E="${R6_EXP[$i]}"
  C="$(printf '%s\n' "$R6_CC_M" | sed -n "$((i+1))p" | cut -d: -f2)"
  P="$(printf '%s\n' "$R6_PROV_M" | sed -n "$((i+1))p" | cut -d: -f2)"
  [ "$C" = "$E" ] || { R6_CELL_FAIL=$((R6_CELL_FAIL+1)); echo "R6-CELL-MISMATCH controller cell$i: expected [$E] got [$C]"; }
  [ "$P" = "$E" ] || { R6_CELL_FAIL=$((R6_CELL_FAIL+1)); echo "R6-CELL-MISMATCH provisioner cell$i: expected [$E] got [$P]"; }
  [ "$C" = "$P" ] || { R6_DIVERGE=$((R6_DIVERGE+1)); echo "R6-TWIN-DIVERGENCE cell$i: controller [$C] vs provisioner [$P]"; }
done
assert "r6A_twin_matrix_contract" "0" "$R6_CELL_FAIL" "16-cell shared matrix: BOTH twins match the approved per-cell EXPECTED verdicts (Cyrillic/unicode/valid -> allow; space/quotes/pipe/dollar/backtick/backslash/CR/LF/tab/EMPTY -> deny; '-' -> allow); ERR = FAIL, never deny"
assert "r6A_twins_agree" "0" "$R6_DIVERGE" "the twins give IDENTICAL verdicts on every cell"
# --- MUTATION PROOFS (leg context; isolated copies — the real twins stay untouched) ---
# M1: ONE twin mutated to allow-all -> the twins DIVERGE on a deny value (detected)
sed 's/v is not None and re\.fullmatch(r"[^"]*", v)/True/' "$R6_TDIR/twin_controller.sh" > "$R6_TDIR/m1_controller.sh"
M1_C="$( ( . "$R6_TDIR/m1_controller.sh" 2>/dev/null; duty_ok 'va|lue' >/dev/null 2>&1; echo $? ) )"
M1_P="$( ( . "$R6_TDIR/twin_provisioner.sh" 2>/dev/null; duty_ok 'va|lue' >/dev/null 2>&1; echo $? ) )"
assert "r6A_mut1_allow_all_diverges" "0" "$([ "$M1_C" != "$M1_P" ] && echo 0 || echo 1)" "mutating ONE twin to allow-all must be DETECTED as divergence (rc $M1_C vs $M1_P on 'va|lue')"
# M2: BOTH twins mutated identically to all-deny -> they agree with each other but FAIL
# the per-cell EXPECTED check (a valid value must be allow) — the vacuous-leg class
# (identical-but-meaningless) is DETECTED.
r6_mut_all_deny() { sed 's/v is not None and re\.fullmatch(r"[^"]*", v)/False/' "$1"; }
r6_mut_all_deny "$R6_TDIR/twin_controller.sh" > "$R6_TDIR/m2_controller.sh"
r6_mut_all_deny "$R6_TDIR/twin_provisioner.sh" > "$R6_TDIR/m2_provisioner.sh"
M2_C="$( ( . "$R6_TDIR/m2_controller.sh" 2>/dev/null; duty_ok '/tmp/x.jsonl' >/dev/null 2>&1; echo $? ) )"
M2_P="$( ( . "$R6_TDIR/m2_provisioner.sh" 2>/dev/null; duty_ok '/tmp/x.jsonl' >/dev/null 2>&1; echo $? ) )"
assert "r6A_mut2_all_deny_vs_expected" "0" "$([ "$M2_C" -ne 0 ] && [ "$M2_P" -ne 0 ] && echo 0 || echo 1)" "identical all-deny twins must FAIL the per-cell expected comparison (cell0 valid value must be allow; got rc $M2_C/$M2_P)"
# M3: the ORIGINALS still pass after the isolated mutation copies ran (restore proof)
M3_C="$( ( . "$R6_TDIR/twin_controller.sh" 2>/dev/null; duty_ok '/tmp/1234/refs.jsonl' >/dev/null 2>&1; echo $? ) )"
M3_P="$( ( . "$R6_TDIR/twin_provisioner.sh" 2>/dev/null; duty_ok '/tmp/1234/refs.jsonl' >/dev/null 2>&1; echo $? ) )"
assert "r6A_mut3_restored_originals_pass" "0" "$([ "$M3_C" -eq 0 ] && [ "$M3_P" -eq 0 ] && echo 0 || echo 1)" "the un-mutated originals still ALLOW a valid value after the mutation copies ran (rc $M3_C/$M3_P)"
# (6A2) the controller's PROVISION path itself agrees with its own twin: provision a
# deny-byte value and a valid value and confirm rc 2 / rc 0 (provisioner-side verdicts
# already covered by 5A/6B; this pins the CONSUMER side).
# (6B) strict allowlist: SPACE is unrepresentable (repair-5 semantics REVERTED by the
# operator directive); exotic-but-legal space-free values PROVISION and round-trip.
r4_mk
R6OUT=$(bash "$PROV" provision "$PSERV" "$R4V" "/tmp/my log.jsonl" "test-chat" test-chat 2>&1); R6RC=$?
assert "r6B_space_refused_rc" "2" "$R6RC" "$(printf '%s' "$R6OUT" | tail -1)" "CRITICAL-1: space is unrepresentable in the duty grammar — refused"
assert_contains "r6B_space_named" "duty value for writer-jsonl is unrepresentable in the duty grammar" "$(printf '%s' "$R6OUT")"
assert "r6B_space_no_pins" "0" "$(grep -c '^ARO_WATCH_' "$PSERV/campaign-chat.env" 2>/dev/null)" "refusal precedes any served mutation"
assert "r6B_space_nowrap" "1" "$([ -f "$PSERV/arm_watcher_wrapper.sh" ] && echo 0 || echo 1)"
r4_mk
R6OUT=$(bash "$PROV" provision "$PSERV" "$R4V" "/tmp/деревья/путь.jsonl" "händlé" test-chat 2>&1); R6RC=$?
assert "r6B_cyrillic_rc0" "0" "$R6RC" "$(printf '%s' "$R6OUT" | tail -1)" "space-free Unicode stays LEGAL and round-trips"
R6WW=$(grep -o 'WATCHER_WATCHED="[^"]*"' "$PSERV/arm_watcher_wrapper.sh" | head -1)
assert "r6B_cyrillic_wrapper_line" "WATCHER_WATCHED=\"$R4V|/tmp/деревья/путь.jsonl|händlé\"" "$R6WW"
# (6C) site 2 — hand-edited deny-byte ARO_WATCH_* pins never reach instantiation; the
# refusal is LOUD (REFUSED/DEGRADED) and names the offending field.
r6_pin_recon() {  # r6_pin_recon <tag> — pins (incl. one deny-byte jsonl) + stale pid, one reconcile
  f1prov_fixture
  printf "ARO_WATCH_RUN_TREE='%s'\n" "$R4V" >> "$PSERV/campaign-chat.env"
  printf "ARO_WATCH_WRITER_JSONL='/tmp/w\"x.jsonl'\n" >> "$PSERV/campaign-chat.env"
  printf "ARO_WATCH_WRITER_HANDLE='test-chat'\n" >> "$PSERV/campaign-chat.env"
  printf '999999\n' > "$PSERV/watcher.pid"; printf '1766080860\n' > "$PSERV/watcher.started"
  INSTR=$(instr_for r6p-$1)
  S="$PSERV"; FXSTATE="$PDIR/state.db"
  "$CC" "$PSERV" hash-pin >/dev/null 2>&1
  f1_run
}
r6_pin_recon he
assert "r6C_pin_no_instantiation" "0" "$([ -f "$PSERV/arm_watcher_wrapper.sh" ] && echo 1 || echo 0)" "hand-edited deny-byte pins must not instantiate a wrapper"
assert "r6C_pin_loud" "1" "$(grep -cE 'REFUSED|DEGRADED' "$ROOT/f1-out")" "CRITICAL-2: the recovery-read refusal is loud (he_loud mirror)"
assert_contains "r6C_pin_names_field" "ARO_WATCH_WRITER_JSONL pin is outside the duty grammar" "$(cat "$ROOT/f1-out")"
assert "r6C_pin_no_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")"
# (6D) site 3 — deny bytes inside an existing wrapper's WATCHER_WATCHED fields are caught
# by the completeness gate with the named refusal, never armed.
r6_wrap_recon() {  # r6_wrap_recon <tag> <triplet>
  f1prov_fixture
  cat > "$PSERV/arm_watcher_wrapper.sh" <<WRAP
#!/bin/bash
WATCHER_WATCHED="$2" \
exec "$BIN/fake-bounded"
WRAP
  chmod 700 "$PSERV/arm_watcher_wrapper.sh"
  printf '999999\n' > "$PSERV/watcher.pid"; printf '1766080860\n' > "$PSERV/watcher.started"
  INSTR=$(instr_for r6w-$1)
  S="$PSERV"; FXSTATE="$PDIR/state.db"
  "$CC" "$PSERV" hash-pin >/dev/null 2>&1
  f1_run
}
r6_wrap_recon deny "$R4V|/tmp/w x.jsonl|handle-v"
assert "r6D_wrapdeny_no_armed" "0" "$(grep -c 'WATCHER: armed' "$ROOT/f1-out")"
assert_contains "r6D_wrapdeny_loud" "incomplete watcher duty triplet in existing wrapper" "$(cat "$ROOT/f1-out")" "deny bytes inside wrapper fields are caught by the completeness gate"
assert_contains "r6D_wrapdeny_deny_state" "state deny = a field byte is outside the duty grammar" "$(cat "$ROOT/f1-out")"
r6_wrap_recon ok "$R4V|/tmp/w-x.jsonl|handle-v"
assert "r6D_wrapok_armed_or_window" "1" "$(grep -cE 'WATCHER: (armed|arm REFUSED not-confirmed)' "$ROOT/f1-out")" "$(tail -3 "$ROOT/f1-out")" "an in-grammar wrapper still passes the gate (no over-refusal)"
kill "$(cat "$PSERV/watcher.pid" 2>/dev/null)" 2>/dev/null || true
echo
echo "SUMMARY: PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[ "$FAIL" -eq 0 ]
