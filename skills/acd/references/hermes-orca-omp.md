# Orca/OMP Operational Mechanics

Command shapes and dispatch mechanics for the campaign. Everything here was verified on a
reference environment; paths marked "example" are that environment's specifics - resolve
the equivalents in yours (prefer CLI names on `PATH`) before use. Run `--help` on any verb
you have not personally verified before scripting it.

Never probe a CLI's capabilities by invoking it with an unknown verb as the argument:
`omp` (like many agent runtimes) treats the first positional argument as a PROMPT and
launches a real agent session - a "quick check" like `omp profiles` burns tokens and does
an unplanned repo search. Inspect `--help` output or the runtime's config file (omp:
`~/.omp/agent/config.yml`, `modelRoles` key) instead.

Policy note: any fixed model or gate policy you may find in environment-specific
orchestration notes is NOT imported by this skill. Model choice comes from the campaign
questionnaire; gates come from the campaign approval and the applicable instruction
hierarchy.

## CLI identities

- Host CLI: `orca-ide` on a Linux host. Never invoke bare `orca` on Linux - it is a
  different program (GNOME screen reader). On macOS the host CLI ships inside the app
  bundle as `orca` (same `worktree`/`terminal` verbs and flags) - resolve the bundle
  binary (for example `/Applications/Orca.app/Contents/Resources/bin/orca`), verify its
  `--help` for the verbs you script, and put it on PATH (for example symlink into
  `~/.local/bin`) rather than assuming the Linux name.
- Container example: `docker exec orca /opt/orca/squashfs-root/resources/bin/orca-ide ...`.
- Pass `--json` on Orca commands and parse the structured response; do not screen-scrape.
- OMP (agent runtime): `omp` - container example needs a login shell for `PATH`:
  `docker exec orca sh -lc 'omp --help'`.

Verified OMP flags: `--model`, `--resume`, `--session-dir`, `--models` (round-robin
cycling, NOT automatic fallback), `--cwd`, `--tools`, `--no-lsp`, `--no-prewalk`.
There is NO verified fallback flag: the orchestrator owns fallback by stopping the
session and starting a new one with an approved model. Never invent `--fallback-model`.

Repo-instruction loading is provable from `omp --help` without a live session: the
presence of `--no-context-files` ("Disable context files (AGENTS.md, CLAUDE.md, ...)")
establishes that AGENTS.md/CLAUDE.md are loaded BY DEFAULT (corroborate by grepping
the omp binary for the filename string). When the campaign architecture depends on
agents receiving repo instructions, run this spike and record the result in RESEARCH
instead of leaving "does the runtime load AGENTS.md" as an unknown - and state the
residual limit honestly: flag presence proves default loading, not per-session
behavior, so behavioral confirmation still belongs to the pilot.

## Model selection and verification

1. Ask the questionnaire once (coding / fallback / reviewer). Valid answers: `default`
   meaning the relevant runtime/profile's actual configured default - resolve it to a
   concrete ID before dispatch - or an exact available model ID; fallback may be `none`.
2. Record both the requested and the resolved value per role in state; pin resolved
   defaults so a restart reproduces them unless the user changes them.
3. Validate the fallback's availability at startup; do not claim provider calls were
   tested if they were not. Resolve availability without ever printing credentials.
4. After each agent start, verify the ACTUAL startup model from the session output, not
   just the command line. If it does not match the resolved approved ID: stop and
   reconcile - never let an unapproved model run silently.
5. `--models a,b` is cycling across listed models; do not use it to express fallback.
   Fallback happens only through the remediation ladder with an approved ID.
6. OCR engine (v1.7.0): the reviewer/final-review answers are OCR's models. Verify the
   resolved ID against OCR's endpoint catalog and tool-call support (`ocr llm test`),
   pin it in OCR's provider config, and pass `--provider/--model` explicitly per run;
   verify the actual model from the run's session record, not just the command line.
   See [ocr-review.md](ocr-review.md).

## Worktree topology commands

```bash
# GREENFIELD repo first: a repo unknown to Orca fails `worktree create` with
# repo_not_found. Register it by FLAG (a positional path is rejected with
# 'Unknown command'), then run the normal topology commands:
orca-ide repo add --path <abs-repo-path> --kind git --json
# Campaign integration worktree at START - own branch cut from the NAMED target
# branch (never a raw SHA/HEAD base):
orca-ide worktree create --repo path:<repo> --name <prefix>-campaign \
  --base-branch <named-target-branch> --no-parent --json
orca-ide worktree show --worktree name:<prefix>-campaign --json   # learn REAL branch/path
# Task worktree - Orca CHILD of the campaign worktree, based on the campaign
# BRANCH Orca returned (never a raw SHA/HEAD base):
orca-ide worktree create --repo path:<repo> --name <prefix>-<task_name> \
  --parent-worktree name:<prefix>-campaign --base-branch <campaign-branch> --json
```

