# Runtime Testing, Independent Review, Integration, Campaign End

## Runtime testing contract

Unit and integration tests are optional supplemental signals and NEVER proof that a
feature works. Mandatory runtime testing:

- Invokes the actual application/CLI/API/UI through the production path.
- Checks observable user outcomes, not internal call counts.
- Records build/source identity (exact commit/tree/build) and the commands, actions, and
  results of every scenario.
- A UI feature requires actual rendered interaction in the real UI - an endpoint response
  alone does not verify a UI.
- Mocks are allowed ONLY for external dependencies, must be declared with their limits,
  and the feature under test is never mocked. Mock-only or unexecuted real integration is
  never labeled "verified"; a missing runtime capability BLOCKS the task instead.
- Timing: run after the executor declares the feature ready and after each completed fix
  batch - not after each line or intermediate edit.
- An independent runtime test executor (separate from the coding agent) is allowed and
  useful; assign one per task. Its report is evidence, never the independent review.
- Concurrency/retry/durability features need actual runtime reproductions with real
  persistence boundaries and controlled overlap/fault injection when feasible - a
  sequential mock cannot prove atomicity. If scheduling is probabilistic, say so. An
  executor reproduces the pre-fix failure (the fix must make a previously failing
  scenario pass); a regression that also passes on broken behavior proves nothing.
- A failing acceptance run stays unresolved until explained: record failure and load
  conditions, seek a reproducible explanation, assess runtime risk. One passing rerun
  never reclassifies a failure as "harmless flaky".
- Scenario versioning: bind each result to the scenario version; a scenario change
  invalidates prior results just like a code change does.

## Independent review contract

The coordinator MUST commission its own independent review for every frozen candidate -
even if the author ran a self-review or spawned a reviewer subagent itself. Self-review
is optional preparation, never a completion gate substitute.

**Engine selection (v1.7.0):** when the planning-start OCR gate recorded
`review_engine: ocr` (OCR installed and working), the independent review is performed
EXCLUSIVELY by OCR (`ocr review`) and the coordinator derives the verdict from its JSON
output per [ocr-review.md](ocr-review.md) - no inquisitor reviewer session is
commissioned for code, and OCR failures are remediated or escalated, never silently
swapped for another engine. The packet, SHA-binding, and verdict discipline below still
bind; OCR satisfies independence by construction (a separate engine on its own pinned
model, never the authoring session). With `review_engine: session`, the session-reviewer
contract below applies unchanged.

Review packet (assembled by the coordinator, unbiased): task acceptance criteria, source
contracts, exact diff base/tip, runtime evidence, and known findings - the raw material,
never the author's reassuring summary, and never a "already PASS, please confirm"
framing. The reviewer independently inspects every acceptance point.

