# Campaign environments (user-specific verified context)

Topical, user-specific working context for ongoing dev campaigns coordinated with the
acd skill. Conventions only, never live state - re-verify paths, branches, and SHAs at
session start. Add one section per campaign; keep each to facts that survive sessions.

## CIP 2 (client-intelligence v2 campaign)

- Repo: `/Users/alexshoub/projects/CIP 2` (path has a SPACE); campaign dir
  `plans/cip2/` (tracked). `plans/` contains private dossiers of real people - the
  repo is local-only by approval; push/publication are operator-gated separately.
  Legacy repo `~/projects/client-intel-profile` and `cip-*` skills are READ-ONLY for
  the whole campaign.
- Topology: campaign branch `cip2-campaign` (worktree `~/orca/workspaces/CIP 2/
cip2-campaign`); task worktrees are Orca CHILDs on branches `cip2-<task_name>`.
- Coder: `omp --model litellm/glm-5.3-flash` (omp modelRoles default) in an Orca
  terminal; verify from the session JSONL `model` field. Dispatch through the wrapper
  `~/bin/omp-cip2-strict` - Orca injects `--extension <orca>/extensions/orca-agent-status.ts`
  ahead of your flags and that extension deadlocks the boot; see SKILL.md
  pitfalls for the full mechanics.
- Watcher coexistence (operator standing rule, EXEC-D4-class): parallel campaigns
  (e.g. p46) run the SAME shipped watcher script on this host. On every arm set
  `WATCHER_LOCK=/private/tmp/<prefix>-watcher.lock`; NEVER pgrep/pkill by the
  watcher-script name (name-match finds other campaigns' instances - their purpose
  is unknowable); kill only exact PIDs from your own arm-calls; own
  TERMINATED/SLICE_TIMEOUT = re-arm by these rules. jsonl fields `-` everywhere
  (paths have spaces -> symlinks, and BSD stat does not follow them), 900s slices.
- Reviewer: `hermes --profile inquisitor -z` (glm-5.3, flash fallback per litellm)
  background=true with notify. VERIFIED LIMITATION: long agentic review sessions
  through this route wedge reproducibly (mid-session, after the E2E runs - scratch
  idle 12+ min, no children, buffered stdout empty, no deliverable) while a tiny
  `-z` probe answers in seconds. After the second identical wedge, run the review on
  the flash fallback (bare `hermes -z`, default profile) and record the substitution
  in state; probe the inquisitor route with a one-word call before returning to it.
  Always give retries FRESH basetemp/data-dir suffixes (a2, a3, ...).
- Coordinator-side validation env: the agent runtime exports PYTHONPATH/PYTHONHOME
  into every subprocess - run suites with `env -u PYTHONPATH -u PYTHONHOME -u
  VIRTUAL_ENV` (or `PYTHONPATH=`) and bake the sanitized command verbatim into
  reviewer briefs. Fresh-checkout smoke needs `uv sync --extra dev` - a warm worktree
  `.venv` hides undeclared dependencies.
- E2E validation order for pipeline tasks: many pipelines refuse a bare run by
  design (late stages require a pinned `users_company_context` etc.) - read the
  executor report's command section and fixture README first (bootstrap script,
  context pin, then run); a loud refusal from a bare invocation is operator error.
- OMP session JSONLs: `~/.omp/agent/sessions/-orca-workspaces-CIP 2-<task-name>/
<ts>_<id>.jsonl` (space inside the slug dir; space-free symlinks for watcher items).
- Reports to Alex in Russian; executor briefs reference the frozen task file by
  absolute path into the main checkout (worktrees contain tracked plans/ but the
  campaign state/evidence dirs are untracked - briefs use absolute evidence paths).

## ALMA importer (outreach-researcher dev campaign)

### Locations

- Campaign plans/state (canonical): `~/projects/alma-importer/plans/` - `README.md`
  holds the phase state table (read it FIRST on every continuation); `phases/` =
  per-phase task briefs; `reviews/` = reviewer briefs and repair rounds; `references/`
  = implementer reports, acceptances, SHA snapshots; `manifest.json` = copy inventory
  with SHA-256.
- Execution worktrees: `~/orca/workspaces/alma-importer/<name>` (Orca-managed,
  e.g. `viperfish` on a feature branch). The checkout `~/projects/alma-importer` on
  `main` is the DELIVERY LINE: a phase round runs on its worktree branch; after
  independent acceptance it is merged into `main`, and the NEXT phase is planned and
  STARTed against the `main` tip as the named target branch - never against the
  previous round's feature branch. If the user starts a coordinator session from
  `main`, work still lands on the pinned round worktree until acceptance, then
  merges back - surface this branch-vs-delivery-line split explicitly.
