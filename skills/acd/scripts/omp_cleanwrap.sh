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
# prove readiness via serena logs + session-JSONL growth, never by screen text.

OMP_BIN="$(command -v omp || echo /Users/alexshoub/.local/bin/omp)"
args=()
while [ $# -gt 0 ]; do
  if [ "$1" = "--extension" ]; then shift 2; else args+=("$1"); shift; fi
done
exec "$OMP_BIN" "${args[@]}"