Reviewer rules (session engine; under the OCR engine these bind the OCR run and the
coordinator's verdict derivation per [ocr-review.md](ocr-review.md)):

- Independent: an inquisitor-style profile/agent when actually available, else a
  separately spawned read-only session; never the implementing session, and never a
  session that authored the change under review. Under the OCR engine, independence is
  the separate OCR process on its own pinned review model - no reviewer session at all.
- Verdict: an explicit, complete `PASS` or `FAIL` plus actionable findings classified as
  acceptance / API / correctness / security. Shell rc=0, a terminated review process, or
  an empty response is NOT a verdict - re-commission until a complete verdict for the
  expected snapshot exists. Under the OCR engine the verdict is coordinator-derived
  from the OCR JSON: run status must be complete/success with reviewed files and full
  acceptance-surface coverage; severity critical/high/medium block (FAIL), low never
  blocks; partial/failed/budget-stopped/skipped runs are not verdicts.
- Incremental verdict discipline: after minimal intake of the frozen snapshot, the
  reviewer's FIRST MUTATING tool call writes a compact verdict skeleton OUTSIDE the
  frozen source tree (in its evidence slot): status `IN_PROGRESS`, the candidate
  commit/tree binding, and the scope/checklist. As criteria complete, the reviewer
  updates it incrementally with completed criteria and evidence links. The skeleton,
  its mtime, or comments alone are NOT a useful progress checkpoint - a checkpoint
  requires a substantive completed criterion with evidence. A partial document, shell
  rc=0, or attempt-budget expiry is never PASS. Keep the final verdict short with links
  to evidence - no gigantic single-tool writes. Writing verdict/evidence files is
  allowed while the code and source remain read-only. Under the OCR engine the analog
  is the run's session JSONL plus the output JSON: transport activity is not progress,
  and only the completed run with a derived verdict counts.
- No edits, commits, merges, pushes, or automatic fixes - not even a temporary edit of
  the reviewed tree. The reviewer may PROPOSE source-mutating probes (negative controls,
  mutation-sensitive checks); the EXECUTOR runs them in a disposable isolated copy,
  archives the evidence, and the reviewer assesses that evidence.
- Re-review after a fix checks: the corrected finding, sibling paths of the same defect
  class (for example claim/release/rebind together; duplicate IDs within one request AND
  across requests; replay/cancel/concurrent-execution variants; permission boundary
  variants), and regressions introduced by the fix.
- Scope stays fixed: out-of-scope systemic findings are reported to the coordinator for
  scheduling as follow-up work; the reviewer does not roam, fix, or expand the task.
- PASS-triage: a PASS verdict does not force immediate integration. If a finding (any
  severity) touches the task's CORE security or acceptance criterion, dispatch a scoped
  fix round before the squash and re-review the repair - a PASS is judged on expected
  inputs and can coexist with the security contract broken on malformed/unexpected ones
  (for example a privacy allowlist that holds for well-formed updates but leaks content
  to logs for malformed ones). The reviewer's explicit "fix next round" recommendation
  is binding triage input, not optional color.
- Coordinator Addendum pattern: when reviewers route small mechanical completions to the coordinator (a one-line wiring the task's allowlist excluded, a missed lint line, a missing retention call), do NOT spawn a new task and do NOT edit source yourself - collect them into a 'COORDINATOR ADDENDUM' section of the next fitting task's brief (the repo-wide final task is the natural holder), each with the reviewer's exact recipe, a test, and a disclosure requirement. Record every post-hoc scope approval in campaign state (`post_hoc_scope_approvals`) and restate it in the relevant review brief so the reviewer judges the disclosed deviation instead of filing it as a violation. Reserve user escalation for contract decisions with behavioral alternatives; a mechanical completion of an already-approved acceptance criterion needs only a recorded decision.
- Frozen-task-file defects: when the frozen task file itself is wrong or self-contradictory (names a
  nonexistent symbol/command, wrong URL, or a shared contract / acceptance criterion that
  can only be implemented in a file the task's own scope allowlist excludes), do NOT let
  the executor improvise and do NOT edit the frozen file (re-hashing it would invalidate
  consent). A factual mismatch is resolved by the executor's SEMANTIC equivalent plus an
  explicit report disclosure; a contract-vs-allowlist contradiction is a CONTRACT
  decision for the user - present both options with their user-facing consequences,
  record the decision in campaign state, deliver it to the executor as the authoritative
  answer, and name the approved extension (with its constraints) in the review brief so
  the reviewer judges the disclosed deviation instead of filing it as a violation. The
  correction lands in the report or a follow-up plan revision, never silently.
- Exactly one active review per candidate; dispatch it exactly once (dedupe by commit).
- Freeze the writer before review: the verdict binds to the exact commit/tree/build; any
  new commit invalidates it and requires a fresh review.
- The coordinator validates evidence and verdict metadata (bindings, coverage of
  acceptance points), not the code itself - substantive code review belongs to the
  reviewer.

Evidence chain: preserve the initial FAIL, the executor fix handoff, the runtime retest,
and the new PASS in campaign evidence BEFORE removing the worktree. Exact SHA binding
prevents stale or self-declared PASS reuse.

A commit arriving is not "feature done": done = executor's explicit ready handoff +
final runtime evidence + clean frozen candidate + independent verdict.

## Git topology

- Worktrees below are created by the EXECUTION session after a validated START - never
  by the planning session (see [handoff-and-start.md](handoff-and-start.md)).
- Capture the original NAMED target branch and its full starting SHA at campaign start.
  Do not assume main/master; do not reinterpret HEAD later. Detached HEAD start: the user
  must name the target branch.
- Campaign integration: a dedicated Orca-managed worktree `{prefix}-campaign` on its own
  branch cut from the NAMED target branch at its pinned starting SHA - never a raw
  SHA/HEAD base. Task worktrees are Orca children of the campaign worktree
  (`--parent-worktree`) and branch from the campaign BRANCH at its CURRENT tip - again
  a branch base, never a raw SHA/HEAD. Record the branch names Orca actually returned
  and compare each returned HEAD to the expected tip before dispatch.
- Task branches NEVER merge to the original target. Only the campaign branch does, once,
  at the end.
- Serialize ALL integration writes: one merge at a time under integration ownership.

## Task squash integration

Task -> campaign is a squash-merge, ALWAYS. For each integration record a receipt:
task source tip SHA, pre-squash campaign SHA, resulting squash SHA and tree, plus
evidence pointers.

- A squash source tip is NOT an ancestor of the squash commit: never use an ancestor
  check as the only idempotency test - match receipts (see crash recovery in
  [state-and-recovery.md](state-and-recovery.md)).
- Integrate only the reviewed snapshot: pin both source and destination SHAs; if either
  ref moved, the candidate's approval is invalidated - re-test/re-review the new
  prospective candidate first.
- Integration conflicts and fixes are delegated to an OMP agent (coordinator never edits
  source), followed by runtime retest and independent review of the integrated candidate.
- A conflicted SQUASH merge has NO MERGE_HEAD: `git merge --abort` fails with "no merge to
  abort" - restore the tip with `git reset --hard HEAD` (the first squash of the pair, if
  already committed, survives; only the conflicted staging is discarded). Route the
  resolution to the OWNING executor: steer it to `git merge <campaign-branch>` INSIDE its
  own task worktree, resolve the conflict preserving EVERY side's contract (name each
  contract explicitly in the steer), run the full suite green, commit the merge - then
  the coordinator re-squashes the resolved branch. One writer who owns both sides of the
  conflict beats a coordinator hand-resolve or a fresh agent that must reverse-engineer
  two intents.
- When two tasks legitimately touch the same shared file (approved extensions, shared
  contracts), expect the conflict at the SECOND integration: check the already-integrated
  diff for overlap with the incoming task's files before squashing, and budget the
  resolution round instead of discovering it mid-merge.
- After the squash: run a post-merge runtime smoke on the ACTUAL campaign tree before
  releasing dependent tasks. A failed smoke blocks all dependent work; fix through an OMP
  agent, then repeat testing/review. Never silently reset published or durable history.
- A post-integration FIX to an already-squashed task lands as ONE commit on the task
  branch; integrate it with a single-commit diff instead of re-squashing the whole
  branch: `git -C <task-worktree> diff <fix>~1 <fix> | git apply --3way` in the campaign
  tree, then commit. A branch that carries its own merge commits (e.g. a prior conflict
  resolution) re-squashes its ENTIRE history against a campaign tip that already contains
  most of it - guaranteed content conflicts in files the fix never touched.
- A post-merge smoke can fail on TEST ISOLATION, not product code: a polluter test that
  writes CWD-relative files (e.g. a default `data/evidence.db`) is invisible in its own
  worktree and only trips a guard test another task added - and guard ordering is
  alphabetical, so an m-named guard may skip before an s-named polluter even runs.
  Diagnose by per-file bisect (delete the artifact, run each test file, check which
  recreates it), verify the LIVE production database is byte-untouched before treating
  it as an integration failure, route the hermeticity fix to the polluter's owning
  executor, and record any remaining order-masked polluter as a named hygiene-task item
  so the final repo-wide pass kills the class.

## End of campaign

1. Every task TODO done; every required runtime scenario exercised.
2. Full campaign acceptance plus seams runtime test at the EXACT campaign tip, then
   independent final review at that same tip. The final review brief is a DIFFERENT
   artifact from a per-task review brief - design it campaign-wide: (1) walk EVERY
   finding ID of the source audit against the whole campaign diff (in-scope -> closed
   and verified; out-of-scope -> Non-goal untouched), do not trust the 13 per-task
   verdicts to cover the union; (2) a seams checklist of cross-task interactions on the
   tip (each shared contract composed with its neighbors); (3) sample-read the risky
   hunks of the union diff yourself-ranked files (main/store/correlate/bot) instead of
   delegating to per-task verdicts; (4) require a residual-risk statement that names
   every carryover finding and confirms it is recorded in campaign state, not lost;
   (5) the verdict line means MERGEABLE at this exact tip. Bind all commands to the
   tip SHA and a fresh basetemp, including the repo-wide lint pass and the live-diagnose
   scenario. Under the OCR engine the final
review is one `ocr review --from <target-branch> --to <campaign-tip>` run (effort
medium, JSON output, budget-capped) with the coordinator-derived verdict per
[ocr-review.md](ocr-review.md#4-final-review).
3. If the original target moved since the start: integrate the latest target into the
   campaign through the same fix/test/review rules and re-run final runtime verification.
   Never clobber the target or assume old acceptance still applies.
4. Verify expected refs immediately before merging (under integration ownership,
   coordinator only). Default final merge is `--no-ff` to retain task squash commits and
   mark the campaign boundary - this choice was recorded in the plan approval.
5. Post-final-merge runtime smoke ON the target.
6. LIVE DATA MIGRATION (data-heavy campaigns): if the campaign shipped schema migrations, the live production database is migrated by the COORDINATOR after the campaign merge, with the migration chain's own discipline - never by committed code paths and never by an executor. Runbook: (1) run the backup step FIRST and verify the backup is a real PRE-migration snapshot (open read-only: legacy schema still present, original row counts, integrity ok) - a backup taken after the first migration is not a restore point; (2) apply the migration chain in order on the live DB; (3) verify: idempotency rerun is a no-op, PRAGMA integrity_check ok, row-count deltas match the reviewed migration's counters, poisoned/target rows actually gone; (4) record backup path + results in campaign state and the user report. ORDERING RULE: migrations must land BEFORE the first production run of the new code (reviewers will flag the deploy-window OperationalError class otherwise) - since merge-to-target is not deployment, the safe sequence is merge -> migrate live -> operator restarts production.
6b. PRODUCTION-CHECKOUT DISCIPLINE (the merged-to checkout IS the production
    deployment directory - a service/launchd job runs the runtime from it):
    - After the live in-place migration, re-run the FULL suite, not just the
      migration tests: guard tests encode environment assumptions ("live DB is
      unmigrated"), and the migration invalidates the premise silently AFTER the
      smoke snapshot was green. Update such guards to accept the known production
      schema version (skip with a disclosure naming the version) and still FAIL on
      unexpected state - never delete the guard, its test-leak purpose stands.
    - A production restart loads the code existing AT restart time. Every source
      edit after the last restart leaves production stale: once the final code
      state is reached, restart the service once more and verify the NEW PID and
      start time before claiming production runs the fix.
7. Archive receipts and evidence outside every disposable worktree; stop scoped test
   resources; remove the campaign worktree only after the smoke passes.
8. Write `{prefix}_REPORT.md`. The campaign is done only when ALL stage TODOs are done.
9. Push/publication/deployment remain disabled unless separately approved. Merge is not
   user delivery: if packaged/installable delivery was requested, runtime acceptance
   includes it.

## Post-campaign follow-up routing (carryover findings)

When the user asks to close a residual-risk finding from the report, recommend the
route by COHESION, not size: one defect class = one rule applied across N files (a
contract inversion like "total failure must raise, never collapse into []") is ONE
task - fix it directly in the target checkout with the full gates (full suite,
repo lint, injection/scenario tests), rewriting the tests that pin the OLD contract
to expect the new one, and offer an independent review afterwards. A batch of
INDEPENDENT tasks with dependencies or shared-contract negotiation is a campaign.
Never spin planning machinery for a single class, and never hand-wave a multi-task
batch as a "quick fix".

### Off-campaign independent review (uncommitted hotfix in the target checkout)

When that route ends with "offer an independent review afterwards", commission it
WITHOUT campaign machinery - no worktrees, no DAG, no state files. What is skipped is
the machinery, never the reviewer discipline: the independent-review contract above
(unbiased packet, read-only, explicit complete verdict) applies unchanged.

- Brief: `plans/<slug>/review_brief_r<N>.md` under the repo's ignored plans area.
  Anatomy: the author's claims listed AS CLAIMS with an explicit "the author's numbers
  are not authoritative - recount and rerun"; HARD LIMITS (no edits/commits, no live
  Telegram/SMTP/LLM, and NAME any production process that runs from the same checkout
  so a read-only reviewer skips live fetches instead of flagging or running them);
  self-run verification commands with a fresh basetemp and a hermeticity check (delete
  the known repo-relative artifact, run, assert it did not reappear); the deliverable
  path with EXACTLY one final `VERDICT: PASS|FAIL` line.
- Dispatch: verify the named reviewer mechanism actually resolves in the runtime
  before trusting its label - a profile name carried over from a previous campaign may
  not exist; substitute honestly (keep the resolved model ID, record the
  substitution). For a single review the user explicitly requested, a headless
  `omp --model <resolved> -p "<brief pointer>"` run in a background terminal with
  completion notification is acceptable - disclose it, log stdout to a tmp file, and
  archive the deliverable to the evidence path the moment it lands (it exists only in
  the transcript until written to disk).
- Reconcile the author's report yourself WHILE the reviewer runs - do not wait for the
  verdict to check claims: count tests via `pytest --collect-only -q`, rerun the full
  suite/lint/scenario gate, and reconcile itemized lists against their stated totals
  (an itemization summing to a different number than the headline claim is a REPORT
  error - flag it separately from code correctness, and feed the reviewer the raw
  claims, not your corrections, so its check stays independent).
- Verify a "production was restarted on the fixed code" claim by comparing process
  start time against source mtimes: `ps -o lstart -p <pid>` must postdate the newest
  mtime in the source tree the process imports - a restart before the last edit leaves
  production stale.

## Cleanup

- Final evidence lives OUTSIDE every disposable worktree, INCLUDING the campaign
  integration worktree. Canonical artifacts stay in the original repo's plans/ path (or a
  durable user-approved path). Plans and evidence are never deleted as "test artifacts".
- Remove only inventoried disposable items: test fixtures, ports/processes belonging to
  the task, sessions, worktrees - and prove each removal (process gone, port free,
  worktree absent from `worktree ps` / `worktree list`).
- Squash trap: after a squash-merge, git may report the task branch as "unmerged". NEVER
  auto force-delete based on that status text. Prove the recorded receipt (squash SHA,
  tree, post-merge smoke) and archive a recovery ref or bundle if needed, then delete
  with precisely scoped, approved commands.
- Dirty or untracked work in a worktree slated for removal: rescue it into the campaign
  evidence/plans area or PAUSE cleanup - never destroy it.
- The mandatory cleanup checkbox is checked only after the actual verified removal, not
  as a promise. Resource reuse waits for cleanup completion.
- Teardown order per worktree: close terminals and verify processes stopped -> archive
  evidence -> safety checks -> `worktree rm` (selector form). See
  [hermes-orca-omp.md](hermes-orca-omp.md#teardown).