- Reports and acceptances live OUTSIDE the repo:
  `~/alma-base-outrich-system/Handoffs/` (OMP reports, Codex acceptances, SHA
  snapshots). Offline demos: `~/alma-demo/` - never edit earlier demo artifacts.

### Standing role split (campaign invariant)

- OMP: writes code/tests, one writer per worktree; reports to Alex/Codex in Russian.
- Codex CLI: architect and independent reviewer - reviews diffs, runs the test suites
  itself, writes acceptance docs to `Handoffs/`; never implements.
- Hermes: researches and writes DATA, never code.

### Continuation procedure

1. Read `plans/README.md` - the phase state table says what is accepted and what is
   pending; never infer campaign state from memory.
2. Verify the worktree yourself (`git log` / `git status` in the worktree): an
   implementer report can lag the tree (work committed after a "no commits" report);
   take diff ranges from the tree, not the report.
3. Commission independent review with a durable brief in `plans/reviews/` (dispatch
   recipe: [hermes-orca-omp.md](hermes-orca-omp.md) Reviewer dispatch). The brief
   carries: role/independence mandate, diff range, report-as-claims, exact offline
   test commands with fresh basetemp, demo inspection, known deviations to record,
   verdict vocabulary ACCEPTED / ACCEPTED WITH NOTES / REJECTED, acceptance-doc path
   in `Handoffs/`, and the no-repo-writes / no-commit / no-live-calls mandate.
4. Language convention: task briefs in English; acceptance docs and reports to Alex
   in Russian.
5. Standing stop boundary (every phase): offline only - no live Hermes/model/network
   calls, no installs, no schedules/monitor activation, no contact outreach, no push.
   Commits on the round's worktree branch are allowed; push and merge-to-main are the
   user's separate call at acceptance.
6. Test discipline (every phase): `PYTHONDONTWRITEBYTECODE=1`, `-B`,
   `-p no:cacheprovider`, a FRESH external `--basetemp` per series, venv at the
   worktree root (`.venv/bin/python`); network blocked by autouse trap in research
   suites, only an explicit synthetic stub may be spawned.
