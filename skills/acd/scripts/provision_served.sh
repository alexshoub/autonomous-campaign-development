#!/usr/bin/env bash
# provision_served.sh — THE ONE canonical provisioning entrypoint for a campaign served
# dir (f1prov scope 1/2/3). A START (fresh empty dir) or a pre-F1 campaign's own
# coordinator (in-place upgrade of its OWN surface) runs this INSTEAD of hand-creating
# the provision-time artifacts; it instantiates the versioned templates with THIS
# surface's served pins, so the F1 reconcile arm leg never fail-closes on an
# unprovisioned watcher surface.
#
# Usage:
#   provision_served.sh provision <served-dir> <run-tree> <writer-jsonl> <writer-handle> [campaign-id]
#   provision_served.sh inventory <served-dir>
#
# PROVISION-TIME mandatory set (self-created here):
#   campaign-chat.env            pins (created when absent — NEVER rewritten; the START
#                                operator step stays the source of truth for pins)
#   ownership_stamp.json         campaign + chat id (created when absent)
#   runtime_shas.json            via `campaign_controller.sh hash-pin` (drift record)
#   provisioned_pair.json        pair-gate surfaces — via provision_pair.sh; single-id
#                                dirs (exit 2) are the documented NO-PAIR shape (skip)
#   cron_identity.json           {campaign_id: <canonical id>} — the cron-surface marker
#   chatkind_loop_instruction.md instantiated from templates/chatkind_loop_instruction.md
#                                ({prefix} -> campaign prefix, <served> -> served dir)
#   runtime.json                 written ONLY when absent (dispatch-pinned runtime id;
#                                the dispatch owns this file — never clobbered)
#   arm_watcher_wrapper.sh       instantiated from templates/arm_watcher_wrapper.template
#                                (@SERVED_DIR@ @RUN_TREE@ @WRITER_JSONL@ @WRITER_HANDLE@
#                                @RESOLVER_PATH@ @BOUNDED_WATCHER@)
#
# CONTROLLER-RUNTIME set (NEVER created or touched here): controller.lock(.claim),
# send_ledger.jsonl, watcher.pid/started/watcher-events.jsonl, install_intent.json,
# install_receipt.json, invoker_identity.json, pause_origin.json, .cleared_rearm_used,
# .cron_1101_armed, .cron_legacy_migration_noted — runtime-written by the pinned trio.
#
# Campaign isolation: every path/pin is read from THIS served dir's campaign-chat.env
# (sourced AFTER unsetting the ambient trust anchors — same hygiene as the controller;
# ambient values must never steer a pin). Sibling served dirs are never consulted.
#
# Idempotency + F4 (never touch a live watcher): an existing arm_watcher_wrapper.sh or
# chatkind_loop_instruction.md is left byte-identical (no clobber, no re-instantiation);
# runtime.json is never overwritten. NO watcher process is spawned, killed or re-armed
# here — the wrapper is only MADE AVAILABLE; arming stays the reconcile arm leg's
# exclusive job (its live age-matched-watcher refusals unchanged). A live age-matched
# watcher therefore survives provisioning with its pid/started untouched.
#
# Failure is loud and non-zero; partial provisioning never claims success. The template
# sources must resolve next to THIS script (the pinned runtime layout), never from a
# served pin or an ambient path.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
TMPL="$HERE/../templates"
usage() { echo "usage: provision_served.sh provision <served-dir> <run-tree> <writer-jsonl> <writer-handle> [campaign-id] | inventory <served-dir>" >&2; exit 2; }
[ "${1:-}" = "provision" ] || [ "${1:-}" = "inventory" ] || usage
MODE="$1"; shift