- Orca may auto-generate git branch names (namespaced). Record the branch and path the
  command actually RETURNED in state; never invent CLI flags to force a name. Worktree
  naming is strict, branch naming may use the Orca namespace. The returned campaign
  branch is the `<campaign-branch>` base for EVERY task worktree.
- `--parent-worktree` is Orca lineage ONLY (task worktrees nest under
  `{prefix}-campaign` in the Orca tree); `--base-branch` is the Git base. Pass BOTH on
  every task create: lineage gives the nesting, the campaign-branch base keeps every
  task branch a true child of the campaign branch.
- Never pass a raw commit SHA or `HEAD` as `--base-branch`: a SHA-based checkout
  detaches from the branch-based campaign grouping and can sit on a stale tip. The
  campaign branch advances with each squash integration - before each task create,
  re-resolve the campaign branch tip and compare it to the recorded current campaign
  tip.
- Omitting `--base-branch` on a child create silently cuts the branch from the REPO
  default branch, not from the parent's branch - the child lands at the campaign's
  start SHA with no error. Always pass BOTH flags, then verify HEAD equals the
  recorded campaign tip before writing any file into the worktree.
- After `worktree rm` of a name, re-creating the SAME displayName registers the new
  worktree under a `-2` suffix (displayName, path, AND branch all suffixed) with no
  warning - selectors for the bare name then fail `selector_not_found` while the real
  worktree lives under `name:<name>-2`. Use the suffix form the command actually
  returned for every later selector, symlink, and watcher pin, and record it in state.
- Compare the returned HEAD to the expected SHA (campaign root: the pinned starting SHA
  of the named target; tasks: the recorded current campaign tip); on mismatch, do not
  start work - investigate the base ref first.
- Worktrees must be created BY Orca (never bare `git worktree add`): Orca-created ones
  respond to `--worktree name:<name>` selectors; a `selector_not_found` error means the
  worktree is not Orca-managed - repair it, do not paper over it with a `path:` selector.
- Creation can drop a startup shell into the new worktree. Do not paste the brief there,
  and close the bare shell before dispatch: `terminal list --worktree name:<name>` must
  show exactly ONE terminal (the agent) per worktree - one writer includes stray shells.

## Dispatch recipe

```bash
orca-ide terminal create --worktree name:<prefix>-<task_name> \
  --command "omp --model <resolved-id>" --json
# modern response: result.terminal.handle (worktree-agent responses may differ - inspect)
orca-ide terminal wait --terminal <handle> --for tui-idle --timeout-ms 90000 --json
```

- Verify the real OMP is running before sending anything: session file appeared and is
  growing under the agent session directory, and `terminal read` tail shows activity -
  never send prose to a startup or fallback shell. Readiness failure stops dispatch.
  (This proves the process started - transport activity, not task progress.)
- Gate the brief on MCP-connect completing, but do NOT trust the banner text as the
  gate: without the status extension the connect banner is STALE RENDERING - it can
  persist in the scrollback above the composer line after the servers are ready (or the
  screen can stay blank from boot), so "banner gone" never becomes true while the
  composer works. Prove readiness server-side: serena's own log
  (`~/.serena/logs/<date>/`) carrying "MCP server lifetime setup complete" PLUS
  ListTools/ListResources requests processed (grep the WHOLE log, not just the tail -
  the tail shows later language-server lines), and the composer status line
  (`π > <model> > ...`) in `terminal read`. Each omp boot spawns its own
  `mcp_*.txt` log file, so filter candidates to files CREATED AFTER your dispatch
  timestamp - an earlier session's log matches the same date glob and its
  setup-complete line reads as readiness for a boot that is still connecting. The DEFINITIVE admission test is the send
  itself: send the brief pointer and verify session-JSONL growth; a text send issued
  during a true connect phase is LOST, not queued (no JSONL ever appears, no late
  delivery), so a probe send that fails has no duplicate-execution risk - re-send after
  readiness is safe, and a swallowed probe is diagnosed as a hang, never waited out.
  A `tui-idle` wait alone has reported success while sessions were still connecting.
  A TUI stuck on the banner with 0% CPU, no tool activity, and no composer line for
  ~10 minutes is a dead hang, not a slow connect - DIAGNOSE before rebuilding: the
  hang can be omp's AUTO-DISCOVERED extensions blocking boot (and Orca may INJECT one
  into argv over your flag - see the Pitfalls in SKILL.md), not MCP contention. Prove
  the servers innocent server-by-server (all can be green while omp still freezes): a
  stdio MCP server's own log showing completed ListTools/ListResources proves that
  handshake done; probe a stdio server by piping one initialize JSON-RPC line into its
  command (healthy servers answer within seconds); probe an HTTP MCP endpoint with a
  curl initialize; lsof the omp pid for stuck sockets; pgrep for orphan
  extension/server processes left by a dead runtime. If the servers are all healthy,
  the session bookmark was written but no JSONL appeared, relaunch ONCE with
  `--no-extensions`: an auto-discovered extension (e.g. a runtime-status hook whose
  app restarted and moved its user-data-dir) can block the boot loop - the flag costs
  only cosmetic status integration and the composer then renders at once. Distinguish
  from the modal `ask` freeze, where the JSONL EXISTS but is stuck at the
  ask toolCall (Monitoring section below).
