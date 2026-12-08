#!/bin/bash
# orca_runtime_resolver.sh — resolve the REAL Orca parameters for a chat, bound to the
# chat's VERIFIED runtime id (no default-profile guessing).
#
# Usage: orca_runtime_resolver.sh <runtime-id> <out-env-file>
#  - <runtime-id>   the runtime id VERIFIED for this chat (orca agent show <own-session>
#                   -> _meta.runtimeId; pinned by the dispatch in served/runtime.json)
#  - <out-env-file> written as shell assignments with single-quoted values; the consumer
#                   SOURCES the file (no eval of command output), so paths with spaces are safe:
#                     ORCA_CLI_PATH='/Users/…/orca'
#                     ORCA_PROFILE_DIR='/Users/…/Application Support/orca'
#                     ORCA_RUNTIME_PID='<live pid>'
# Candidate profiles: the default userData dir plus every ORCA_USER_DATA_PATH found in the
# environment of running Orca desktop processes. The profile whose orca-runtime.json carries
# the verified runtime id AND a live pid wins. No match -> exit 2 (no blind fallback).
set -u
RUNTIME_ID="${1:-}"
OUT="${2:-}"
[ -n "$RUNTIME_ID" ] && [ -n "$OUT" ] || { echo "usage: $0 <runtime-id> <out-env-file>" >&2; exit 2; }

# 1) CLI path: PATH first, then standard install locations.
CLI="$(command -v orca 2>/dev/null)"
if [ -z "${CLI:-}" ]; then
  for c in "$HOME/.local/bin/orca" /opt/homebrew/bin/orca /usr/local/bin/orca; do
    [ -x "$c" ] && CLI="$c" && break
  done
fi
[ -z "${CLI:-}" ] && { echo "ERROR: orca CLI not found" >&2; exit 2; }

# 2) Candidate profile dirs: default userData + every ORCA_USER_DATA_PATH of running
#    Orca desktop processes (covers test/secondary instances).
#    `ps eww` flattens the env to one whitespace-separated line: a value with spaces
#    (e.g. "/Users/…/Application Support/orca") splinters into continuation tokens that
#    do NOT look like NAME=VALUE. Re-join those into the previous token, then pick the
#    ORCA_USER_DATA_PATH values.
CANDIDATES="$(mktemp)"
printf '%s\n' "$HOME/Library/Application Support/orca" >> "$CANDIDATES"
for pid in $(pgrep -f "Orca.app/Contents/MacOS/Orca" 2>/dev/null); do
  ps eww -p "$pid" 2>/dev/null | awk 'NF {
    line = ""
    for (i = 1; i <= NF; i++) {
      if ($i ~ /^[A-Za-z_][A-Za-z_0-9]*=/) { if (line) print line; line = $i }
      else line = line " " $i
    }
    if (line) print line
  }' | grep '^ORCA_USER_DATA_PATH=' | cut -d= -f2- >> "$CANDIDATES"
done

# 3) Match: orca-runtime.json with the verified runtime id and a live pid.
MATCH=""
RUNTIME_PID=""
while IFS= read -r dir; do
  [ -f "$dir/orca-runtime.json" ] || continue
  rid="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("runtimeId",""))' "$dir/orca-runtime.json" 2>/dev/null)"
  rpid="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("pid",""))' "$dir/orca-runtime.json" 2>/dev/null)"
  if [ "$rid" = "$RUNTIME_ID" ] && [ -n "$rpid" ] && kill -0 "$rpid" 2>/dev/null \
    && PCMD="$(ps -ww -p "$rpid" -o command= 2>/dev/null)" \
    && case "$PCMD" in
      # the candidate's command line must look like the pinned runtime's OWN orca
      # invocation: names the resolved CLI binary, or is the Orca desktop binary,
      # or carries an orca-named binary token — not merely any Orca.app-ish process.
      *"$CLI"*|*Orca\.app/Contents/MacOS/Orca*) true;;
      *) printf '%s' "$PCMD" | grep -Eq '(^|[ /])orca(-[A-Za-z0-9]+)*( |$)';;
    esac; then
    # kill -0 only proves SOME process owns the pid: a recycled pid on a stale orca-runtime.json
    # must not shadow live instances (r5 R4). Mismatch -> candidate skipped as stale.
    MATCH="$dir"; RUNTIME_PID="$rpid"; break
  fi
done < "$CANDIDATES"
rm -f "$CANDIDATES"

[ -z "$MATCH" ] && { echo "ERROR: no live profile matches runtime id $RUNTIME_ID" >&2; exit 2; }

# 4) Quoted env file — consumer sources it; no eval.
#    Values are escaped for the single-quoted shell context: every literal '
#    becomes '\'' (close-quote, escaped literal, reopen) so a profile dir like
#    /Users/x/it's-quoted/prof round-trips byte-exact when the consumer sources
#    the file (and arm_watcher_wrapper.template stays injection-safe).
esc_squoted() {  # esc_squoted <value> -> value safe inside '...'
  # every literal ' becomes '\'' (close-quote, escaped literal, reopen). Built
  # with a loop, NOT ${v//\'/…}: the patsub replacement-quoting rules differ
  # between bash 3.2 (macOS /bin/bash, the production runner) and 5.x.
  local v="$1" out=""
  while [ "$v" != "${v/*\'*/x}" ]; do
    out="$out${v%%\'*}'\''"
    v="${v#*\'}"
  done
  printf '%s' "$out$v"
}

# 5) Atomic write with EXPLICIT failure exits. Under `set -u` (no `set -e`) a { … }
#    group's exit status is only its LAST command — a failed statement followed by a
#    successful one inside the same group would MASK the failure. Every failure path
#    here ends in its own `exit`, and a stale env file is never left consumable.
write_env() {
  { printf "ORCA_CLI_PATH='%s'\n" "$(esc_squoted "$CLI")"
    printf "ORCA_PROFILE_DIR='%s'\n" "$(esc_squoted "$MATCH")"
    printf "ORCA_RUNTIME_PID='%s'\n" "$(esc_squoted "$RUNTIME_PID")"
  } > "${OUT}.tmp.$$" \
    || { rm -f "${OUT}.tmp.$$" 2>/dev/null; echo "ERROR: cannot write env file $OUT — aborting so a STALE env file is never consumed" >&2; exit 2; }
  if [ -d "$OUT" ]; then
    rm -f "${OUT}.tmp.$$" 2>/dev/null
    echo "ERROR: env file target $OUT is an existing directory" >&2; exit 2
  fi
  mv -f "${OUT}.tmp.$$" "$OUT" \
    || { rm -f "${OUT}.tmp.$$" 2>/dev/null; echo "ERROR: cannot write env file $OUT — aborting so a STALE env file is never consumed" >&2; exit 2; }
}
write_env
echo "resolved: profile=$MATCH pid=$RUNTIME_PID" >&2