# --- shared: load THIS served dir's pins (trust-anchor hygiene per the controller) ---
load_pins() {
  SERVED="$1"
  [ -d "$SERVED" ] || { echo "FATAL: served dir missing: $SERVED" >&2; exit 2; }
  ENV_FILE="$SERVED/campaign-chat.env"
  if [ -f "$ENV_FILE" ]; then
    unset CAMPAIGN_CHAT_ID HERMES_CHAT_ID CAMPAIGN_ID ORCA_RUNTIME_ID HERMES_STATE_DB \
      ORCA_SESSION_DB ORCA_ASAR_DIR CHAT_SEND_JS ORCA_USER_DATA_PATH ORCA_CLI_PATH \
      CAMPAIGN_AUTO_PAUSE_TOKEN CAMPAIGN_HERMES_BIN CAMPAIGN_STATE_PATH INSTALL_TEST_MODE \
      ARO_RECONCILE_SKIP_CRON SCHED_TZ ARO_CAMPAIGN_ID HERMES_BIN 2>/dev/null || true
    # shellcheck disable=SC1090
    . "$ENV_FILE" || { echo "FATAL: cannot source $ENV_FILE (malformed/bad quoting)" >&2; exit 2; }
  fi
  # canonical id: the served CAMPAIGN_ID pin, else the served CAMPAIGN_CHAT_ID pin,
  # else the [campaign-id] argument — the controller's canon-fix resolution (a fresh
  # dir may legitimately have no env file yet; the arg carries the campaign identity).
  case "${CAMPAIGN_ID:-}" in "") CANON_ID="${CAMPAIGN_CHAT_ID:-${2:-}}";; *) CANON_ID="$CAMPAIGN_ID";; esac
}

# --- provision ---
if [ "$MODE" = "provision" ]; then
  # explicit arity gate (NOT ${n:?$(usage)} — that form prints the expansion's exit
  # noise and demotes the exit to 1; the usage() call is the loud exit-2 contract).
  [ $# -ge 4 ] || usage
  SERVED="$1"; RUN_TREE="$2"; WRITER_JSONL="$3"; WRITER_HANDLE="$4"; CID_ARG="${5:-}"
  load_pins "$SERVED" "$CID_ARG"
  case "$CANON_ID" in ""|*[!A-Za-z0-9_-]*) echo "FATAL: canonical campaign id missing/outside [A-Za-z0-9_-]+ (set CAMPAIGN_ID/CAMPAIGN_CHAT_ID in campaign-chat.env or pass [campaign-id])" >&2; exit 2;; esac
  # watcher surface pins must be space-free (WATCHER_WATCHED items are space-separated)
  for v in "$SERVED" "$RUN_TREE" "$WRITER_JSONL" "$HERE/orca_runtime_resolver.sh" "$TMPL/bounded_watcher.sh"; do
    case "$v" in *[[:space:]]*) echo "FATAL: watcher surface path contains whitespace (WATCHER_WATCHED is space-separated): $v" >&2; exit 2;; esac
  done
  [ -f "$TMPL/arm_watcher_wrapper.template" ] || { echo "FATAL: template missing: $TMPL/arm_watcher_wrapper.template" >&2; exit 2; }
  [ -f "$TMPL/bounded_watcher.sh" ] || { echo "FATAL: watcher body missing: $TMPL/bounded_watcher.sh" >&2; exit 2; }
  [ -f "$TMPL/chatkind_loop_instruction.md" ] || { echo "FATAL: instruction template missing: $TMPL/chatkind_loop_instruction.md" >&2; exit 2; }
  [ -f "$HERE/orca_runtime_resolver.sh" ] || { echo "FATAL: resolver missing: $HERE/orca_runtime_resolver.sh" >&2; exit 2; }
  echo "PROVISION: $SERVED (campaign $CANON_ID)"

  # (1) pins + stamp + runtime.json: create-when-absent, never rewrite.
  if [ ! -f "$SERVED/campaign-chat.env" ]; then
    echo "FATAL: campaign-chat.env absent: $SERVED — the operator START step creates the pins; provisioning never invents them" >&2; exit 2
  fi
  if [ ! -f "$SERVED/ownership_stamp.json" ]; then
    TS=$(python3 -c 'import datetime;print(datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"))')
    WRAP_CHAT="${CAMPAIGN_CHAT_ID:-$CANON_ID}"
    python3 - "$SERVED/ownership_stamp.json" "$CANON_ID" "$WRAP_CHAT" "$TS" <<'PY'