- Coordinator-side dispatch loops on stock macOS bash 3.2: no associative arrays
  (`declare -A` fails), so a `${H[$task]}` lookup silently expands wrong instead of
  erroring. Keep per-task handle/state in a plain text file and `while read` it, and
  verify each send landed in ITS OWN terminal (session JSONL per worktree), not by the
  send's ok flag.
- A `terminal create` whose output you failed to parse (broken pipe filter, malformed
  wrapper command) may STILL have executed the create: run `terminal list --worktree
  name:<name>` after ANY ambiguous create and close extras immediately - two live omp
  TUIs on one worktree is a duplicate-writer hazard, and silent leftovers are easy to
  miss at dispatch time. Never fire the SAME dispatch through two channels (e.g. a
  background terminal AND a foreground call because the first response looked
  incomplete): the second create succeeds silently and both writers boot - one create
  call per dispatch, then a fresh `terminal list` is the only confirmation. Verify a
  closed duplicate actually died (process scan by worktree path) - its omp child can
  outlive the closed pty as an orphan writer.
- Briefing: overwrite the worktree's brief file (for example `BRIEF.md`) immediately
  after `worktree create` - a fresh worktree inherits whatever brief the base branch
  carries - then verify its title line matches this task before dispatch.

```bash
orca-ide terminal send --terminal <handle> --text "<brief>" --enter --json
```

- JSON success is NOT proof the prompt began executing. Promptly inspect `terminal read`
  output, session-file growth, and any ack. On an ambiguous send, reconcile with current
  request/state first - the current CLI may offer `--wait-submit`/`--retry-request`;
  verify via `--help` - never blindly resend (duplicate execution risk).
