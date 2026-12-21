#!/usr/bin/env bash
# provision_pair.sh — fd r6 provisioning-time OBSERVER for the same-chat identifier pair
# (plans/autonomy-restore/aro_evidence/t1/F_D_pair_contract.md + F_D_samechat_ADDENDUM).
#
# Usage: provision_pair.sh <served-dir> <send_chat_id> [campaign_id]
#
# <send_chat_id> is the runtime target the controller may address (the served
# CAMPAIGN_CHAT_ID pin). The script OBSERVES (read-only) the штатная-chain facts binding
# the TWO ids and writes <served>/provisioned_pair.json (0600) ONLY when the chain closes:
#   route side:  the gateway sessions row (HERMES_STATE_DB, mode=ro) for chat_id =
#                HERMES_CHAT_ID (the gateway's own local id = the controller's resolution
#                pin / the id-space of the durable lookups, sessions.chat_id).
#   send side:   the orca agent-session record (orca agent-session-domain.db, mode=ro)
#                whose GENERATED adopted_native_id EQUALS that route id — the live-verified
#                same-chat chain (ADDENDUM: adopted_native_id == sessions.chat_id ==
#                route_chat_id; a cross-chat forgery fails structurally because B's record
#                carries B's OWN gateway chat, never A). The record's session_id is the
#                observed send-session probe, recorded in provenance.send_probe.
# Pin agreement is REQUIRED (fail-closed): route must equal the served HERMES_CHAT_ID pin
# and send_chat_id must equal the served CAMPAIGN_CHAT_ID pin — the pair never invents
# values the served env does not carry. A single-id deployment (HERMES_CHAT_ID absent, or
# route == send) has nothing to bind: exit 2, NO file (the controller falls back to the
# legacy single-pin behavior for such dirs).
#
# NO writes to any database: both stores are opened read-only (file:...?mode=ro).
# Failure (non-zero, NO file written) whenever the chain does not close or a read is
# ambiguous — provisioning never fabricates a pair.
# This script is what the canonical provisioner (provision_served.sh) calls on
# pair-gate surfaces at START; the controller only CONSUMES.
set -euo pipefail
SERVED="${1:?usage: provision_pair.sh <served-dir> <send_chat_id> [campaign_id]}"
SEND_ID="${2:?usage: provision_pair.sh <served-dir> <send_chat_id> [campaign_id]}"
CID_ARG="${3:-}"
case "$SEND_ID" in *[!A-Za-z0-9_-]*|"") echo "FATAL: send_chat_id outside [A-Za-z0-9_-]+: '$SEND_ID'" >&2; exit 2;; esac

ENV_FILE="$SERVED/campaign-chat.env"
[ -f "$ENV_FILE" ] || { echo "FATAL: campaign-chat.env missing: $ENV_FILE" >&2; exit 2; }
# same trust-anchor hygiene as the controller: ambient values must never steer a pin.
unset CAMPAIGN_CHAT_ID ORCA_ASAR_DIR CHAT_SEND_JS ORCA_USER_DATA_PATH ORCA_CLI_PATH \
  ORCA_RUNTIME_ID HERMES_STATE_DB HERMES_CHAT_ID CAMPAIGN_AUTO_PAUSE_TOKEN \
  CAMPAIGN_HERMES_BIN CAMPAIGN_STATE_PATH INSTALL_TEST_MODE ARO_RECONCILE_SKIP_CRON \
  SCHED_TZ ARO_CAMPAIGN_ID ORCA_SESSION_DB 2>/dev/null || true
. "$ENV_FILE" || { echo "FATAL: cannot source $ENV_FILE (missing/malformed/bad quoting)" >&2; exit 2; }
for pin in CAMPAIGN_CHAT_ID HERMES_STATE_DB; do
  [ -n "${!pin:-}" ] || { echo "FATAL: required pin $pin is unset/empty" >&2; exit 2; }
done
[ -f "$HERMES_STATE_DB" ] || { echo "FATAL: HERMES_STATE_DB not pinned or missing: $HERMES_STATE_DB" >&2; exit 2; }
case "${CAMPAIGN_ID:-$CID_ARG}" in
  "") CAMPAIGN_ID="$CAMPAIGN_CHAT_ID";;
  *) CAMPAIGN_ID="${CAMPAIGN_ID:-$CID_ARG}";;
esac
case "$CAMPAIGN_ID" in *[!A-Za-z0-9_-]*) echo "FATAL: campaign id outside [A-Za-z0-9_-]+: $CAMPAIGN_ID" >&2; exit 2;; esac

ORCA_DB="${ORCA_SESSION_DB:-$HOME/Library/Application Support/orca/agent-session-domain.db}"
# single-id shape: no HERMES_CHAT_ID pin (or it equals the addressed id) -> nothing to
# bind, no pair file (the controller keeps today's single-pin behavior for such dirs).
[ -n "${HERMES_CHAT_ID:-}" ] || { echo "FATAL: no HERMES_CHAT_ID pin — single-id gateway-routed shape, nothing to bind; no pair written" >&2; exit 2; }
ROUTE_CAND="$HERMES_CHAT_ID"
case "$ROUTE_CAND" in *[!A-Za-z0-9_-]*|"") echo "FATAL: route candidate outside [A-Za-z0-9_-]+: '$ROUTE_CAND'" >&2; exit 2;; esac
[ "$ROUTE_CAND" != "$SEND_ID" ] || { echo "FATAL: route == send_chat_id ($SEND_ID) — nothing to bind; this is the single-id shape, no pair file is provisioned" >&2; exit 2; }
# the observed send target must be the SERVED campaign pin (never an invented value)
[ "$SEND_ID" = "$CAMPAIGN_CHAT_ID" ] || { echo "FAIL: send_chat_id $SEND_ID does not equal the served CAMPAIGN_CHAT_ID pin $CAMPAIGN_CHAT_ID — pin disagreement, no pair written" >&2; exit 1; }