7. Host: `orca` is on PATH (`~/.local/bin/orca`).
8. Do NOT run `omp <word>` as a help/profile query - bare `omp` starts an interactive agent session (it will read-only search the cwd). Use `omp --help` / read `~/.omp/agent/config.yml` instead.
9. `orca worktree rm` refuses worktrees with untracked files (e.g. the coordinator's own BRIEF.md) - remove the file first, then retry.
10. Reviewer model: Codex CLI on its config default (`gpt-6.1-sol` per `~/.codex/config.toml`) - resolve at dispatch time, never hardcode.
11. Fix rounds (review FAIL -> repair -> re-review): the re-review brief names the prior acceptance section normative, demands a per-finding disposition (FIXED / PARTIALLY FIXED / NOT FIXED) proven by re-running the reviewer's saved probe scripts (they persist under `/private/tmp/<campaign>-*-probes/`-style scratch paths), and APPENDS the verdict as a NEW section of the same acceptance doc - earlier REJECTED text is never overwritten. Repair commits stack on the round branch (no history rewrite, no push); the repair report is a new section of the implementer's Handoffs report; demo artifacts are regenerated to match the text, not edited in place.
12. An Orca app restart kills the coordinator's watcher (ERROR: terminal list failed) while the agent terminal SURVIVES with the same handle and incarnation. Re-verify the handle in a fresh `terminal list`, re-arm the watcher on that same handle, and confirm the OMP session JSONL still grows before treating the round as alive.
13. Re-review briefs must demand ORIGIN SEPARATION of every remaining finding: NEW defect of the just-reviewed round vs carried residual of an earlier round vs already-FIXED confirmation. Measurable per-finding progress (fixes confirmed, blocker list shrinking, blind-spend class eliminated) justifies the next repair round; without it the campaign pauses with options. When the remaining findings collapse into one defect class and a short list, scope the round explicitly as a CONVERGENCE round: "fix EXACTLY this list, no refactors, no scope growth; if context runs low, land a coherent checkpoint (code+tests+commit) rather than starting new work".
14. Post-phase-3 orchestrator handoff scope (user-approved): ONE HANDOFF/START prompt covers the WHOLE remainder (phases 4→6) with internal phase gates - phase 4 (offline qualification/final output) executes immediately on START; phases 5–6 live components (schedules, monitor, live Hermes calls, sends) are prepared fully but ACTIVATE only on the user's separate explicit word at the moment. The live pilot is in scope to full readiness, not excluded.
15. The phase acceptance doc ACCUMULATES: each independent re-review APPENDS its verdict as a new section and prior REJECTED text is preserved - the CURRENT verdict is always the LAST section. On continuation, read the doc tail first, then the canonical Handoffs report (also section-per-round; its plans/references copy is a mirror - verify both exist and match when a round claims dual delivery).
16. Reading reviewer/test results: Codex reviewers run under `--sandbox workspace-write`, which denies `/bin/ps` - the coordinator test series legitimately shows 80 passed/1 failed with that ONE localized PermissionError (the implementer's unsandboxed run shows it green). Treat it as a recorded environment limitation, never a product regression; the product's ps-degrade honest-unknown path is itself part of what gets reviewed.
17. OMP session JSONL slug for ALMA worktrees: `~/.omp/agent/sessions/-orca-workspaces-alma-importer-<name>/<timestamp>_<id>.jsonl` (path slashes become dashes). Growth of this file after a `terminal send` is the reliable acceptance/liveness signal; use it for watcher WATCHED items and restart recovery.

## emergency watcher (ew-fixes dev campaign)

- Continuation: canonical state is `plans/ew-fixes/ewf_STATE.json` (+ `ewf_TODO.md`,
  `ewf_EVENTS.jsonl`, `ewf_evidence/<task>/` in the MAIN checkout); resume by the acd
  protocol - diff what the previous coordinator transcript DELIVERED against disk, never
  trust state files alone. User decisions (scope extensions, conflict resolutions) are
  recorded under `user_decisions` / `post_hoc_scope_approvals` in STATE and must be
  restated in the relevant review briefs.
- Repo: `/Users/alexshoub/emergency watcher` (path contains a SPACE); campaign dir
  `plans/ew-fixes/`; worktrees at `~/orca/workspaces/emergency watcher/<name>`;
  branches `alexshoub/<worktree-name>`; coding model = omp default (`glm-5.3-flash`
  via the litellm proxy - verify on the TUI status line at dispatch).
- Reviewer mechanism: NO `inquisitor` profile exists in omp (`~/.omp/agent/config.yml`
  has only `modelRoles`: default=glm-5.3-flash, smol, slow=glm-5.3:high, plan=@slow).
  Reviewer = a separate `omp --model litellm/glm-5.3:high` session in a NEW Orca
  terminal on the task worktree, prompt-enforced read-only mandate, verdict file to the
  task's evidence dir. Resolve reviewer profile claims from config.yml, never from
  questionnaire labels.
- Task worktrees have no `.venv`: either `uv sync --group dev` (locked) inside the
  worktree, or the main-repo venv with `PYTHONPATH=src` - the main venv is
  editable-installed to the MAIN checkout's src, so without `PYTHONPATH` a worktree run
  silently imports main-repo code and greens a suite against the wrong tree. State the
  chosen invocation in the executor/reviewer brief.
- Repo path has a space, and `WATCHER_WATCHED` in `bounded_watcher.sh` is parsed by
  whitespace - feed it space-free SYMLINKS into the worktrees (create them in the
  scratch dir at every watcher respawn) instead of editing the shipped script.
- Keep `WATCHER_LOCK` unset on this host: an app reboot kills the watcher process
  without cleanup, and a stale mkdir-lock wedges every subsequent spawn into ERROR.
- The shipped watcher template HAS a macOS silence-check fallback (`stat -c %Y || stat
  -f %m`) - if a deployed older copy lacks it, run with the session-JSONL field `-`
  (commits + terminal-handle events only) and treat 900s slice timeouts as the check-in
  cadence. This campaign ran with `-` per standing practice; the chain proof (event +
  SLICE_TIMEOUT -> coordinator turn) is already banked.
- CAMPAIGN COMPLETED (merge `4e92c05` to main, tip `21bd68c`, 13/13 tasks PASS; live
  `data/evidence.db` migrated to schema v3 - 2029 row removed, 224 dups collapsed,
  backup at `data/evidence.db.backup-001`). Resume only for follow-ups (sensors-swallow
  class is the top recorded candidate); see `ewf_REPORT.md` for residual risks.
- Test-isolation rule that paid off twice: executor/reviewer briefs must state "no test
  may create files in the CWD - full suite must leave `test ! -f data/evidence.db`
  false"; polluters surface only on the integrated tree and cost a smoke-fix round each.
- `plans/` is untracked in this repo: task worktrees contain no task files. Brief with
  absolute paths into the main checkout; executor reports go to
  `plans/ew-fixes/ewf_evidence/<task>/report.md` in the MAIN checkout (absolute path),
  never into the worktree.
- OMP session JSONLs: `~/.omp/agent/sessions/<slug-worktree>/<ts>_<id>.jsonl`.
- A frozen omp `ask` dialog (agent waiting on a scope/contract question) is NOT answerable via `orca terminal send` - text+enter is blocked (`agent_prompt_blocked`) or swallowed, and the session JSONL freezes with the `ask` toolCall as its last line. Diagnose there, resolve the contract with the user if it has behavioral alternatives, close the dialog with an ESC byte (`--text "$(printf '\x1b')"`), then deliver the decision as a normal message.
- Conventions: executor/reviewer chat replies are `READY + one-line summary + HEAD SHA`; reports to Alex in Russian, written as claims-to-be-verified to the task's evidence slot (`report.md`, reviews `review_rN.md`, briefs `review_rN_brief.md`); watcher wakeup chain for this campaign is already PROVEN (event + SLICE_TIMEOUT -> coordinator turn) - on resume, re-verify handles fresh at every respawn, never re-run the proof.

## emergency watcher (ew-resilience campaign, successor of ew-fixes)

- Canonical state: `plans/ew-resilience/` in the MAIN checkout - `ewr_STATE.json`
  (+ `ewr_EVENTS.jsonl`, `ewr_evidence/<task>/`); `plans/` is untracked, so briefs and
  reports go by ABSOLUTE path into the main checkout. Frozen plan files are hash-bound
  in `ewr_MANIFEST.json` - recompute, never re-hash on drift.
- Topology: campaign branch `alexshoub/ewr-campaign` (worktree
  `~/orca/workspaces/emergency watcher/ewr-campaign`), task/round worktrees are Orca
  CHILDs on branches `alexshoub/<name>`. `--no-ff` final merge to `main` is
  pre-approved; push and `mode: live` stay operator-gated.
- Reviewer mechanism (verified): `hermes --profile inquisitor -z "...read the review
  brief at <abs path>..."` as background=true with notify - profile
  `~/.hermes/profiles/inquisitor/` pins glm-5.3 with glm-5.3-flash fallback via
  litellm; its stdout is buffered until exit, so verify startup by pid, not by log.
  Brief must carry the unbiased packet, external `--basetemp`, no-live/no-commit
  limits, and a `VERDICT: PASS|FAIL` line.
- Coding executor: `omp --model litellm/glm-5.3-flash` in an Orca terminal on the
  worktree (that IS omp's modelRoles default; verify from the session JSONL `model`
  field at dispatch). omp TUIs can hang on "Connecting to MCP servers" - gate brief
  delivery on that banner disappearing; a ~10-min flat-cursor hang is a dead session:
  rebuild (same model), the rerun connects at once.
- Watcher: watch through the space-free symlink `~/orca/ewr-link/<name>` (repo path
  has a space; `WATCHER_WATCHED` splits on whitespace), no `WATCHER_LOCK`, jsonl
  field `-`, 900s slices. Env does NOT propagate to background spawns - inline
  `export ORCA_USER_DATA_PATH=/tmp/orcad-browser-ooGDAk ORCA_CLI_COMMAND=orca` at the
  top of every watcher/long-job command (re-derive the user-data-dir from
  `pgrep -f "Orca --serve"` if the runtime moved).
- Acceptance runs of `python -m ew.main`: run via `uv run` in the worktree (bare
  python lacks the `ew` module), with repo `secrets.txt` copied into the worktree
  (gitignored there) and `EW_LLM_*` env UNSET so the T3 secrets-loader path is
  exercised; reset the worktree-local `data/evidence.db` first or sensors report
  "not due" and the sweep tests nothing. `python -m ew.main` without timeout on this
  host - deadline is coordinator-enforced (see hermes-orca-omp.md, no GNU timeout).
- Night window (lig contract, standing for chat-kind campaigns): on WEEKDAYS
  07:00-11:01 Europe/Warsaw the backup loop holds - each in-window tick replies
  EXACTLY `WINDOW-PAUSED` and does nothing else (timer stays armed; window ticks
  replace the normal watch-shift work); 07:00 safe checkpoint before the window
  (writers steered to a save point and stopped, no new dispatches/builds/tests/
  reviews/auto-retries, pause recorded as `pause={actor:'schedule'}`); 11:01
  schedule-only auto-resume (only `pause.actor='schedule'` self-resumes;
  `pause.actor='operator'` NEVER self-resumes); the scheduler side holds sends
  for the same window (never sends in-window or on a manual pause).
- glm-5.3-flash tag responses drift to RU labels (`ИНДИКАТОР:` /
  `УРОВЕНЬ ОПАСНОСТИ`) and markdown-bold (`**CONCERN:**`); the parser-tolerance
  round landed for the four shapes recorded in
  `ewr_evidence/ACCEPTANCE_findings.md` - re-check that file before assuming a
  parse failure is new.