- Before sending a file pointer, `ls` the EXACT absolute path you are about to send:
  a pointer to a nonexistent path (typo'd directory name, wrong suffix) makes the agent
  spend its opening minutes searching workspaces for the brief instead of executing,
  and the correction must then be delivered mid-flight. Confirm acceptance by the TUI
  status line showing the task title FROM the brief plus tool activity, not by the send
  JSON.
- Long briefs go in a FILE; the send is a SHORT pointer. Write the full task to a
  durable campaign file (e.g. the plans/reviews directory), then `terminal send
  --text "Read and execute the task file <absolute-path> exactly as written ..."
  --enter`. A pasted multi-section brief risks truncation/interleaving in the TUI;
  a path is atomic and the file is durable evidence. Confirm acceptance by
  session-JSONL growth and the TUI status line (it shows the actual model and
  current activity), not by the send JSON.
- OMP session JSONLs live under `~/.omp/agent/sessions/<slug-of-worktree-path>/` where the
  slug is the worktree path with slashes replaced by dashes (e.g.
  `-orca-workspaces-alma-importer-viperfish`), one `<timestamp>_<id>.jsonl` per session:
  growth of that file after a send is the reliable acceptance/liveness signal for watcher
  WATCHED items and restart recovery. Do NOT construct the slug from the absolute path:
  the home prefix (`/Users/<user>`) collapses into the single leading dash, so a hand-built
  `-Users-alexshoub-...` slug points at a nonexistent directory and reads as a dead session.
  Find the directory by listing `~/.omp/agent/sessions/` and matching the worktree's tail
  segments. The slug DIRECTORY is created at session start; the JSONL appears only on first ACCEPTED prompt - so a missing JSONL before a
  send proves nothing and must not be read as a dead session; only after a delivered
  send does JSONL absence mean the prompt never landed.
- Check whether the planning payload is TRACKED in git before relying on repo-relative
  pointers: an untracked `plans/` directory means task worktrees (cut from a branch)
  contain NO task files at all - brief executors with ABSOLUTE paths into the planning
  checkout, and give them an absolute evidence/report path OUTSIDE the worktree so
  reports survive worktree cleanup and never pollute the task branch. Untracked
  directories are invisible to git status review too: verify file presence directly,
  not via git.

## Monitoring and liveness

```bash
orca-ide terminal list --worktree name:<name> --json
orca-ide terminal read --terminal <handle> --limit <n> --json
orca-ide worktree ps --json
```

- Session file growth and terminal content evolution are transport/process activity
  ONLY - never evidence of progress or completion. Apply the progress semantics and the
  distinct timestamps from [progress-watchdog.md](progress-watchdog.md); only explicit
  structured checkpoints update semantic progress. An idle-but-ready agent is not a
  crash; a long-running command within its deadline is not a stall. An executor
  mid-round can leave the session JSONL flat for 10-25+ minutes while a single
  long tool call runs (full regression suites, AST/source analysis) - before
  diagnosing a hang, check the omp process CPU and its child processes (a
  pytest/bash child means it is working), read the terminal screen for an
  alt-screen/blank state, and wait one bounded interval; a hang shows all-zero
  CPU, no children, and an unchanged screen TOGETHER. The optional observer
  scripts (`scripts/`) may assist polling; they are observer-only.
- A pending interactive `ask` in the session freezes the agent: detect it and answer it
  through the terminal; do not kill a session that is merely waiting for input.
- A long-lived executor session running several fix rounds shows a context-percent
  gauge in its TUI status line. When it climbs high mid-round, ONE scoped steer via
  `terminal send` is a legitimate remediation step: order the remaining work (fixes ->
  verification -> commit -> report), forbid optional polish, and instruct the agent to
  land a coherent checkpoint (code+tests+commit plus a what-is-done/what-remains
  summary) instead of starting new work it cannot finish. Verify delivery by renewed
  session-JSONL growth; the agent runtime may also auto-compact a long session, which
  resets the gauge - do not read a low percentage as proof the transcript was lost.
- A modal omp `ask` overlay (footer `⏎ select · n note`) CANNOT be answered by typed
  input: `terminal send --text ... --enter` is rejected with `agent_prompt_blocked`
  (plus a request id for `--retry-request`, which itself requires `--text` WITH
  `--enter`), and text sent without `--enter` lands in the composer behind the modal
  and is never delivered - the session JSONL stays frozen at the `ask` toolCall with
  no tool result, which is the reliable detection signal. Verified unblock: send an
  ESC byte (`terminal send --text $'\x1b'` WITHOUT `--enter`) to cancel the dialog,
  wait for the idle prompt, then deliver the coordinator decision as a regular
  `--text ... --enter` message. Record a decision that overrides a frozen-file
  constraint in state (`user_decisions`) before delivering it.
- After `terminal close --terminal <handle> --json`, VERIFY the worker process actually
  stopped (scoped check by process working directory) AND the handle is absent from a
  FRESH `terminal list` - a close has returned ok while the handle still appeared in
  later listings; re-issue the close and re-check before trusting it. No global
  kill/pkill sweeps; only precisely scoped process termination.

## Reviewer dispatch

- Engine gate first (v1.7.0): when the planning-start OCR gate recorded
  `review_engine: ocr`, code review is dispatched as OCR CLI runs, NOT reviewer
  sessions - one `ocr review` per frozen candidate, supervised as a background process
  with completion notification, verdict derived by the coordinator from the output JSON.
  Full protocol: [ocr-review.md](ocr-review.md). The session-reviewer mechanics below
  apply only when `review_engine: session`.
- Prefer a genuinely independent reviewer mechanism: an inquisitor-style profile or
  read-only subagent if the runtime actually offers one. Availability of a profile does
  not mean its dispatcher is running - CONFIRM the reviewer session started and is
  progressing before treating review as in flight.
- Fallback: a separately spawned OMP session with an explicit read-only mandate, pinned
  to the task worktree, never the implementing session. Read-only is an enforced
  capability when available; otherwise it is a mandate - and a prompt-only restriction is
  not OS isolation, so treat its outputs accordingly.
- Kanban/board systems are optional tracking adapters only: they never replace canonical
  campaign TODO/state and are NEVER the coding executor. Do not create dormant cards and
  call that execution.
- If the coordinator runs an independent reviewer through a CLI session because no task
  mechanism exists, verify that CLI's help first; do not bake environment-specific
  commands into the campaign plan.
- Take the review diff range from the ACTUAL tree (`git -C <worktree> log` / `git status`),
  never from the implementer's report - a report can lag the tree (work committed after
  the report was written, "no commits" claims gone stale), and briefing a stale base
  reviews the wrong diff.
- If the task file granted the executor a one-shot live scenario (a single live fetch),
  the review brief must state that the live claim is accepted as a DISCLOSURE and verified
  via offline tests covering the same code path: a read-only reviewer is barred from live
  calls, so without this clause the live scenario is either unverified or becomes a false
  finding.
- List every USER-APPROVED scope extension in the review brief (what was extended, by
  whom, with which constraints) and require the executor's report to carry a matching
  disclosure heading: an extension absent from the brief reads as a scope violation to
  the reviewer and poisons the verdict with a false finding.
- For migration tasks, state in the brief what the coordinator ALREADY verified on a
  copy of the live DB (migration counters, idempotent rerun, integrity check) and
  instruct the reviewer to run its own copy for anything it doubts - the brief's
  never-touch-live-DB line plus a named coordinator baseline prevents both duplicated
  risky runs and a reviewer silently skipping the scenario.