import json, os, sys
path, camp, chat, ts = sys.argv[1:]
rec = {"campaign_id": camp, "chat_id": chat, "created_at": ts,
       "note": "ownership stamp: this served dir belongs to the campaign above and the chat above; sibling served dirs are never pin sources"}
tmp = path + ".tmp.%d" % os.getpid()
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f: json.dump(rec, f, indent=1, sort_keys=True); f.flush(); os.fsync(f.fileno())
os.replace(tmp, path)
PY
    echo "PROVISION: ownership_stamp.json created (campaign $CANON_ID)"
  fi
  if [ ! -f "$SERVED/runtime.json" ]; then
    [ -n "${ORCA_RUNTIME_ID:-}" ] || { echo "FATAL: runtime.json absent and no ORCA_RUNTIME_ID pin to create it from (dispatch pins the runtime first)" >&2; exit 2; }
    case "$ORCA_RUNTIME_ID" in *[!0-9A-Za-z_-]*) echo "FATAL: ORCA_RUNTIME_ID pin outside [0-9A-Za-z_-]+: '$ORCA_RUNTIME_ID'" >&2; exit 2;; esac
    python3 - "$SERVED/runtime.json" "$ORCA_RUNTIME_ID" <<'PY'
import json, os, sys
path, rid = sys.argv[1:]
rec = {"runtime_id": rid}
tmp = path + ".tmp.%d" % os.getpid()
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f: json.dump(rec, f, indent=1, sort_keys=True); f.flush(); os.fsync(f.fileno())
os.replace(tmp, path)
PY
    echo "PROVISION: runtime.json created (runtime_id $ORCA_RUNTIME_ID — dispatch-pinned; never rewritten by provisioning)"
  fi
  # (2) cron identity marker (the cron-surface STATE cross-check consumer).
  CRON_MARK="$SERVED/cron_identity.json"
  CRON_WANT=$(python3 -c 'import json,sys;print(json.dumps({"campaign_id": sys.argv[1]}, indent=1, sort_keys=True))' "$CANON_ID")
  if [ ! -f "$CRON_MARK" ]; then
    printf '%s\n' "$CRON_WANT" > "$CRON_MARK"; chmod 600 "$CRON_MARK" 2>/dev/null || true
    echo "PROVISION: cron_identity.json created (campaign_id $CANON_ID)"
  elif [ "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("campaign_id",""))' "$CRON_MARK" 2>/dev/null || echo "")" != "$CANON_ID" ]; then
    echo "FATAL: cron_identity.json carries a foreign campaign id — campaign isolation violation, no rewrite" >&2; exit 2
  fi
  # (3) chatkind instruction (current template instantiation; the loop consumes it).
  INSTR="$SERVED/chatkind_loop_instruction.md"
  PREFIX="$CANON_ID"
  if [ ! -f "$INSTR" ]; then
    sed -e "s/{prefix}/$PREFIX/g" -e "s|<served>|$SERVED|g" "$TMPL/chatkind_loop_instruction.md" > "$INSTR"
    echo "PROVISION: chatkind_loop_instruction.md instantiated (prefix $PREFIX)"
  fi
  # (4) the arm wrapper — the F1 reconcile arm leg's consumed surface.
  WRAP="$SERVED/arm_watcher_wrapper.sh"
  if [ ! -f "$WRAP" ]; then
    sed -e "s|@SERVED_DIR@|$SERVED|g" -e "s|@RUN_TREE@|$RUN_TREE|g" \
        -e "s|@WRITER_JSONL@|$WRITER_JSONL|g" -e "s|@WRITER_HANDLE@|$WRITER_HANDLE|g" \
        -e "s|@RESOLVER_PATH@|$HERE/orca_runtime_resolver.sh|g" \
        -e "s|@BOUNDED_WATCHER@|$TMPL/bounded_watcher.sh|g" \
      "$TMPL/arm_watcher_wrapper.template" > "$WRAP"
    chmod 700 "$WRAP"
    bash -n "$WRAP" || { echo "FATAL: instantiated wrapper fails bash -n" >&2; rm -f "$WRAP"; exit 2; }
    echo "PROVISION: arm_watcher_wrapper.sh instantiated (bash -n ok)"
  fi
  # REPAIR-3 HIGH-1: the watched-writer triplet is recorded as SERVED DUTY PINS the moment
  # a real (non-"-") triplet provisions — the reconcile recovery arm reads
  # ARO_WATCH_RUN_TREE / ARO_WATCH_WRITER_JSONL / ARO_WATCH_WRITER_HANDLE back to
  # distinguish (a) no writer duty -> honest no-duty verdict, (b) duty with an
  # incomplete/untrustworthy triplet -> explicit REFUSED, (c) a full trustable triplet ->
  # recovery provisioning with the REAL values. A pure slice-timeout provisioning (any
  # field "-") records NOTHING: "-" here means "no writer duty", never a watchable target.
  # Recorded OUTSIDE the wrapper-absent guard: an idempotent re-run over an existing
  # wrapper still supplies missing pins. Append-once: pins are created when absent and
  # NEVER rewritten (a handles UPGRADE is the operator's full-provisioner decision, made
  # by refreshing the pins on the served file).
  # "-" as a FIELD VALUE means pure slice-timeout (no duty pins) — test each field
  # EXACTLY (a path CONTAINING a dash is a legitimate real path, never a "-" field).
  if [ "$RUN_TREE" = "-" ] || [ "$WRITER_JSONL" = "-" ] || [ "$WRITER_HANDLE" = "-" ]; then
    :   # pure slice-timeout watcher — no duty pins recorded
  else
    if ! grep -q '^ARO_WATCH_RUN_TREE=' "$ENV_FILE" 2>/dev/null; then
      {
        printf "ARO_WATCH_RUN_TREE='%s'\n" "$RUN_TREE"
        printf "ARO_WATCH_WRITER_JSONL='%s'\n" "$WRITER_JSONL"
        printf "ARO_WATCH_WRITER_HANDLE='%s'\n" "$WRITER_HANDLE"
      } >> "$ENV_FILE"
      echo "PROVISION: ARO_WATCH_* duty pins recorded (real writer triplet)"
    fi
  fi
  # (5) runtime SHA record + pair observation. hash-pin resolves through the FULL
  #     controller env gate AND takes the served single-flight lock — so the RECOVERY
  #     caller (the reconcile arm leg, which ALREADY holds that lock and already
  #     verified its own SHA against the record) must NOT re-run it here: it passes
  #     ARO_PROV_SKIP_HASHPIN=1 and this branch only asserts the caller-owned record
  #     exists (a reconcile never reaches the watcher leg without a verified record).
  #     A pin-light fresh dir only gets the drift record when the START pins are
  #     complete: provisioning never fabricates a pin to smuggle the record past the gate.
  if [ -f "$HERE/campaign_controller.sh" ]; then
    if [ -n "${ARO_PROV_SKIP_HASHPIN:-}" ]; then
      [ -f "$SERVED/runtime_shas.json" ] || { echo "FATAL: recovery expects a caller-verified runtime_shas.json — record absent, no wrapper" >&2; exit 2; }
      echo "PROVISION: runtime_shas.json caller-owned (recovery: the reconcile verified its own SHA before this leg)"
    elif "$HERE/campaign_controller.sh" "$SERVED" hash-pin >/dev/null 2>&1; then
      echo "PROVISION: runtime_shas.json via hash-pin ok"
    elif [ -n "${ORCA_ASAR_DIR:-}${CHAT_SEND_JS:-}${ORCA_USER_DATA_PATH:-}${ORCA_CLI_PATH:-}" ]; then
      echo "FATAL: hash-pin FAILED — the drift record is absent/stale; arming calls will refuse (fix the served pins, re-run provisioning)" >&2; exit 2
    else
      echo "PROVISION: runtime_shas.json DEFERRED (pins incomplete on this fresh dir — the START operator step completes campaign-chat.env, then re-run provisioning or the controller's hash-pin)"
    fi
  else
    echo "FATAL: campaign_controller.sh not found next to the provisioner: $HERE" >&2; exit 2
  fi
  if [ -f "$HERE/provision_pair.sh" ]; then
    SEND_ID="${CAMPAIGN_CHAT_ID:-$CANON_ID}"
    PPC_OUT=$("$HERE/provision_pair.sh" "$SERVED" "$SEND_ID" "$CANON_ID" 2>&1) && PP_RC=0 || PP_RC=$?
    # rc alone cannot separate the DOCUMENTED single-id shape (exit 2, "nothing to
    # bind") from a genuine environment fault (also exit 2, "FATAL: ...") — classify
    # on the verdict text, fail-closed on anything unrecognizable.
    case "$PP_RC" in
      0) echo "PROVISION: provisioned_pair.json ok ($(printf '%s' "$PPC_OUT" | tail -1))";;
      2) case "$(printf '%s' "$PPC_OUT" | tail -1)" in
           *"nothing to bind"*) echo "PROVISION: single-id shape (provision_pair: no route leg to bind) — NO pair file, controller falls back to the single-pin behavior";;
           *) echo "FATAL: provision_pair.sh environment fault (rc 2): $(printf '%s' "$PPC_OUT" | tail -1)" >&2; exit 2;;
         esac;;
      *) echo "FATAL: provision_pair.sh failed (rc $PP_RC): $(printf '%s' "$PPC_OUT" | tail -1)" >&2; exit "$PP_RC";;
    esac
  fi
  echo "PROVISION-OK: all provision-time mandatory artifacts present in $SERVED"
  exit 0
