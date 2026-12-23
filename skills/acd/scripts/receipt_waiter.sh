#!/bin/bash
# receipt_waiter.sh — aro t3 BOUNDED tracked waiter for the scheduler's terminal receipt
# (W2 guaranteed wake; PLAN directive 12; fence F6). Spawned DETACHED (or as a Hermes
# `terminal(background=true, notify_on_complete=true)` tracked process) right after an
# install attempt is armed; the process EXIT is the wake — the tracked terminal fires
# notify_on_complete and the gateway opens a new coordinator turn carrying the verdict line.
#
# Usage: receipt_waiter.sh <served-dir> <attempt-id> [budget-secs]
#   <served-dir>   the served dir holding install_intent.json / install_receipt.json
#   <attempt-id>   THE attempt id (uuid) this waiter waits for. The receipt is THE
#                  attempt's only when its top-level `attempt_id` field matches
#                  (directive 12: receipt bound to attempt id — a STALE receipt left by
#                  an earlier concluded run on the same served dir never wakes us).
#   [budget-secs]  optional positional total-poll budget; default WAITER_BUDGET_SECS,
#                  else INSTALL_BUDGET_SECS + 300 (scheduler budget + F6 margin)
#
# Knobs (validated; a bad knob = fail-closed verdict, never a wild loop):
#   WAITER_POLL_SECS    poll interval, bare non-negative decimal (default 5; tests use
#                       small values — r6 M5 lesson: fixtures reset their knob env at
#                       cell start)
#   WAITER_BUDGET_SECS  total poll budget, bare positive integer (default as above)
#
# Verdict contract — EXACTLY ONE verdict line per run, then exit (single-shot; a
# re-run with the same args is idempotent and may repeat the same verdict):
#   RECEIPT-FOUND <attempt-id> <status>       rc 0 — THE attempt's receipt landed
#   NO-RECEIPT-TIMEOUT <attempt-id>           rc 4 — budget burnt with no receipt
#                                             attributable to THE attempt id (incl. a
#                                             receipt with NO attempt_id field: a
#                                             pre-binding receipt cannot be
#                                             attributed, so it never wakes us)
#   WAITER-FAIL-CLOSED <attempt-id> <reason>  rc 2 — usage/pin fault; see below
# A kill -9 of the WAITER prints nothing (untrappable) — the designed outcome for that
# case is the SURVIVING carrier's verdict (probe d: duplicate waiters / kill -9 produce
# no wake loops and exactly one verdict). TERM/HUP/INT emit NO-RECEIPT-TIMEOUT (bounded
# exit: the wait ended without an attributable receipt).
#
# Identity (consumed t1 fact: a detached child on this host inherits NO HERMES_SESSION_*
# — probe aro_evidence/t1/PROBES.md detached_env.txt): the waiter reads the SERVED PINS
# ONLY — invoker_identity.json (chat_id snapshot) and ownership_stamp.json (campaign id,
# directive 20). Missing/unreadable/unparsable served dir or pins = fail-closed (rc 2 +
# verdict line). Ambient env is NEVER consulted. The waiter NEVER sends, NEVER arms a
# timer, NEVER re-arms itself (F6: no wake loops — re-arming is the coordinator's duty
# and happens only while an install attempt is actually in flight; a wake that finds
# nothing to do is the coordinator's one quiet reply, not this process's concern).
# stdlib only (bash + python3 stdlib); no gateway/core/config surface is touched.
set -eu
SERVED="${1:-}"; AID="${2:-}"; BUDGET_ARG="${3:-}"

# --- single-verdict discipline: every exit path emits EXACTLY ONE line via verdict() ---
VERDICT_EMITTED=0
verdict() {  # verdict <rc> <line> — idempotent guard keeps the single-shot contract
  [ "$VERDICT_EMITTED" = "0" ] || return 0
  VERDICT_EMITTED=1
  printf '%s\n' "$2"
  exit "$1"
}
fail_closed() {  # fail_closed <reason> — rc 2 + verdict line (identity/usage contract)
  verdict 2 "WAITER-FAIL-CLOSED ${AID:-?} $1"
}
on_signal() {  # bounded exit on TERM/HUP/INT: the timeout verdict is the honest form
  verdict 4 "NO-RECEIPT-TIMEOUT ${AID:-?}"
}
trap 'on_signal' TERM HUP INT
trap 'rm -f "${WAITER_TMP_OUT:-}" 2>/dev/null; true' EXIT