- A reviewer that verifies behavior against a COPIED tree (mutation batteries, fault
  injection) must prove the harness actually executes the copy before trusting any
  result: run the mutated suite with `sys.executable -m pytest`, verify each mutation
  is on disk AND interpreter-visible, and include one deliberate must-fail CANARY
  mutation. Venv-based runners (`uv run pytest`) in a copied worktree can resolve the
  ORIGINAL tree's environment and return impossible all-green results for must-fail
  mutations - an all-green battery that includes must-fail cases is a broken harness,
  not a pass; discard it and rerun with the direct-interpreter method.
- User-specific campaign environments (paths, role conventions, report locations) may be
  recorded in topical reference files such as
  [campaign-environments.md](campaign-environments.md); read the one that matches the
  campaign before rediscovering paths and conventions from scratch.

### Verified reviewer dispatch via `codex exec` (macOS host)

When the reviewer mechanism is the Codex CLI, the verified shape is a durable brief file
piped over stdin, run as a background terminal with completion notification:

```bash
cat <brief-file> | codex exec --sandbox workspace-write -C <worktree-path> \
  --add-dir <dir-the-acceptance-doc-must-be-written-to> --add-dir /private/tmp - \
  > <scratch>/reviewer.log 2>&1     # background=true, notify=true
```

- The brief is a FILE, not pasted prose: role and independence mandate, diff range,
  implementer report treated as CLAIMS to verify, exact offline test commands with a
  FRESH external basetemp, deliverable path, verdict vocabulary, and explicit
  no-repo-writes / no-commit / no-live-calls limits.
- `--sandbox workspace-write` reads everywhere but writes only the worktree plus
  `--add-dir` directories: add the handoff/report directory and a temp dir so the
  reviewer can run test suites with an external basetemp itself.
- `notify=true` fires on COMPLETION; until then, verify startup by log growth (check the
  log ~45s after launch for tool activity) and let the completion notification create
  the coordinator turn - do not poll in a loop.
- Resolve defaults (`-m`, sandbox, profiles) from the user's `~/.codex/config.toml`, and
  re-run `codex exec --help` before scripting: flags drift between versions.
- Sandboxed reviewers hit host-tool walls (`workspace-write` denies `/bin/ps`, so
  suites calling process-table commands fail INSIDE the reviewer even when green for
  the implementer). Treat those as recorded environment limitations, never as "flaky"
  green - and demand in the repair brief that the reviewed code degrade honestly when
  the process table is unavailable, instead of granting the reviewer an exception.

### Verified reviewer dispatch via a Hermes profile (macOS host)

When the reviewer mechanism is a Hermes profile (e.g. an inquisitor profile under
`~/.hermes/profiles/<name>/` whose config.yaml pins the reviewer model + fallback and
whose profile `.env` carries its credentials), the verified shape is a durable brief
file plus a one-line headless prompt, run as a background terminal with completion
notification:

```bash
cd <scratch-dir> && hermes --profile <profile-name> -z \
  "You are the independent read-only reviewer for <task>. Read the review brief at \
  <absolute-brief-path> and execute it exactly." > /tmp/<slug>_rev_rN.log 2>&1
# via terminal(background=true, notify=true)
```

- Same brief discipline as `codex exec` (unbiased packet, CLAIMS framing, external
  basetemp, hard limits, deliverable path, `VERDICT:` line).
- The reviewer's stdout is BUFFERED until exit: the log stays 0 bytes mid-run, so
  verify startup by process liveness (`ps -p <pid>`), never by log growth - and let
  the completion notification create the coordinator turn.
- A headless reviewer can STALL silently (buffered stdout means no log signal): at a
  SLICE_TIMEOUT check-in diagnose with three signals TOGETHER - no child processes
  (`pgrep -lP <pid>` empty), the reviewer's scratch/basetemp dirs untouched for >30 min,
  and no deliverable file. All three = wedged attempt: kill by the EXACT pid from your
  own dispatch, then re-dispatch a fresh attempt with NEW basetemp/data-dir names
  (stale partial dirs from the dead attempt poison the fresh run) and a note that the
  prior attempt died - the reviewer starts fresh, not "resume". Reviews that run the
  FULL pipeline as E2E legitimately take 30-50 min (each pipeline pass is minutes of
  bounded llm calls); do not kill an attempt whose scratch dirs are still changing.
- Resolve the reviewer model from the profile's config.yaml (`model.default` +
  `fallback_providers`) and record requested AND resolved in state.