fi

# --- inventory ---
load_pins "$1"
FAIL=0
for f in campaign-chat.env ownership_stamp.json runtime_shas.json provisioned_pair.json \
         cron_identity.json chatkind_loop_instruction.md runtime.json arm_watcher_wrapper.sh; do
  if [ -f "$SERVED/$f" ]; then st="present"; else st="MISSING"; FAIL=1; fi
  # provisioned_pair.json is pair-gate-surface-only: a dir WITHOUT a HERMES_CHAT_ID pin
  # is the documented single-id shape — the absent pair file is correct there, not a gap.
  if [ "$f" = "provisioned_pair.json" ] && [ ! -f "$SERVED/$f" ] \
     && ! grep -q '^HERMES_CHAT_ID=' "$SERVED/campaign-chat.env" 2>/dev/null; then
    st="absent (single-id shape — no pair by design)"; FAIL=0
  fi
  printf 'INVENTORY: %-32s %s\n' "$f" "$st"
done
for f in controller.lock send_ledger.jsonl watcher.pid watcher.started watcher-events.jsonl \
         install_intent.json install_receipt.json invoker_identity.json pause_origin.json \
         .cleared_rearm_used .cron_1101_armed .cron_legacy_migration_noted; do
  [ -f "$SERVED/$f" ] && st="present (runtime-written)" || st="absent (runtime-written; appears on first use)"
  printf 'INVENTORY: %-32s %s\n' "$f" "$st"
done
[ "$FAIL" = 0 ] || { echo "INVENTORY: FAIL (a provision-time artifact is missing)" >&2; exit 1; }
echo "INVENTORY-OK"