# --- usage (fail-closed verdict, never a bare usage abort) ---
[ -n "$SERVED" ] || fail_closed "usage: receipt_waiter.sh <served-dir> <attempt-id> [budget-secs]"
[ -n "$AID" ] || fail_closed "usage: receipt_waiter.sh <served-dir> <attempt-id> [budget-secs] (empty attempt-id)"

# --- knobs (validated before any use; same bare-number discipline as the scheduler) ---
POLL="${WAITER_POLL_SECS:-5}"
case "$POLL" in ""|*[!0-9.]|*.*.*|.*|*.) fail_closed "WAITER_POLL_SECS must be a bare non-negative decimal, got '$POLL'";; esac
if [ -n "$BUDGET_ARG" ]; then BUDGET="$BUDGET_ARG"; else BUDGET="${WAITER_BUDGET_SECS:-}"; fi
# A2/OCR MED-4: INSTALL_BUDGET_SECS is validated as a RAW STRING (pure-bash case pattern,
# install_scheduler.sh discipline) BEFORE any arithmetic — the old `$(( ))`-first order let
# a name-like value ('banana') crash the expansion under set -e with NO verdict line, made
# the fallback silently compute 0+300, and read a leading-zero value as OCTAL (010 -> 8).
# The F6 default (1800+300) only ever participates as a validated bare-integer literal.
if [ -z "$BUDGET" ]; then
  case "${INSTALL_BUDGET_SECS:-1800}" in
    *[!0-9]*) fail_closed "INSTALL_BUDGET_SECS must be a bare positive integer, got '${INSTALL_BUDGET_SECS:-}'";;
  esac
  case "${INSTALL_BUDGET_SECS:-1800}" in
    0) fail_closed "INSTALL_BUDGET_SECS must be a bare positive integer, got '0'";;
  esac
  case "${INSTALL_BUDGET_SECS:-1800}" in
    0[0-9]*) fail_closed "INSTALL_BUDGET_SECS must be a bare positive integer (no leading zeros), got '${INSTALL_BUDGET_SECS:-1800}'";;
  esac
  # A3/MED-1: bound BEFORE arithmetic. A digit-count overflow passes every pattern above,
  # then the $(( )) either ABORTS under set -eu with rc 1 and NO verdict (bash 5.0-5.1
  # "value too great for base" — the silent abort this fix eliminates) or SILENTLY WRAPS
  # to a garbage value (bash 5.2+: 99999999999999999999999 -> 200376420520689963,
  # reproduced on this host: the waiter looped effectively forever with no verdict).
  # 8+ digits => fail-closed; accepted max 9999999 (~115.7 days) far above any real budget
  # (default 1800+300); the +300 margin lands within the BUDGET-path backstop below.
  case "${INSTALL_BUDGET_SECS:-1800}" in
    *[1-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]*) fail_closed "INSTALL_BUDGET_SECS too large (max 9999999 secs), got '${INSTALL_BUDGET_SECS:-1800}'";;
  esac
  BUDGET=$(( ${INSTALL_BUDGET_SECS:-1800} + 300 ))   # F6: scheduler budget + margin
fi
case "$BUDGET" in ""|*[!0-9]*) fail_closed "budget must be a bare positive integer, got '$BUDGET'";; esac
# A3/MED-1: overflow backstop for the deadline math below ($(( SECONDS + BUDGET ))).
# The derived path (INSTALL_BUDGET_SECS + 300) tops out at 10000299, so the accepted max
# here is 99999999 (9+ digits => fail-closed) — still far below any int64 hazard.
case "$BUDGET" in *[1-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]*) fail_closed "budget too large (max 99999999 secs), got '$BUDGET'";; esac
[ "$BUDGET" -ge 1 ] || fail_closed "budget must be >= 1, got '$BUDGET'"