- A headless reviewer can complete EVERY check and still omit the formal deliverable:
  its full review lands in its stdout log while the canonical review file and the
  final `VERDICT:` line never get written. A verdict that is not an explicit line in
  an explicit file is NOT a verdict - do not treat a complete-looking log as PASS.
  Re-dispatch a short confirmation round whose prompt states the deliverable path and
  the required final line verbatim, tells the reviewer the prior attempt's checks may
  be adopted after a spot-check, and demands the file+verdict as the ONLY deliverable.

### Verified headless dispatch via `omp -p` (single executor/reviewer, out-of-campaign rounds)

For a ONE-OFF executor or reviewer session outside a running campaign (post-campaign
residual fixes; fix -> review -> commit arcs), the verified shape is a durable brief
file plus print-mode OMP under a background terminal with completion notification -
the user requests it by name ("launch a separate omp session"):

```bash
cd <repo> && nohup omp --model <resolved-id> -p "You are the <role>. Read the brief \
  <absolute-brief-path> and execute it exactly" > /tmp/<slug>_rN.log 2>&1
# via terminal(background=true, notify=true, timeout=1800)
```

- The brief FILE carries everything: for reviewers - unbiased packet (author claims
  labeled CLAIMS), checklist, exact verification commands with a FRESH external
  basetemp, HARD LIMITS (read-only / no live calls / no commits), deliverable path,
  and the required final `VERDICT: PASS|FAIL` line; for executors - scope list,
  NON-GOALS, DoD with the exact suite commands, report path and a `DONE` line. The
  `-p` prompt is a ONE-LINE pointer to the brief; the stdout log proves liveness only
  - the deliverable FILE is the receipt (verify existence and the verdict line before
  reporting to the user).
- Resolve the model honestly: a named profile from the questionnaire (e.g.
  "inquisitor") may not exist in the omp runtime - read `~/.omp/agent/config.yml`
  (`modelRoles`), dispatch the resolved ID via `--model` (e.g. `litellm/glm-5.3:high`
  for reviews, the `default` role for coding), and record the substitution.
- The completion notification re-enters the coordinator conversation on its own - do
  not poll or wait-loop on the process; run your own independent verification (suite
  run, count checks, process/mtime claims) while the dispatch works, then end the
  turn.
- Sequence state-restoring commands ACROSS dispatches: if an executor's DoD contains
  the same destructive cleanup (`rm` of a data artifact) that a coordinator restore
  needs, run the restore only AFTER that executor's completion notification - a
  concurrent executor-vs-restore race silently loses the restore.
- Keep non-campaign round artifacts under `plans/<slug>/` (`brief_rN`, `executor_rN`,
  `review_rN`, a `RESIDUALS.md` carryover ledger for findings deliberately not fixed):
  the user reads them, and the next session resumes from files, not chat.

### Fix rounds (review FAIL -> repair -> re-review)

- The repair brief lists the reviewer's findings as NORMATIVE (each traces to the
  acceptance document), assigns every fix to the executor, and restates the stop
  boundary plus the commit/no-push convention for the round branch - findings are
  instructions, not debate material.
- Scope the round SELECTIVELY: name the findings routed to this round and explicitly
  list the ones delegated elsewhere (hygiene task, a later task, the user report) as
  DO-NOT-TOUCH - the executor otherwise fixes everything it can reach and the round's
  diff boundary stops matching its allowlist.
- A re-review examines the repair diff as an increment AND the repaired whole against
  the original contract, with a per-finding disposition (FIXED / PARTIALLY FIXED /
  NOT FIXED) proven where feasible by re-running the reviewer's saved probe scripts.
  A green maintained suite never proves the reviewer's failure scenarios are fixed -
  its tests can pass while the real boundary stays broken.
- Re-review verdicts APPEND to the same acceptance document; earlier REJECTED text is
  preserved as history. Only measurable per-finding progress justifies the next
  round; a repeated failure fingerprint without progress is a pause with options,
  not round N+1.
- When a PASS verdict carried exactly one small finding and the fix is a TEST-ONLY
  diff, a FOCUSED DELTA CONFIRMATION is the sanctioned re-review form: a short review
  whose whole scope is `git diff <pre-fix>..<fix>` - verify the diff touches only the
  named file, the new/renamed test now FORCES the previously-unexercised path
  (monkeypatch/stub driving the branch the assert claims to cover), no assertion was
  weakened, and one clean suite run. Deliverable: a short CLOSED/NOT-CLOSED note per
  finding plus the same `VERDICT:` line. Do not re-run the full original brief for a
  test-only fix.
- Pin the report DESTINATION to one exact canonical path in the repair brief and
  VERIFY (mtime + section-header grep) that the file actually changed after the
  round, before commissioning re-review: implementers drift to repo snapshot copies
  or answer sections in the reviewer's acceptance document, and the next round then
  reviews against stale or split reports. Record any destination deviation in the
  re-review brief so the reviewer checks both locations.