TS="$(python3 -c 'import datetime;print(datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"))')"

# --- observation 1: the gateway sessions row for the candidate route (read-only) ---
# (.mode line: one "col = value" pair per line — the sqlite3 default list mode pipes
# multi-column rows as '|'-joined SINGLE lines)
GROW="$(printf ".mode line\n.param init\n.param set :chat '%s'\nSELECT id, COALESCE(chat_id,''), COALESCE(chat_type,'') FROM sessions WHERE chat_id = :chat ORDER BY started_at DESC LIMIT 1;\n" "$ROUTE_CAND" \
  | sqlite3 "file:${HERMES_STATE_DB}?mode=ro" 2>/dev/null)" \
  || { echo "FAIL: gateway sessions read failed (state db busy/locked/corrupt) — no pair written" >&2; exit 1; }
GW_ROW_ID="$(printf '%s\n' "$GROW" | sed -n 's/^ *id = //p')"
GW_CHAT_ID="$(printf '%s\n' "$GROW" | sed -n "s/^ *COALESCE(chat_id,'') = //p")"
GW_PLATFORM="$(printf '%s\n' "$GROW" | sed -n "s/^ *COALESCE(chat_type,'') = //p")"
[ "$GW_CHAT_ID" = "$ROUTE_CAND" ] || { echo "FAIL: no gateway sessions row for chat_id $ROUTE_CAND — the route leg of the chain does not close (no pair written)" >&2; exit 1; }
case "$GW_ROW_ID" in *[!A-Za-z0-9_-]*|"") echo "FAIL: gateway row id malformed ('${GW_ROW_ID:0:24}…') — no pair written" >&2; exit 1;; esac
[ -n "$GW_PLATFORM" ] || GW_PLATFORM="local"

# --- observation 2: the orca record ADOPTING the route (read-only; the send side) ---
[ -f "$ORCA_DB" ] || { echo "FAIL: orca session db missing: $ORCA_DB — no pair written" >&2; exit 1; }
PROW="$(printf ".mode line\n.param init\n.param set :route '%s'\nSELECT session_id FROM agent_session_records WHERE adopted_native_id = :route;\n" "$ROUTE_CAND" \
  | sqlite3 "file:${ORCA_DB}?mode=ro" 2>/dev/null)" \
  || { echo "FAIL: orca agent_session_records read failed — no pair written" >&2; exit 1; }
N_ROWS="$(printf '%s\n' "$PROW" | grep -c '^ *session_id = ' || true)"
PROBE_SID="$(printf '%s\n' "$PROW" | sed -n 's/^ *session_id = //p' | head -1)"
case "$N_ROWS" in
  1) ;;
  0) echo "FAIL: chain does not close: NO orca record adopts route $ROUTE_CAND (the send session never bound this gateway chat) — no pair written" >&2; exit 1;;
  *) echo "FAIL: ambiguous chain: $N_ROWS orca records adopt route $ROUTE_CAND — provisioning refuses an ambiguous binding (no pair written)" >&2; exit 1;;
esac
case "$PROBE_SID" in *[!0-9A-Za-z_-]*|"") echo "FAIL: observed orca session id malformed ('${PROBE_SID:0:24}…') — no pair written" >&2; exit 1;; esac

# --- write the artifact (0600, atomic tmp+rename+dir-fsync, same discipline as pause_origin) ---
python3 - "$SERVED/provisioned_pair.json" "$CAMPAIGN_ID" "$ROUTE_CAND" "$SEND_ID" "$TS" \
  "$GW_ROW_ID" "$GW_CHAT_ID" "$GW_PLATFORM" "$PROBE_SID" <<'PY'
import json, os, sys
path, cid, route, send, ts, gid, gchat, gplatform, probe_sid = sys.argv[1:]
rec = {
    "campaign_id": cid,
    "route_chat_id": route,
    "send_chat_id": send,
    "provisioned_at": ts,
    "provenance": {
        "created_by": "provision_pair.sh",
        "gateway_row_seen": {"chat_id": gchat, "session_id": gid,
                             "platform": gplatform, "observed_at": ts},
        "send_probe": {"session_id": probe_sid, "observed_at": ts},
    },
}
tmp = path + ".tmp.%d" % os.getpid()
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(rec, f, indent=1); f.flush(); os.fsync(f.fileno())
os.replace(tmp, path)
dfd = os.open(os.path.dirname(path) or ".", os.O_RDONLY)
try: os.fsync(dfd)
finally: os.close(dfd)
PY
chmod 600 "$SERVED/provisioned_pair.json" 2>/dev/null || true
echo "PROVISION-PAIR ok: $SERVED/provisioned_pair.json (route $ROUTE_CAND = send $SEND_ID via orca session $PROBE_SID, same-chat closure observed)"