# --- identity: served pins ONLY, fail-closed on absence (consumed t1 fact, directive 20) ---
[ -d "$SERVED" ] || fail_closed "served-dir-missing"
[ -r "$SERVED" ] || fail_closed "served-dir-unreadable"
ID_SNAP="$SERVED/invoker_identity.json"
STAMP="$SERVED/ownership_stamp.json"
[ -f "$ID_SNAP" ] && [ -r "$ID_SNAP" ] || fail_closed "invoker_identity.json missing/unreadable — detached identity path fail-closed"
[ -f "$STAMP" ] && [ -r "$STAMP" ] || fail_closed "ownership_stamp.json missing/unreadable — campaign id carrier fail-closed"
WAITER_TMP_OUT="$(mktemp "${TMPDIR:-/tmp}/aro-waiter-pin.XXXXXX")" 2>/dev/null || fail_closed "mktemp-fault"
RW_ID="$ID_SNAP" RW_STAMP="$STAMP" RW_OUT="$WAITER_TMP_OUT" python3 - <<'PY' || fail_closed "pin check failed (python fault) — fail-closed"
import json, os
line = ""
try:
    chat = json.load(open(os.environ["RW_ID"])).get("chat_id", "")
    camp = json.load(open(os.environ["RW_STAMP"])).get("campaign_id", "")
    if isinstance(chat, str) and chat and isinstance(camp, str) and camp:
        line = "ok"
    else:
        line = "pin-unusable (empty chat_id/campaign_id)"
except Exception as e:
    line = "pin-unusable (%s: %s)" % (e.__class__.__name__, e)
fd = os.open(os.environ["RW_OUT"], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
try:
    os.write(fd, line.encode())
finally:
    os.close(fd)
PY
PIN_VERDICT="$(cat "$WAITER_TMP_OUT" 2>/dev/null || true)"
[ "$PIN_VERDICT" = "ok" ] || fail_closed "${PIN_VERDICT:-pin check produced no verdict — fail-closed}"

# --- bounded poll (F6: poll <= scheduler budget + margin; deadline math on SECONDS) ---
RECEIPT="$SERVED/install_receipt.json"
DEADLINE=$(( SECONDS + BUDGET ))

slice_sleep() {  # sleep $1 in <=0.5s slices, aborting early once the deadline passes; a
  # 0.2s MINIMUM floor — WAITER_POLL_SECS=0 must never busy-cycle the poll loop.
  local left="$1"
  [ "$(awk -v l="$left" 'BEGIN { print (l+0 < 0.2) }')" = "1" ] && left="0.2"
  while :; do
    [ "$SECONDS" -lt "$DEADLINE" ] || return 0
    if awk -v l="$left" 'BEGIN { exit !(l <= 0.5) }'; then sleep "$left"; return 0; fi
    sleep 0.5 42>&-
    left=$(awk -v l="$left" 'BEGIN { print l - 0.5 }')
  done
}

check_receipt() {  # check_receipt — emits "matched<TAB><status>" into WAITER_TMP_OUT when
  # the receipt is THE attempt's; empty output when absent/torn/foreign/unattributed.
  # A9 discipline: the emission is fd-written by python (polluted-host stdout noise
  # cannot ride a $() capture into the verdict).
  RW_RECEIPT="$RECEIPT" RW_AID="$AID" RW_OUT="$WAITER_TMP_OUT" python3 - <<'PY' || true
import json, os
line = ""
try:
    d = json.load(open(os.environ["RW_RECEIPT"]))   # absent or torn => not ours this poll
    if isinstance(d, dict) and d.get("attempt_id") == os.environ["RW_AID"]:
        line = "matched\t%s" % d.get("status", "unknown")
except Exception:
    line = ""
fd = os.open(os.environ["RW_OUT"], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
try:
    os.write(fd, line.encode())
finally:
    os.close(fd)
PY
}

while :; do
  check_receipt
  RECV="$(cat "$WAITER_TMP_OUT" 2>/dev/null || true)"
  case "$RECV" in
    "matched"$'\t'*)
      FOUND_STATUS="${RECV#*$'\t'}"
      [ -n "$FOUND_STATUS" ] || FOUND_STATUS="unknown"
      verdict 0 "RECEIPT-FOUND $AID $FOUND_STATUS"
      ;;
  esac
  [ "$SECONDS" -lt "$DEADLINE" ] || verdict 4 "NO-RECEIPT-TIMEOUT $AID"
  slice_sleep "$POLL"
done