- Require ORIGIN SEPARATION in every re-review verdict: each residual finding
  classified as a NEW defect of the just-reviewed round vs a CARRIED residual of an
  earlier round. Without it you cannot judge convergence honestly - a loop can look
  stuck (verdict unchanged) while actually progressing (finding list shrinking and
  migrating), or look converged while a round silently regresses old findings.
- When the residual list shrinks monotonically across rounds, NAME the next round a
  CONVERGENCE round in its brief: fix exactly the named list, forbid refactors and
  scope growth explicitly, and instruct a coherent checkpoint (code+tests+commit plus
  done/remaining summary) if the session's context runs low mid-round. Long-lived
  repair sessions burn context across rounds; an unbounded brief invites the executor
  to start work it cannot finish.
- Tell the operator the per-round cost when opening a fix loop (typical: ~1h repair
  + ~45-60min independent re-review per round, and multi-round loops routinely need
  more rounds than the first estimate - a repair that closes N named findings often
  surfaces 1-2 sibling defects of the same class), and give per-round accounting when
  the loop exceeds the estimate: rounds run, findings closed/new/carried, projected
  rounds left. Unexplained loop duration reads as flailing to the operator even when
  the loop is converging.
- When the executor's round diff touches a file OUTSIDE the round's allowlist but
  the change is small, serves a reviewer finding, and is documented in the diff, do NOT
  self-block the round: flag it explicitly in the NEXT review brief for adjudication
  (accept as narrowly-needed integration or reject as scope deviation), and require
  the executor to record it in the change inventory. Silent tolerance and silent
  expansion are both wrong - the disclosure is the fix. First check the FROZEN TASK
  CONTRACT's allowlist before calling it a deviation: the coordinator's narrowed
  brief list is not the authority, and a diff inside the task contract but outside
  your brief list is a disclosed deviation - verify the diff matches its comment,
  record the approval in state, and carry it into the next review brief.
- Never close a repair round on the implementer's TODO checkboxes alone: a checkbox
  can claim "section appended" while the target file is untouched (verify by mtime +
  grep), and "all series green" can mean unsandboxed self-run while the reviewer's
  environment fails differently. Artifacts over assertions.
- When the SAME finding class escapes repair twice with NEW input shapes each
  round, stop issuing shape-list repairs - the root cause is almost always that
  the parser was hardened against HAND-WRITTEN fixtures approximating the real
  format, so every fix closes known shapes while the real producer format stays
  unproven. Require a structural approach in the next repair brief: derive the
  parser's contract AND the test fixtures from the PRODUCER's own source (e.g.
  AST-execute or invoke the producer's print/render functions to generate
  fixtures, so the exact field set, ordering, and quirks like a leading blank
  line come from code, not approximation), make the acceptance an invariant over
  complete sources (a positive state may only follow a fully parsed, self-
  consistent source; every deviation is an explicit unknown/refusal), and check
  the implementer's "real" fixtures actually contain every producer field. Put a
  pause warning in the brief ("another fragment-level escape = task pause with
  options, including dropping the parsed surface to an honest unknown") - it is
  only fair to pause on the next escape if the brief demanded the structural
  approach first.

## Bounded watcher (Option A) on a macOS host

The shipped `templates/bounded_watcher.sh` contains two Linux-only constructs; do NOT
edit the script mid-campaign (SKILL.md forbids observer rewrites) - configure around
them instead:

- `flock` (single-instance `WATCHER_LOCK` guard) does not exist on macOS, but the
  script's fallback is a portable mkdir lock and THAT works on macOS. SOLO campaign:
  omit `WATCHER_LOCK` and enforce one-instance discipline in the coordinator (track
  the watcher pid in state). Host running PARALLEL campaigns (SKILL.md rule): the
  lock is REQUIRED - set `WATCHER_LOCK=/private/tmp/<prefix>-watcher.lock` on EVERY
  arm so the mkdir lock, not a process scan, prevents double-arming.
- `stat -c %Y` (silence detection) is GNU-only; on macOS every jsonl field reads as
  unreadable and errors out after MAX_FAILS. Pass `-` as the session-jsonl field
  (watch commits + WORKER_EXIT only) and accept that silence nudges are unavailable:
  SLICE_TIMEOUT check-ins (budget 900s) are the honest substitute for liveness
  re-verification.
- macOS's stock bash 3.2 also lacks associative arrays (`declare: -A: invalid option`
  in watcher stderr): commit/terminal-handle monitoring still works through the fallback
  arrays, so treat the stderr noise as tolerable — but if a future script revision makes
  `-A` load-bearing, run the watcher under a newer bash (e.g. Homebrew) instead of
downgrading its duties.
- A completed-but-unread watcher output file is a real event delivery: check
  `<watcher>.out` for the last JSON event line whenever any watcher process exits,
  including the exit-code-2/3 cases.
