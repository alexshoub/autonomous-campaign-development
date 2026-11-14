# Read-only status inspection of a running campaign

How a NON-coordinator session (or a coordinator before re-arming anything) answers
"how much development work remains?" purely from disk - no watchers, no terminal
handles, no state writes. The running execution coordinator is the sole writer of
shared state; an inspection session must never create worktrees, spawn agents, or
re-arm monitoring.

## Where the state lives

- Campaign dir: `{repo}/plans/{campaign_name}/` - `{prefix}_PLANNING_STATE.json`
  (lifecycle, approval, merge strategy, DAG with per-task `operator_gates` and
  resolved `models`), `{prefix}_EXECUTION_LOG.md` (execution-owned progress
  narrative, appended per review round), `{prefix}_INTENT/RESEARCH/CRITIQUE/PLAN/`
  task files, and `{prefix}_HANDOFF.md` with the START prompt.
- Per-round briefs: `{repo}/plans/reviews/{prefix}-*.md`. Their mtimes are the
  fastest way to see where the loop is RIGHT NOW (the newest brief = the round
  currently in flight).
- Worktrees: `{orca workspaces}/{repo-slug}/{prefix}-campaign` and
  `{prefix}-{task_name}` children; task branches carry the fix-round commits.

## Inspection order

1. `PLANNING_STATE.json` - lifecycle, `dag.tasks` with `depends_on` and
   `operator_gates` (gates are decisions ONLY the operator can open; list them as
   pending, not blocked-by-code), resolved models, push policy.
2. Tail `EXECUTION_LOG.md` - per-task stage, review round count, last verdict,
   last dispatch. This is the authoritative progress record.
3. `ls -t plans/reviews/` - newest brief names the active round and task.
4. `git log --oneline` on the campaign branch (closed tasks = squash-merge
   commits) and on open task branches (commits past the last verdict = repair
   rounds landed but not yet re-reviewed).

Report: tasks closed vs open, the active task's current round and verdict trend,
remaining tasks with their operator gates, and push/launch permissions not yet
granted.

## Pitfalls

- `plans/` is typically git-ignored: do not expect campaign files via `git show`
  or assume their absence in git means the campaign is missing - look on disk.
- `PLANNING_STATE.lifecycle` can LAG reality: an execution session may append the
  log and run tasks while the state still reads `awaiting_fresh_session_start`.
  Treat EXECUTION_LOG + fresh review briefs + git branches as ground truth for
  progress, not the lifecycle field.
- Estimate remaining time from PRECEDENT INSIDE THIS CAMPAIGN (elapsed per closed
  task, review rounds per task), not from optimism: fix/review rounds dominate,
  and a not-yet-started full-development task costs far more than a repair round.
- Never report a task as done because a commit exists: done = squash-integrated
  into the campaign branch + post-merge smoke recorded in the log.
