#!/bin/bash
# omp_cleanwrap.sh - relaunch omp with Orca-injected --extension flags stripped.
#
# Verified workaround for the omp boot deadlock: `orca terminal create` injects
# "--extension <path>/extensions/orca-agent-status.ts" into the omp argv BEFORE
# the flags you passed, so a trailing --no-extensions does NOT neutralize it and
# the injected extension can hang boot forever at "Connecting to MCP servers".
# Verify the actual argv first (`ps -ww -p <pid> -o args=`): if the injection is
# present, point the terminal-create command at this wrapper instead of omp:
#
#   orca terminal create --worktree name:<wt> \
#     --command "/path/to/omp_cleanwrap.sh --model <id> --no-extensions" --json
#
# Requires omp on PATH (resolve the absolute binary if it is not). With the
# extension stripped the TUI renders a near-empty alt-screen - that is expected;
# prove readiness via session-JSONL growth, never by screen text.

# DEPLOY: @OVERLAY_PATH@ below is a placeholder that MUST be substituted with the
# absolute path to skills/acd/templates/writer-omp-overlay.yml before use
# (same pattern as @RESOLVER_PATH@/@BOUNDED_WATCHER@ in
# templates/arm_watcher_wrapper.template, substituted by the provisioner; raw
# "@OVERLAY_PATH@" stays in the fork source). PI_CONFIG_FILES is an omp overlay
# queue: any pre-existing value is APPENDED to (the overlay goes last), never
# replaced. If the literal placeholder survives to runtime, this wrapper prints
# a LOUD stderr warning and continues — omp then hard-errors on the missing
# overlay file (documented behavior), so the failure is self-explaining.

OMP_BIN="$(command -v omp || echo /Users/alexshoub/.local/bin/omp)"
args=()
while [ $# -gt 0 ]; do
  if [ "$1" = "--extension" ]; then shift 2; else args+=("$1"); shift; fi
done
export PI_CONFIG_FILES="${PI_CONFIG_FILES:+$PI_CONFIG_FILES:}@OVERLAY_PATH@"
# non-fatal LOUD warning when the deploy substitution never happened: omp then
# hard-errors on the missing overlay file, and the failure is self-explaining.
# The sentinel is SPLIT so a global @OVERLAY_PATH@ text replace cannot rewrite the
# pattern itself (a raw literal here ALWAYS matched, warning on every good launch).
sentinel="@OVERLAY""_PATH@"
case "$PI_CONFIG_FILES" in
  *"$sentinel"*)
    echo "WARNING [omp_cleanwrap.sh]: PI_CONFIG_FILES still contains the literal placeholder — deploy substitution (writer-omp-overlay.yml path) was NOT applied; omp will fail on the missing overlay file." >&2;;
esac
exec "$OMP_BIN" "${args[@]}"