- `WATCHER_WATCHED` items are space-separated and each field forbids spaces: an Orca
  worktree path containing a space cannot be pinned directly. Symlink the workspaces
  dir to a space-free path (`ln -sfn <dir> ~/orca/<slug>-link`) and watch through the
  symlinked path - `git -C` resolves it fine, so commit detection is unaffected.
- Hermes background spawns do NOT inherit env exported in the interactive session:
  a watcher started via terminal(background=true) gets `runtime_unavailable` on every
  `terminal list` (exit ERROR after MAX_FAILS) while foreground orca calls work fine.
  Set EVERY needed variable (`ORCA_USER_DATA_PATH`, `ORCA_CLI_COMMAND`, `WATCHER_*`)
  with explicit export lines at the top of the SAME background command string, and
  read the watcher's stderr after ~30s to confirm the first poll is clean before
  trusting the slice - baselines captured with transport failures are not proof.
  The same inline rule applies to FOREGROUND batches: env carried from an earlier
  tool call does not reliably reach the next one, so a batch that calls orca starts
  with its own `export ORCA_USER_DATA_PATH=...` line - re-verify any "not found"
  (missing handles, empty listing) with an explicitly-env'd call before believing it.
  The same loss hits any long coordinator poll: a foreground command over the ~600s
  cap is silently PROMOTED to a tracked background process - it loses the session env
  and its errors surface only at the completion notification. Structure readiness
  gates and multi-minute polls as explicit background=true jobs with notify from the
  start, never as near-cap foreground loops.
- An app restart can RELOCATE the runtime user-data-dir (e.g. from a `/tmp` profile
  back to the default `~/Library/Application Support/orca`): the recorded dir's
  runtime metadata disappears and every orca call returns `runtime_unavailable` while
  the app is actually running fine. Resolve `ORCA_USER_DATA_PATH` FRESH from the
  running serve process at every resume/session start (read the `--user-data-dir`
  flag off `pgrep -fl` of the serve binary) instead of reusing a path recorded in a
  previous session - and remember the coordinator shell itself carries env exported
  in an earlier call, so a stale export silently targets the dead dir until
  re-exported. After any restart, re-read `terminal list` from the NEW runtime before
  trusting old handles: the worktree registry does not survive the move, and old
  handles vanish from it.
- macOS ships no GNU `timeout`, so a predeclared phase deadline for a long job cannot
  be enforced with `timeout <s> cmd` (it fails with command-not-found AFTER the job
  was supposed to be bounded). Run the job as background=true with completion
  notification and enforce the deadline coordinator-side: a scoped kill of that exact
  pid at expiry, recorded in state - never `nohup`+unbounded, never a foreground wait
  past the cap.

## Status handshake

```bash
orca-ide worktree set --worktree name:<name> --workspace-status in-review \
  --comment "<task> done: <what was verified>" --json
# fixes: back to
orca-ide worktree set --worktree name:<name> --workspace-status in-progress \
  --comment "<task> fix round N: <finding>" --json
```

- External status strings are exact: `in-review`, `in-progress`. Internal state may use
  `in_review`/`in_progress` only with an explicit written mapping.
- Status does not auto-revert. Reset `in-review` -> `in-progress` immediately when
  dispatching a fix round so a stale status cannot trigger early review.
- There is no "merge me" flag: `in-review` set by the executor on a clean tree IS the
  handshake to the coordinator - but the coordinator still validates the clean committed
  snapshot and runtime report before commissioning review.
- Treat the status flip as UNRELIABLE: executors that delivered a complete handoff
  (report written to evidence with a READY-HANDOFF line naming the tip, clean tracked
  tree, tip matching the report) routinely forget the `worktree set --workspace-status
  in-review` call and idle at `in-progress`. Accept such a handoff on SUBSTANCE - do
  not spend a round trip asking for the status flip - and note the missed flip as a
  process-minor in the review brief instead of a code finding. Substance is the gate;
  the status line is only a convenience signal.

## Teardown

```bash
orca-ide terminal close --terminal <handle> --json   # then verify process stopped
orca-ide worktree rm --worktree name:<name> --json   # selector form; AFTER archive+safety
```

- `worktree rm` fails while a terminal is open on the worktree AND on any untracked
  file (the coordinator-authored `BRIEF.md` qualifies - the error surfaces as
  `?? BRIEF.md`): close terminals, verify the worker process stopped, delete
  coordinator-authored untracked files AFTER evidence is archived outside the
  worktree, then retry the selector-form rm.
- Substitute the resolved host CLI name for `orca-ide` in every command shape on macOS
  (the app-bundle `orca` binary) - pasting the Linux name verbatim fails with
  command-not-found instead of running the dispatch.
- Forced-removal flags are not a routine recipe. Dirty or untracked work is rescued or
  cleanup pauses - see cleanup rules in
  [runtime-review-and-integration.md](runtime-review-and-integration.md#cleanup).
