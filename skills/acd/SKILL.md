---
name: acd
description: Orchestrate multi-agent dev campaigns in Orca worktrees
version: 1.7.1
metadata:
  hermes:
    category: software-development
---

# Autonomous Campaign Development

Run a multi-task development campaign with OMP coding agents in Orca-managed worktrees.
You are the coordinator: you plan, dispatch, integrate, monitor, and clean up - you never
write source code. One explicit plan approval authorizes WHAT the campaign may do; a
separate explicit START, given in a distinct fresh session bound to a frozen manifest,
begins execution. Runtime evidence plus independent review, never unit tests or agent
self-reports, prove each task. Unattended coordinator wakeups are sustained only by a
verified wakeup mechanism - the bounded event watcher with completion notification
(Option A, recommended for unattended runs) or the native session heartbeat
(Option B) - never by the observer scripts.

## When to Use

- The request decomposes into several coding tasks with dependencies, shared contracts, or
  parallelizable work, and you can dispatch OMP agents into Orca worktrees and at least one
  independent reviewer session.
- An audit/review-first campaign (deliverable = findings report, user then approves what
  to fix) runs on the planning-time machinery only: coordinator gathers runtime facts
  read-only (DB stats, live probes, scheduler checks), commissions independent read-only
  reviewer sessions in parallel, and archives each reviewer's output under
  `{prefix}_evidence/reviewN_<topic>.md` immediately on arrival - a finished review
  exists only in the delegation result until written to disk; no DAG, worktrees, or coding agents until the
  user approves the findings as a follow-up campaign. Record the user's decisions on the
findings (and the approved fix order) in the audit report itself; frame each
finding's severity against the ACTUAL deployment threat model, not the generic
worst case - a world-readable credential file on a single-user local host is
process-level hygiene (low), not a vulnerability (fix it anyway, label the risk
honestly), and inflating it erodes trust in the whole report. the follow-up campaign's
INTENT cites the audit report and its evidence files as repository discovery instead of
re-discovering, and dispositions EVERY finding ID into a package or an explicit Non-goal
with a reason - a finding the research covered but that sits in neither a package nor
Non-goals is the classic scope hole a critic flags as blocking, and the executor of a
related task will absorb it as scope creep.
- Not for: single-task fixes you do yourself, pure research, or operations without code.
- This skill is a generic default. Repository instructions (for example AGENTS.md), hooks,
  permission systems, and the current campaign approval always bind; surface conflicts
  instead of bypassing them.

## Roles

- **Coordinator (you)**: plans, settles shared contracts centrally, dispatches, integrates,
  monitors, keeps state. Never implements features or fixes, never performs substantive
  code review, never edits source - conflict resolutions go back to an OMP agent.
- **OMP coding agent**: exactly one writer per task worktree; develops, fixes, retests,
  writes evidence.
- **Runtime test executor**: exercises real-runtime scenarios per task; may be separate
  from the coding agent; its report never substitutes for independent review.
- **Independent reviewer**: two engines, selected by the OCR gate at planning start
  (section 0): when OCR (`ocr` CLI) is installed and working, code review runs
  EXCLUSIVELY through OCR and the coordinator derives the verdict from its JSON output;
  otherwise an inquisitor-style profile or agent when actually available, else a
  separately spawned read-only session - never the implementing session. Either engine
  yields an explicit complete PASS or FAIL verdict plus actionable findings; no edits,
  commits, merges, pushes, or automatic fixes. Read-only is an enforced capability when
  available and an explicit mandate otherwise. Contract:
  [references/ocr-review.md](references/ocr-review.md).

## Procedure

### 0. Code-review engine gate (OCR, v1.7.0)

At the very start of planning, detect OCR (`ocr` CLI, alibaba/open-code-review):
resolve the binary (PATH plus the runtime's npm global bin dir when sandboxed PATHs
hide it) and run `ocr version`. If installed and working (`ocr llm test` passes), ALL
code review - per-task and final - runs EXCLUSIVELY through OCR: no inquisitor reviewer
sessions for code, and no silent fallback on OCR failure (remediate or escalate to the
user). If not installed, OFFER installation once at the start
(`npm install -g @alibaba-group/open-code-review`); a declined offer records the standard
session reviewer for this campaign. Record the decision (`review_engine`: `ocr` or
`session`) in HANDOFF and STATE. The planning critic and runtime testing are unchanged.
Full contract: [references/ocr-review.md](references/ocr-review.md).

### 1. Intent and mandatory repository discovery

Capture user intent, clarify consequential ambiguity, and brainstorm functionality; the
coordinator may reason and recommend scope. Perform MANDATORY bounded, read-only repository
discovery of relevant instructions, dependencies, interfaces, patterns, and test/runtime
entry points - trace symbols rather than guessing, but do not deeply implement or perform an
exhaustive review. Inspect repository manifests and lockfiles not only to list current
dependencies but also to identify (a) already-installed libraries or runtime standard-library
modules that can cover part of the requested work, and (b) dependency/license/footprint
policies constraining library adoption (for example `stdlib-only` or zero-dependency
mandates, license restrictions, bundle/binary constraints, package manager + lockfile).
Record candidate functional slices - both whole-feature and sub-problem building blocks -
to evaluate for open-source library coverage in Phase 2. Record outcomes and evidence in
`{prefix}_INTENT.md`. Do not create a DAG.
Full contract: [references/planning-and-design.md](references/planning-and-design.md).

- If the request continues a MULTI-PHASE roadmap, settle the HANDOFF SCOPE explicitly at
  intent time: one campaign covering the ENTIRE remaining roadmap (with INTERNAL operator
  gates - e.g. live/network/send components armed-but-launch-gated on the operator's
  explicit word) versus one campaign per phase. Operators who expect a single orchestrator
  handoff for the rest of the roadmap read a next-phase-only plan as under-delivery, and
  per-phase re-planning re-buys intent/research/critique every phase. Record the chosen
  scope and the gate mechanics (which components are auto-run, which are
  operator-word-gated) in the INTENT; an unanswered scope question defaults to asking,
  not to the coordinator's habit.
- If the campaign is GREENFIELD (the application repository does not exist yet), create a
  minimal repo at planning time — `git init` on the named target branch plus README and
  .gitignore only, NO application code — so the durable planning artifacts get their
  `plans/{campaign_name}/` home per the artifact convention; record the bootstrap commit
  as the starting SHA and disclose the repo creation in INTENT and at the approval gate.
  Planning artifacts parked in a home/temp directory break the manifest convention
  silently (nothing freezes their hashes), and a plans/ tree written before the repo
  exists has to be migrated by hand later.
- If the invoking prompt arrives truncated or only partially delivered (visible
  fragments of the user's request, missing middle lines), settle the actual ask
  FIRST with ONE structured clarify that offers the concrete campaign tracks in
  plain language (full planning run vs continue-as-handoff-session vs summary
  only) - a lost instruction silently re-scopes the campaign, and re-planning
  after the fact burns a full phase loop.

### 2. Web research and architecture

Perform MANDATORY web research for every campaign, scaled to feature size, novelty, and risk.
Retrieve and cite current primary/authoritative sources; never substitute model memory for
failed web access. Search for open-source, popular, and non-deprecated libraries covering the
WHOLE requested functionality or specific parts/sub-problems (whole and partial coverage)
BEFORE designing custom implementations; search order: (1) existing repository dependencies
and the language standard library, (2) whole-functionality open-source libraries/plugins/
tools, (3) partial/sub-problem open-source libraries. Verify every candidate through LIVE
primary sources - both the package registry page/metadata AND the upstream source repository,
never model memory - and accept only libraries that are:

- Open-source and license-compatible: a verified OSI-approved license compatible with the
  repository license/policy - no proprietary/SSPL/BSL or conflicting copyleft unless the
  user explicitly approves it.
- Popular and battle-tested: live adoption evidence (downloads/dependents,
  stars/contributors, or ecosystem-standard standing proportionate to the niche).
- Actively maintained and NOT deprecated: upstream repository not archived, package not
  marked deprecated/yanked in registry metadata or README/issues, no upstream notice
  directing users to a successor, and compatibility with the repository's current
  language/runtime/framework versions - stable feature-complete maturity is not abandonment.
- Security and footprint fit: no unpatched critical advisories/CVEs, proportionate
  transitive/native build weight, and compliance with explicit `stdlib-only` or bundle
  constraints.

Reuse-first anti-NIH default balanced against bloat: adopt qualifying libraries by default
for non-trivial functionality; writing custom code where a qualifying library exists
requires explicit evidence-backed justification in `{prefix}_RESEARCH.md`. Conversely, do
not add external micro-packages for trivial ~10-20 line standard-library operations. If a
library covers ~80-100% of the requested capability and collapses a multi-task build into
thin integration, surface that whole-coverage finding to the user instead of padding custom
tasks to justify a multi-agent DAG. Produce `{prefix}_RESEARCH.md`: compare architecture
patterns, choose one using repository evidence and research, and map decisions back to
intent. Include substantive, proportionate Security and UX analysis, especially for big,
sensitive, or user-facing features. Settle shared API/schema/resource direction centrally.
Set `research.oss_library_evaluation_completed: true` in `{prefix}_PLANNING_STATE.json` and
`{prefix}_STATE.json` only after the live-verified OSS evaluation is written into
`{prefix}_RESEARCH.md`. No task DAG yet.

Prove every external runtime behavior the chosen architecture depends on with a bounded
spike BEFORE the critique round - a handful of real invocations covering exit codes,
stdout purity, timeout behavior, capability restriction, and per-call cost/usage, recorded
as measured results in RESEARCH. "Installed and assumed" reads to a critic as an
unverified claim presented as settled architecture, comes back as a blocking finding, and
discovering contrary behavior after CONVERGED forces a full re-convergence.

### 3. Independent critique and revision loop

Commission an independent read-only critic and preserve rounds in `{prefix}_CRITIQUE.md`.
architecture/research evidence, Security, UX, and execution readiness. The critic audits OSS
build-vs-reuse coverage: live non-deprecation/popularity/license evidence, anti-NIH
justifications, supply-chain/CVE posture, and dependency/lockfile execution readiness. Revise
the design, answer every finding, and repeat a fresh full critique. Loop until `CONVERGED` with no
unresolved blocking findings, bound to the current artifact hashes. If architecture
contradicts explicit user intent, user intent wins: revise the architecture or surface a
genuine infeasibility/trade-off; never silently change requirements. Material intent changes
return to phase 1; material architecture/research changes return to phase 2. Non-convergence
pauses with evidence and options.

### 4. DAG and task decomposition (only after convergence)

The DAG gate requires completed intent + repository discovery, actual cited web research,
and a `CONVERGED` independent critique bound to current INTENT/RESEARCH hashes; record these
in `{prefix}_PLANNING_STATE.json` and STATE. Only now create durable files inside the
repository (never chat memory or temporary directories):
`plans/{campaign_name}/{prefix}_PLAN.md` plus one `{prefix}_{task_name}.md` per task.
Templates: [templates/PLAN.md](templates/PLAN.md), [templates/TASK.md](templates/TASK.md).
Preserve traceability from intent through research/converged architecture to each task and
its acceptance/runtime scenarios; decomposition may not silently expand or contradict intent.

- Campaign/task names are English lowercase slugs; `{prefix}` is a unique short
  abbreviation. Worktree display names are `{prefix}-{task_name}`; reserve
  `{prefix}-campaign` for the integration worktree.
- Every task file carries: goal, scope allowlist (explicit paths), non-goals,
  dependencies, shared resource/API/schema contracts, acceptance criteria, and an
  actionable Real Runtime Testing section.
- Resolve every unknown runtime command honestly before dispatch - never invent commands,
  never let a green unit suite substitute for a real one.

Plan the DAG with explicit dependency edges and resource exclusions (files, APIs,
migration ordering, schema ownership, lockfiles, build output, ports, fixture data,
databases, external side effects). Pin exact approved package names, version constraints,
and purpose in shared contracts; forbid coding agents from ad-hoc unapproved package
installs, and serialize manifest + lockfile updates through a dedicated prerequisite
foundation task or exclusive resource ownership so parallel worktrees never collide on
lockfiles. Possible parallel groups are explanatory views, never
fixed-wave barriers. Size tasks for the actually chosen worker model, not a hard-coded model.

### 5. Model questionnaire

Before development, ask once: coding model, fallback model, independent reviewer model,
and optionally a heavyweight final-review model for exact-head final reviews. Each
answer is `default` (the relevant runtime/profile's actual configured default - never
an orchestrator-chosen stand-in) or an exact available ID; fallback and final-review
may additionally be none. Record requested AND resolved IDs, verify the actual startup
model of every agent, and pin resolved defaults for reproducibility after restart
unless the user changes them. Never hardcode specific vendor models into the plan
(neither for wave execution nor for final review); a heavyweight final-review model is
the user's explicit choice, not a requirement. With no fallback: same-model session
repair is allowed; a failure requiring another provider or model pauses for user
input. Never silently pick an unapproved model, never print credentials. When the OCR
engine is selected, the reviewer model (and the optional final-review model) is OCR's
model: verify it is served by OCR's endpoint and supports native tool calling, pin it
in OCR's provider config, and pass it explicitly on every run
([references/ocr-review.md](references/ocr-review.md)). Mechanics:
[references/hermes-orca-omp.md](references/hermes-orca-omp.md). When a choice arrives as
a standing approval from the operator or memory rather than a fresh questionnaire answer,
resolve the named slug against the ACTUAL provider surface before recording it as
approved — grep the proxy's model config for `model_name` (or check the profile
registry): a remembered or handoff-carried name can be a retired alias or a profile
label, not a real model ID, and an unresolvable "approved" ID surfaces only as a
first-dispatch failure.

### 6. One approval gate (WHAT)

Present the plan plus resolved models and the converged design; obtain ONE explicit
approval of WHAT the campaign
may do. Newly adopted third-party dependencies (package, version constraint, license) are
presented clearly inside this single WHAT gate - pausing earlier only for license conflicts,
new host/system binary prerequisites, or the Phase 2 whole-campaign collapse disclosure. It
authorizes scoped development, tests, reviews, task squash merges, the
campaign completion merge, and safe cleanup - record the final-merge strategy (default
`--no-ff`) in the approval. Approval is NOT START and adds no per-task human gates: the
planning session then writes the durable HANDOFF plus its hash manifest
([templates/HANDOFF.md](templates/HANDOFF.md)), records state lifecycle
`awaiting_fresh_session_start`, and STOPS - it never creates execution worktrees or
starts coding/execution agents, even though the plan is approved. The phase-3 read-only
planning critic is the sole planning-time delegated-session exception, not execution START.
STOP and ask the user when: scope or
contracts change in a way that needs a decision, a destructive action looms, capability
or access is missing, or non-convergence is evidence-based. When a decision does go to
the user (approval gate, design choices, the model questionnaire), unfold each question
in chat BEFORE the structured ask: state the concrete behavior each option produces and
which risk it trades - bare option labels with project jargon make the user ask you to
explain them, costing a round trip and risking a wrong default. Ask decision questions
ONE per structured ask, in plain non-technical language (what the user will see, get,
and decide), not tool/model names alone: a multi-question batch form can sit unanswered
and lose every answer to timeout while the operator is away, while sequential single
questions get answered in dialogue. For a long document the user must review, first
deliver a condensed plain-language summary that ends with the document's own review
questions - handing over the raw artifact stalls the gate. Push, publication, and
deployment are separate explicit permissions.

### 7. HANDOFF and fresh-session START

Execution begins ONLY in a distinct, new, clean coordinator session when the user
explicitly says START (the exact prompt from the HANDOFF), never in the planning
session. On START: record the execution session identity; recompute the manifest
(frozen PLAN/task/contract/HANDOFF hashes) and match it against state - drift invalidates
consent and stops for reconciliation, never a quiet re-hash; validate repo, named target
branch, starting SHA, worktree absence/ownership, and actual capabilities; resolve every
runtime command honestly, never guess. Record start and approval independently; missing
runtime identity cannot claim enforced clean context (explicit operator confirmation,
recorded start without re-gating. START - and adoption of an already-running campaign -
must ALSO establish and verify a sanctioned coordinator wakeup mechanism in the
execution session before any claim of autonomous monitoring. Option A: spawn the
bounded event watcher with `notify=true` and prove the chain - at least one event
exit AND one `SLICE_TIMEOUT` exit, each -> completion notification -> coordinator
turn acting on the exit summary. Option B: a terminal controller (the operator, approved
automation, or the safely pinned owning coordinator) installs
`/loop 30m <instruction> --later --forever`
with a bounded campaign instruction through the guarded, identity-verified Orca
terminal path - the slash interface is user-side input and the coordinator model
cannot type it - then TWO automatic no-nudge cycles with duty receipts,
completion/stall handling, and stop control are proven. An armed-but-unverified
heartbeat, an unverified watcher spawn, or a missing controller means the campaign
is NOT autonomous: say so. Full wakeup contract:
[references/coordinator-heartbeat.md](references/coordinator-heartbeat.md). Full START
contract: [references/handoff-and-start.md](references/handoff-and-start.md).

**Mandatory chat-kind coordinator step (before the session is called autonomous).**
For a chat-kind coordinator (the campaign chat served through the Orca chat
gateway), immediately after kickoff and BEFORE declaring the session autonomous:

1. Create the served directory with the campaign pins: `campaign-chat.env`
   pinning `CAMPAIGN_CHAT_ID`, `ORCA_ASAR_DIR`, `CHAT_SEND_JS`,
   `ORCA_USER_DATA_PATH`, `ORCA_CLI_PATH`, `ORCA_RUNTIME_ID`,
   `HERMES_STATE_DB` (state.db path, read-only use only), and
   `CAMPAIGN_STATE_PATH` (the campaign STATE json - MANDATORY in production;
   its creation is part of this normal START flow, no manual environment prep),
   plus the dispatch-pinned `runtime.json` (0700 on the directory).
2. Provision the FULL mandatory served-artifact set with the ONE canonical
   entrypoint (the coordinator self-provisions everything — a plain hand-made
   surface is the pre-F1 defect class that fail-closed every reconcile arm):

   ```bash
   skills/acd/scripts/provision_served.sh provision <served-dir> <run-tree> <writer-jsonl> <writer-handle> [campaign-id]
   ```

   This instantiates the versioned templates with THIS surface's served pins:
   `ownership_stamp.json`, `runtime.json` (only when absent — the dispatch owns
   it), `runtime_shas.json` (via the controller's `hash-pin`),
   cron_identity.json`, `chatkind_loop_instruction.md` (the step-2 sed
   instantiation below, done for you), and `arm_watcher_wrapper.sh` from
   `templates/arm_watcher_wrapper.template` (placeholders `@SERVED_DIR@
   @RUN_TREE@ @WRITER_JSONL@ @WRITER_HANDLE@ @RESOLVER_PATH@
   @BOUNDED_WATCHER@` substituted at provision time; a provisioning run with a
   REAL writer triplet also records the `ARO_WATCH_RUN_TREE` /
   `ARO_WATCH_WRITER_JSONL` / `ARO_WATCH_WRITER_HANDLE` duty pins on the served
   env — the reconcile recovery arm reads them back; a pure slice-timeout
   provisioning (any field `-`) records NO duty pins). On pair-gate surfaces
   (bridge shapes) it also runs `provision_pair.sh`; a single-id dir gets the
   documented NO-PAIR skip. Idempotent (a re-run never duplicates, clobbers,
   or re-arms anything), live-watcher-safe (F4: an existing age-matched watcher
   is never killed, overwritten, or re-armed — the provisioner makes the arm
   surface AVAILABLE, it never arms), and campaign-isolated (paths/pins read
   from THIS served env only). Verify with `provision_served.sh inventory
   <served-dir>` (exit 0 = the full provision-time set present).
   Re-run after ANY upgrade of the pinned runtime trio (hash-pin refresh) —
   an EXISTING pre-F1 campaign is upgradeable exactly this way: its OWN
   coordinator runs the NEW provisioner against its OWN served dir; a
   reconcile never auto-mutates a foreign served dir. MIGRATION CONTRACT
   (repair-3): the in-reconcile RECOVERY ARM is NOT a migration path — it
   arms only from a FULL trustable triplet (real watched writer
   worktree/jsonl/handle duty pins on the served env) and refuses loudly
   otherwise (triplet-incomplete / wrapper-defective / no-duty verdicts);
   a pre-F1 surface migrates via a FULL `provision_served.sh provision`
   run with the real handles — or stands on the honest no-duty verdict.
   The reconcile NEVER instantiates a `"-"`-triplet wrapper (a
   `-|-|-` watcher ERROR-exits within seconds) and never counts an
   existing defective wrapper as readiness.

   The instruction copy step remains visible for the record (a plain `cp`
   does NOT instantiate the metavariables; provisioning does the equivalent):

   ```bash
   sed -e 's/{prefix}/<prefix>/g' -e "s|<served>|<served-dir>|g" \
     skills/acd/templates/chatkind_loop_instruction.md > <served-dir>/chatkind_loop_instruction.md
   ```
   (`{prefix}` becomes the campaign prefix, `<served>` the served dir path; the
   template carries the same note.) Identity binding contract: the surface
   binding is accepted when `campaign_controller.sh <served-dir> identity-check`
   exits 0 with `IDENTITY: ok` (pair-verified bridge surface); exit 0
   `IDENTITY: none` = single-id gateway-routed shape, proceed as today; exit 3
   `IDENTITY: refused` = the IDENTITY-REFUSED verdict as today. ESTOP-first
   ordering unchanged; an unknown/absent pair on a bridge shape still refuses.
3. Arm the backup loop DEFERRED - prepare the install parameters at START
   (served dir + instruction copy from step 2), then arm via `set --after-idle`;
   NEVER an immediate send (a busy coordinator turn makes the gateway refuse a
   new loop natively, and a send never interrupts the turn):

   ```bash
   campaign_controller.sh <served-dir> set --after-idle <served-dir>/chatkind_loop_instruction.md 30m
   ```

   Exit 0 `ARMED: receipt <served-dir>/install_receipt.json` means ARMED, not
   installed - never count it as success. Claim autonomy ONLY after the receipt
   says `installed` AND the coordinator has itself re-verified the durable
   `loop:<sid>` row (all fields, status active). A `refused-agent-running` or
   `budget-exhausted` receipt re-arms with backoff (max 2 re-arms), then pings
   the operator. 1m is allowed ONLY for acceptance runs, never for a production
   campaign. The scheduler never sends on a manual operator pause, on lifecycle
   paused/needs_operator/completed in the pinned campaign STATE, inside the
   weekday 07:00-11:01 Europe/Warsaw window, or without BOTH-leg idle
   confirmation (turn lease absent/expired AND Orca positively idle - anything
   else is «простой не подтверждён»: hold, no send). A missing or unreadable
   `CAMPAIGN_STATE_PATH` pin holds the scheduler without send in production;
   the only skip is the designated isolated test mode (`INSTALL_TEST_MODE=1`,
   recorded in the receipt).
4. Run `campaign_controller.sh <served-dir> status` to capture the legacy
   situation (`ROWS: loop=… legacy=…`) BEFORE the session is called autonomous.

The watcher (Option A) stays the PRIMARY mechanism; the loop is a BACKUP tick
only - it restores a vanished watcher (pid+start match) and watches lifecycle; it
never replaces watcher verification. The chat-kind session is autonomous only when
the watcher chain is proven AND the backup loop is confirmed.

**Served-artifact contract (f1prov — provision-time vs controller-runtime).**
Every served artifact belongs to exactly one set; the boundary is WHO writes it.

- Provision-time set (self-created by `provision_served.sh provision` at START;
  every one has a producer on the START path AND a consumer): `campaign-chat.env`
  (operator START step; consumer: every controller invocation's pin gate),
  `ownership_stamp.json` (provisioner; consumer: cron-surface identity gate +
  receipt_waiter fail-closed identity), `runtime_shas.json` (hash-pin; consumer:
  `verify_hash_record` — every arming call refuses on drift),
  `provisioned_pair.json` (`provision_pair.sh`, pair-gate surfaces only; consumer:
  the G1-G3 pair gate), `cron_identity.json` (provisioner; consumer: the
  cron-surface STATE cross-check), `chatkind_loop_instruction.md` (instantiated
  template; consumer: the installed loop tick), `runtime.json` (dispatch pin,
  created when absent; consumer: the arm wrapper's runtime-id read),
  `arm_watcher_wrapper.sh` (instantiated template; consumer: the reconcile arm
  leg — with the wrapper present the F1 arm works; without it the fail-closed
  verdicts stand; the arm leg distinguishes no-duty / triplet-incomplete /
  wrapper-defective / full-triplet recovery — it NEVER arms a `"-"`-triplet
  wrapper), and the `ARO_WATCH_RUN_TREE` / `ARO_WATCH_WRITER_JSONL` /
  `ARO_WATCH_WRITER_HANDLE` duty pins on `campaign-chat.env` (provisioner,
  real-triplet runs only; consumer: the recovery arm's writer-duty
  classification).
- Controller-runtime set (written by the pinned trio at RUN time, NEVER by the
  provisioner): `controller.lock(.claim)` (single-flight), `send_ledger.jsonl`
  (send audit), `watcher.pid` / `watcher.started` / `watcher-events.jsonl`
  (the arm wrapper / watcher itself), `install_intent.json` /
  `install_receipt.json` (the deferred scheduler), `invoker_identity.json`
  (detached-surface snapshot), `pause_origin.json` (controller pause),
  `.cleared_rearm_used`, `.cron_1101_armed`, `.cron_legacy_migration_noted`
  (reconcile exactly-once / cron-arm markers).

### 8. Topology

The EXECUTION session (after START) captures/validates the original NAMED target branch
and its full starting SHA; do not assume main/master and do not reinterpret a detached
HEAD later - a detached start requires the user to name the target. At START create ONE
campaign worktree `{prefix}-campaign` whose branch is cut from the NAMED target branch,
then create every task worktree as an Orca CHILD of the campaign worktree based on the
recorded campaign BRANCH - always branch bases, never a raw SHA or HEAD - so the whole
campaign nests under one root in the Orca worktree tree. Orca may auto-generate branch
names: record the actually returned branch and HEAD; on a HEAD mismatch, do not start.
Full contract:
[references/runtime-review-and-integration.md](references/runtime-review-and-integration.md).

### 9. Per-task loop

Mandatory stages in order: develop -> runtime test-loop -> independent review-loop -> squash
integration/conflict handling -> post-merge runtime smoke -> preserve evidence and cleanup
([templates/TODO.md](templates/TODO.md)). Test -> fix batch -> test; review FAIL -> executor
fix -> runtime retest -> fresh independent review. No fixed iteration limit: repeat while
evidence shows progress. New tested or reviewed changes invalidate prior verdicts; bind
every result to the exact commit/tree/build and scenario version. The coordinator
commissions the independent review itself, with an unbiased packet (acceptance criteria,
contracts, diff base/tip, runtime evidence, known findings) - author self-review is
optional preparation, never a gate. When a task file splits work into MILESTONES with
per-milestone ACCEPT gates, brief the executor to deliver ONE milestone and STOP at its
ready handoff awaiting the coordinator's steer - an executor that rolls into the next
milestone invalidates the gate and burns the review round. With the OCR engine the
review is one `ocr review` run per frozen candidate (commit mode, effort low, JSON
output, budget-capped); the coordinator derives PASS/FAIL from the findings - severity
critical/high/medium all block, low never blocks - and a partial/failed/skipped run is
never a verdict. Detailed contracts:
[references/runtime-review-and-integration.md](references/runtime-review-and-integration.md);
OCR protocol: [references/ocr-review.md](references/ocr-review.md).

### 10. Concurrency

At most THREE simultaneously active coding agents, fix and remediation agents included;
no hidden fanout. One writer per worktree; reviewer ownership prevents simultaneous
mutation. A task starts only after its prerequisites are independently reviewed,
squash-integrated into the campaign, and post-merge smoke tested. A task releases its
dependents the same way - never on the executor's done message. Cleanup is mandatory,
tracked, and gates resource reuse.

### 11. State and monitoring

Default quiet window (GLOBAL RULE, every campaign, enforced at EVERY stage - planning,
HANDOFF, START, RESUME, and interrupt recovery): Monday-Friday, Europe/Warsaw;
07:00-11:01 is a FULL development pause - writers, tests, builds, reviews, and automatic
retries included (WRITERS PAUSE TOO, not just the coordinator). At 11:01 automatic
continuation resumes schedule-paused work from its saved place. Saturday and Sunday have
NO restrictions. A manual pause ALWAYS outranks automatic resumption - a manual-pause hold
is never self-released. A campaign may override the schedule ONLY with an explicit override
recorded in its frozen PLAN/HANDOFF package; absence of an override means the default
applies. At window start interrupt in-flight writer sessions (`orca terminal send
--interrupt`), leave uncommitted work in the tree, send a park message naming the resume
time; at window end ping each parked writer to resume exactly where it stopped. No
dispatches, nudges, OCR runs, or suite launches inside the window - a "finishing round"
burns tokens at the peak rate the window exists to avoid. Fail-closed on every unreadable
window check; warn the operator in advance if stopping or continuing on schedule is
impossible.

Canonical campaign state lives in the campaign directory as `{prefix}_STATE.json`
(schema 2: lifecycle `planning`/`awaiting_fresh_session_start`/`executing`/`completed`
with planning and execution sessions and the start recorded independently),
`{prefix}_TODO.md`, `{prefix}_EVENTS.jsonl`, `{prefix}_evidence/`, and
`{prefix}_REPORT.md` ([templates/STATE.json](templates/STATE.json),
[templates/TODO.md](templates/TODO.md)). The coordinator is the sole writer of shared
state; agents report into task-owned evidence. Update state at every meaningful
transition and on a ten-minute cadence while active: poll EVERY active session.
Coordinator wakeups between user visits are sustained ONLY by one of the two
sanctioned mechanisms - the observer never wakes anyone:

- **Option A (recommended for unattended runs): bounded event watcher.** Spawn
  [templates/bounded_watcher.sh](templates/bounded_watcher.sh) as a background
  process with completion notification (`terminal(command="...", background=true,
  notify=true)`). The script polls every ~20s and EXITS on the first
  coordinator-actionable event - `NEW_COMMIT` (a watched worktree's
  `git rev-list --count` moved), `WORKER_EXIT` (a pinned agent terminal left the
  terminal list), `SILENCE_NUDGE` (a session JSONL quiet > 25m: it sends ONE
  bounded status nudge, then exits) - or when the slice budget expires (default
  900s) with `SLICE_TIMEOUT`. Hermes `notify=true` is notify-on-COMPLETION, so the
  exit - not its stdout - creates the coordinator turn with the exit summary. On
  wake, classify the event, act within the approved plan and attempt budget, then
  spawn a FRESH watcher with FRESHLY verified handles for the next slice.
  Auto-stop is the token-safety property: at `completed`, paused, or needs-user
  states the coordinator simply does NOT spawn another watcher - no daemon, no
  idle token drain, no manual cleanup. Guardrails: at most ONE nudge per slice;
  the watcher never kills, merges, switches models, or remediates beyond that
  nudge; one watcher instance per slice.
- **Option B: native session heartbeat.** `/loop 30m <instruction>
  --later --forever` - 30m is the working backup interval, 1m is reserved for
  smoke/acceptance runs only - with a bounded
  instruction in the execution session: sole-writer fresh poll per cycle,
  timestamped duty receipts, WATCH task membership updated at every
  dispatch/integration transition; installed through the DEFERRED idle-gated arm
  (chat-kind: `campaign_controller.sh <served> set --after-idle`, §7 - ARMED is
  not installed; autonomy only after receipt `installed` + durable
  re-verification) or the guarded terminal-controller path - never an immediate
  send into a busy session - and cleared only through that verified path, with
  controller identity and duty receipts persisted
  in state; the controller stops the loop at
  completed/paused/needs-user states so idle cycles never burn tokens
  (`/loop stop`; twice on a dual-row session - pausing the loop does NOT unlock
  legacy controls).

Full contract (both options, verification standards, forbidden patterns):
[references/coordinator-heartbeat.md](references/coordinator-heartbeat.md).
Liveness semantics are strict: transport or process activity (stream, bytes, PID,
mtime, JSONL growth) is not progress, a successful assistant response is not task
progress, and neither is completion - keep last observed, last successful assistant,
last completed tool (errors separate), and last semantic progress distinct; only
explicit structured checkpoints are semantic progress; unknown is reported as unknown,
never healthy. The bundled observer scripts are optional, observer-only helpers, never
authoritative and never mutating. USE the packaged observer or bounded manual status
checks as shipped: do not keep editing or rebuilding watchers during execution - if
monitoring is uncertain, report unknown and apply the declared attempt budget
(section 12), and spin watcher improvements off as a separate maintenance task.
Execution stays visible: dispatch agents as interactive OMP TUIs through
`orca terminal create --worktree path:<worktree> --command "omp …"` (macOS host CLI:
`orca`, not `orca-ide`) — NEVER as a bare Hermes-terminal process (`omp -p` spawns a
child no Orca runtime registers, so it is invisible in every client's sidebar BY
CONSTRUCTION, not by a bug). Spawn into the runtime the operator's clients actually
connect to: resolve `ORCA_USER_DATA_PATH` fresh from `pgrep -fl "Orca --serve"` /
orcad in the SAME command line (env does not carry into later calls), and prove
visibility with `orca terminal list` against THAT runtime plus confirmation the
operator's client (phone/desktop) is paired to the same world — a terminal created
in a second, differently-profiled runtime is invisible to the operator even though
every CLI call succeeds. Headless `-p` runs are allowed only for bounded pollers or
watchers with an explicit user approval, never for writer executors; if the user
approves a headless run, verify the session is discoverable/linkable and disclose it
to the user - a `terminal focus` result of `navigated:false` is not proof the user can
see anything. Bind terminal handles and session identities, and never leave a
duplicate writer behind when moving an agent between UIs. Semantics and CLI contract:
[references/progress-watchdog.md](references/progress-watchdog.md). Schema, crash
windows, resume and remediation: [references/state-and-recovery.md](references/state-and-recovery.md).
A session OUTSIDE the coordinator answering "what remains?" (operator status ask,
adoption check) inspects from disk read-only - never spawns or re-arms anything:
[references/status-inspection.md](references/status-inspection.md).

### 12. Remediation and non-convergence

Ladder: diagnose -> targeted nudge, verified by new progress -> approved fallback switch
where appropriate -> fresh session with durable handoff when needed. Never blind repeated
nudges or model toggles; a live long-running command within its deadline is not a stall,
and the observer (if used) never kills or remediates - it only reports. Non-convergence is
an evidence-based pause, not an attempt counter: pause a task (and its descendants; safe
unrelated branches continue) on a repeated identical failure fingerprint with no
measurable progress after materially different attempts, oscillating fixes/reverts, model
cycling without diagnosis, growing out-of-scope diff, contradictory requirements,
unavailable capability, or risk to user data - presenting evidence, attempts, hypothesis,
and options. An operator pause is never self-resumed.

Every execution attempt runs under the approved bounded-attempt policy (defaults in
`execution_policy`; record per-attempt start in `tasks[].attempt`):

- The attempt budget (`attempt_budget_seconds`, default 2100 = 35 min) starts at ACTUAL
  attempt launch and never resets on SSE/IO/log metadata churn, an empty verdict shell,
  repeated reads, or a watchdog or coordinator restart. Tool success alone is not a
  useful artifact.
- At `checkpoint_due_seconds` (default 1200 = 20 min), inspect progress evidence and
  issue at most ONE scoped steer if needed - never queue redundant nudges.
- At budget expiry, settle the attempt: either complete the deliverable and verify it,
  or stop/fence the writer, preserve partial work and logs, shorten the brief, and
  restart scoped. Settling on "complete the deliverable" with a live productive writer
  mid-edit means granting ONE bounded settle-window with a hard recorded deadline in
  state — never an open-ended reset of the budget clock. A budgeted stop is NOT a
  permanent feature FAIL and never an automatic acceptance.
- Longer builds/tests may run only under a PREDECLARED bounded phase deadline recorded
  before launch, backed by real completion/checkpoint evidence - no retroactive or
  open-ended sliding budgets.
- Waiting on human input means pause with no automatic retry.
- After two UNPRODUCTIVE executions of the same slice, never blindly retry the same
  route a third time: use the approved fallback for THIS task/attempt, else pause with
  concise evidence and options. A useful review FAIL with fixable findings is a
  productive outcome, not an unproductive provider attempt; the NO FIXED LIMIT rule for
  substantive test/fix/review cycles stands while evidence shows progress.
- Two distinct numerical regimes do not conflict: the observer's thresholds
  (`no_step_seconds` etc.) only trigger DIAGNOSIS, while the approved attempt budget is
  a hard procedural cap enforced by the coordinator/runtime through scoped control -
  never by the observer scripts, which have no enforcement flags.

Rules: [references/state-and-recovery.md](references/state-and-recovery.md#remediation-and-non-convergence).

### 13. End of campaign

Preconditions: every task TODO done, every required runtime scenario exercised, full
campaign acceptance/seams runtime test plus independent final review at the exact
campaign tip. If the original target moved, integrate the latest target into the campaign
through the same fix/test/review rules and re-run final verification. Verify expected
refs immediately before the coordinator-only final merge (default `--no-ff`, recorded in
approval), run a post-merge runtime smoke ON the target, archive receipts and evidence,
stop scoped test resources, then remove the campaign worktree. Push stays disabled unless
separately approved; merge is not user delivery. Archive any live-run evidence
from pruned temp locations, and if a campaign deliverable includes a service/daemon,
install its operator config at the permanent checkout (not the doomed worktree
paths) and prove it serves from logs before handing acceptance to the operator.
Endgame and cleanup contract:
[references/runtime-review-and-integration.md](references/runtime-review-and-integration.md#cleanup).

## Pitfalls
- Creating a DAG before mandatory repository discovery, actual cited web research, and an
  independent `CONVERGED` critique bound to the current INTENT/RESEARCH hashes; file
  existence or self-critique alone never opens the gate.
- Treating web snippets or model memory as research, inventing sources, or continuing after
  web-access failure without recording a blocker and pausing.
- Writing a custom parser/scheduler/UI component (NIH reimplementation) without first
  searching for and evaluating mature open-source libraries; reuse-first is the default and
  custom code needs evidence-backed justification in RESEARCH.
- Selecting a package from model memory, or adopting an archived/deprecated/yanked/
  superseded or license-incompatible library, without live registry + upstream repository
  verification.
- Parallel tasks independently mutating manifests/lockfiles or installing unapproved
  packages; dependency adoption is pinned in shared contracts and lockfile updates are
  serialized through one prerequisite/exclusive-owner task.
- Letting an architectural pattern silently override explicit user intent; revise the design
  or surface a real infeasibility/trade-off instead.
- A handoff/continuation document may exist ONLY as an untracked file inside an
  Orca worktree (never merged into the main checkout): repo-scoped searches of
  the main tree return nothing and a wrong "missing" conclusion follows. Locate
  continuation docs BY NAME across the machine (`mdfind -name <file>` on macOS,
  or list the Orca workspaces) before concluding a handoff is absent, record in
  the INTENT where the source documents actually live plus their tracked/untracked
  status, and treat their placement as an approval-gate decision (commit into Docs/
  vs leave untracked) - untracked source docs are invisible to task worktrees cut
  from a branch.
- Re-running analysis children over ground a PRE-EXISTING repo artifact already
  covers: before dispatching any phase-1 analysis/research child, grep the target
  directory for prior analysis artifacts (README, earlier reports, decisions files)
  and read them first - an operator-supplied preliminary pass may already contain
  the inventory, coverage table, and quality verdict, and a child told to "analyze
  the archive" will spend a full delegation re-deriving it. Dispatch children for
  the DELTA only (verification of claims, deeper per-metric detail) and hand them
  the existing findings as claims to verify against the data, not as open questions.
- Planning from a handoff package's role assignments as if current: handoff materials lag
  the operator's tooling, and a retired implementer or model named in old contracts gets
  silently planned in; at intent time verify every named agent role and model against the
  user's CURRENT instruction and mark superseded assignments as outdated in the INTENT.
- Declaring convergence after fixing only a critic's named example: every revision gets a
  fresh full five-lens critique, including Security and UX, and changed hashes invalidate
  every earlier verdict.
- Treating plan approval as execution start: the planning session never creates execution
  worktrees or coding/execution agents (the phase-3 read-only planning critic is the sole
  delegated-session exception); START belongs to a distinct fresh session bound to the manifest.
- Starting execution in the planning session because the user says "go" - refuse and
  hand over the START prompt; missing session identity never claims enforced clean
  context.
- Manifest drift: quietly re-hashing the manifest to match edited plan files instead of
  stopping - changed frozen files invalidate consent until re-approved.
- Hash the manifest LAST, after every final state write (approval record, lifecycle flip,
  decisions references): a state file edited after hashing leaves the frozen manifest
  stale before START, and the fresh session then stops on drift by design. Recompute the
  manifest once after the last write and verify with a re-hash roundtrip.
- A user decision that arrives mid-planning and RESOLVES a recorded gate goes into the
  decisions file and the canonical artifact it produced, not into already-converged
  frozen artifacts: record which gate is now satisfied (a gate recorded as "pending
  review" that was since passed is satisfied, not contradicted) so the manifest does not
  churn and the critic's verdicts stay bound to text they actually saw. Such a
  post-planning update also leaves `{prefix}_PLANNING_STATE.json` carrying the
  artifact's OLDER frozen hash - that is by design, not drift: the manifest (hashed
  last) carries the binding current hashes, and the START session reconciles against
  the manifest, never against the planning state's stale snapshot.
- Applying accepted design edits AFTER the CONVERGED verdict and then freezing the new
  hashes with a self-assessed "wording-level only" note - that is manifest drift with
  extra steps. Land every accepted revision as part of the verdict round, so the converged
  hashes cover exactly the text the critic saw; if an edit is truly unavoidable after
  convergence, get the critic's explicit confirmation of that exact diff or run a fresh
  full round before freezing (a focused diff-confirmation round on the changed sections
  is a sanctioned lighter form of that confirmation; state in its brief that unchanged
  sections are already converged and must not be re-litigated).
- Brief each critique round with the accepted dispositions AND where each fix lands
  (revised artifact now vs a later artifact such as PLAN) - a critic not told about
  sanctioned deferrals reports them as major holes, and the loop burns a round arguing
  about sequencing instead of substance.
- NEVER pre-write a pending critique round's verdict or artifact hashes into
  `{prefix}_CRITIQUE.md` before the critic returns (drafting "verdict:
  CONVERGED, 0 findings" with guessed hashes while the critic is still
  running): anticipated results are fabricated evidence - a later reader
  (or a fresh-session resume) treats them as a real verdict, and the round
  entry then carries hashes that were never computed from disk. Record the
  round entry as pending, dispatch, and fill verdict + freshly computed
  hashes (sha256 from the final on-disk artifacts) ONLY from the critic's
  actual returned output.
- Treat the user's mid-planning working-tree edits as pre-flight security risk: a
  campaign branch cut from HEAD inherits HEAD's ignore rules, so a secret file ignored
  only by an UNCOMMITTED .gitignore line (or a new untracked credentials file) is
  committable by a worktree agent. Before dispatch: commit the ignore rule as the first
  campaign commit, verify `git check-ignore <secret>` in EVERY worktree, forbid
  `git add -A` in executor briefs (explicit paths only), and keep credential stores on
  absolute paths outside the repo. When the OPERATOR names an in-repo path for a secret,
  do not accept it: copy the file to an outside-repo absolute path, hash-verify the copy,
  chmod 600, point the task at the new path, and disclose the relocation in state -
  gitignore protection does not satisfy a contract that says "outside the repo".
- When a task changes provider/env configuration, grep the touched modules for
  import-time `os.environ` capture before designing the loader - module-level constants
  freeze BEFORE any startup loader runs, so a direct-call smoke passes while the real
  entrypoint silently runs on empty config. Specify per-call env reads or
  load-before-import ordering in the task contract, name the pinning tests that mock
  module-level constants (they break loudly on the refactor), and require the config
  smoke to exercise the production entrypoint (`python -m pkg.main`, the same import
  chain the scheduler uses), never a direct function call that skips it.
- When a task swaps the MODEL/provider behind a consumer that PARSES the model's output
  format, budget for parser-tolerance discovery: a new model drifts label language
  (translates the labels), formatting (markdown-bold markup around labels), and
  spelling (typos), and the frozen "prompts unchanged" non-goal hides all of it until
  the acceptance live sweep measures a degraded rate. At planning time, either put
  parser-tolerance acceptance criteria in the task file (tolerant label matching with
  value validation unchanged, invalid verdicts still uncached) or explicitly budget an
  operator-approved mini-round; then run the acceptance sweep at volume (a full live
  pipeline pass, not one canned call) and read the degraded count before declaring the
  deadline met - a single successful canned call proves nothing about parse rate.
- Never conclude 'file X is untouched by the diff' from a TRUNCATED listing
  (`git diff --stat | head -N` silently drops files below the cut): emit full
  `--name-only` before building any diagnosis or fix-request on an untouched claim -
  an 'untouched' assertion repeated into a fix-request brief sends the executor hunting
  everywhere but the changed file, and the coordinator's own root-cause analysis inherits
  the error.
- Reading transport activity (stream, bytes, PID, mtime, JSONL growth) or a successful
  assistant response as task progress or completion; attributing provider-global errors
  to a specific session without correlation.
- Treating the optional observer as a scheduler, killer, or authoritative health
  source; it only reports, and stale/unknown observations stay unknown.
- Substituting a fake wakeup for a sanctioned mechanism: `notify:true` on a
  persistent process is notify-on-COMPLETION (stdout is not a wakeup - only a
  BOUNDED watcher that exits on an event or slice timeout turns completion
  notification into a wakeup), one observer poll or a written config schedules
  nothing, and `notify:[watch_patterns]` is permanently
  disabled after 8 matches - none of these is a scheduler
  ([coordinator-heartbeat.md](references/coordinator-heartbeat.md)).
- Claiming autonomous monitoring from an armed heartbeat status line or fire count
  without two verified no-nudge cycles with duty receipts and stop-control proof,
  or from merely spawning a watcher without proving at least one full
  event exit -> completion notification -> coordinator-turn chain; overwriting a
  session heartbeat that belongs to another task instead of escalating;
  forgetting that a dead session-owner process - or a dead watcher-hosting
  terminal - means monitoring is down, with no
  reboot/process-death recovery promised.
- Leaving a wakeup mechanism armed at a completed, paused, or needs-user campaign -
  idle heartbeat cycles burn tokens, and a re-spawned watcher at a terminal state
  burns a slice for nothing: auto-stop means spawning nothing new; and resuming
  with stale instructions instead of re-validating state.
- Mid-campaign, re-configure the watcher for FINISHED writers: once a task has
  delivered its ready handoff (executor idle awaiting review/merge) but the campaign
  keeps running, silence monitoring of that session's JSONL fires a false
  SILENCE_NUDGE every slice and wakes a done writer for no reason. Re-arm with `-`
  in that item's jsonl field while KEEPING the terminal-handle pin (WORKER_EXIT)
  and the commit watch — this is configuration adaptation of the shipped script,
  not an observer edit.
- Delivering START as a pointer: at the approval/HANDOFF handoff, paste the exact
  START prompt VERBATIM into chat (copy-paste-ready code block) - never "see the
  HANDOFF file". The file must carry it too, as an explicit imperative command
  block ("START campaign <name>. ... then begin execution."), so a fresh session
  can distinguish a genuine START from merely pasted handoff contents; an operator
  who has to assemble the command himself costs a round trip and risks the fresh
  session treating the handoff dump as informative, not as START.
- Pretending to type: printing `/loop ...` in a coordinator reply, or running
  heartbeat strings as shell commands, is not control - the slash is installed,
  paused, and stopped only by an identity-verified terminal controller
  (`orca-ide terminal list/send` to the exact owner terminal plus read-back of the
  native response; no SQL/state edits; ambiguous identity means no send); with no
  controller the campaign is not autonomous - request operator assist.
- Treating the 60-second floor as an exact cadence or `fire_count` as ground truth:
  busy sessions coalesce ticks, turns lag, and durable counters may diverge from
  session messages - proof is actual session messages and output receipts.
- Editing or rebuilding the observer scripts mid-campaign instead of using them as
  shipped; monitoring uncertainty is reported as unknown and governed by the declared
  attempt budget, and watcher work becomes a separate maintenance task.
- Multi-target `WATCHER_WATCHED` items are SPACE-separated; a comma inside the shell-quoted env value becomes part of item 1 and fails fast with `ERROR malformed WATCHER_WATCHED item` — the format lives in the shipped script's config header, read it before arming. The wt field must be a GIT worktree (the script runs `rev-list --count` on it): pointing it at a bare file or non-repo directory errors the same way — to watch a non-repo file (a case journal), symlink a repo into the wt slot, pass `-` for jsonl, and check the file manually at each SLICE_TIMEOUT wake.
- `orca worktree create --parent-worktree <sel>` sets GROUPING only, not the base: a child defaults to the repo root branch (main) unless `--base-branch <campaign-branch>` is passed — verify the child tip equals the campaign tip before dispatch; recreating a removed worktree name auto-suffixes `-2` (record the returned name/branch verbatim).
- A `repo_not_found` error from `orca worktree create --repo path:<repo>` means the repo
  is not REGISTERED in Orca, not a bad selector: a greenfield repo created during planning
  is unknown to the runtime until registered — run `orca repo add --path <abs-path> --kind
  git` first (the `--path` flag is mandatory; passing the path positionally fails with
  "Unknown command"), confirm it in `orca repo list`, then create the campaign worktree.
- On a SOLO-campaign macOS host run the shipped watcher WITHOUT `WATCHER_LOCK`: the
  lock is a portable mkdir lock (a SIGKILLed or reboot-killed watcher leaves a stale
  lock dir that must be removed BY HAND before the next spawn) and silence detection
  carries a `stat -f %m` fallback so it works on macOS. On a host running PARALLEL
  campaigns (operator's standing rule), the lock becomes REQUIRED: set
  `WATCHER_LOCK=/private/tmp/<prefix>-watcher.lock` on EVERY arm so the mkdir lock -
  not a process scan - prevents double-arming; scan/pkill by the watcher script's
  name is FORBIDDEN (other campaigns run the same shipped script, so a name-match
  finds THEIR instances whose purpose you cannot know), kill only exact PIDs from
  your own arm-calls, and treat your own TERMINATED/SLICE_TIMEOUT as a re-arm by
  these rules. When ANOTHER campaign coordinator is live on the same host, agree a
  WRITTEN mutual-neutrality pact BEFORE arming anything and record it in BOTH
  campaigns' state (a fresh session inherits it): distinct WATCHER_LOCK paths per
  campaign prefix, distinct worktree/terminal name prefixes, kill only own arm-PIDs
  never by script name, never touch or delete the other's lock dir even when it
  looks stale, treat foreign watcher notifications as foreign slices to ignore, and
  escalate resource collisions through the operator. Relay the pact text through
  the operator for the other coordinator to confirm symmetrically. If environment
  policy disables silence detection (pass `-` in the watched item's jsonl field),
  compensate by shortening the slice budget so SLICE_TIMEOUT check-ins cover what
  SILENCE_NUDGE would have caught; adapt configuration, never edit the shipped
  script.
- When a campaign hits a state that REQUIRES operator action (needs_operator
  outcomes, blocking gates, destructive choices, missing capability), ping the
  operator's Telegram channel IMMEDIATELY — one message, format
  «❗ <project>: <what is needed in one line>» — via the @alma_ai_development_bot
  mechanics (token `~/.config/alma/secrets/alma_ai_development_bot.token`,
  chat_id 55593992, delivery proven by the sendMessage response `ok:true`;
  mechanics: the alma-dev-monitor-bot skill). An away operator is woken by the
  Telegram emoji, not by a coordinator quietly self-parking at a gate; silent
  self-parking is correct only AFTER the ping.
- Classify a completion notification BEFORE acting on it: a replaced or killed
  watcher instance still delivers its exit notification later (exit 0/2/3), and a
  host-app reboot kills the watcher via a transport-down ERROR while the pinned
  worker terminal survives with the same handle and incarnation. Your own INTENTIONAL
  cleanup generates the same exits from superseded slices: closing a merged task's
  terminal fires WORKER_EXIT (rc=3) from the slice that pinned it, and removing a
  task worktree fires ERROR (rc=2, `terminal list failed` / `git unreadable`) from
  the slice watching it - both are expected consequences of your own actions, not
  incidents; verify the CURRENT slice's pid is alive and skip the stale notification.
  Read the active watcher's event file and re-verify the terminal handle AND incarnation in a fresh
  `terminal list` before re-arming or re-dispatching - treating a stale notification
  as an event, or re-dispatching a worker that survived a reboot, creates duplicate
  writers.
- macOS BSD `stat -f %m` does NOT follow symlinks (GNU stat does): pointing a watcher's
  session-jsonl field at a symlink (created to dodge the no-spaces rule for a worktree
  path) makes silence detection read the CONSTANT symlink mtime - every slice fires a
  false SILENCE_NUDGE at a perfectly active agent. Pass `-` for
  jsonl fields watched through symlinks and compensate with SLICE_TIMEOUT check-ins
  plus manual JSONL checks at wakes; configure around it, never edit the shipped script.
- Letting an attempt run unbounded: transport churn, empty verdict shells, repeated
  reads, or watcher/coordinator restarts never reset the attempt budget clock.
- Re-arm the watcher as the FIRST action of every wake, before analysis or reporting: the watcher exits on the first event or slice timeout, so a wake spent only on composing a report ends with NO watcher running and the writer unmonitored until the next external wake (a missed re-arm after an evening wake left a finished writer unmonitored overnight). Even on an SLICE_TIMEOUT with nothing to do, spawn the fresh watcher, then report.
- Verify the arm LANDED before recording it as armed in state: the fresh watcher's .err file must exist on disk and carry the `watcher started` + baseline line (check the FILES, not your intention — a coordinator once wrote `slice 28 armed` into state while the terminal(background=true) arm call was never issued, leaving monitoring silently down for hours; the missing files are the only detector of that gap). A gateway/TUI restart can also kill or lose a pending background dispatch and its completion notification — missing out/err files distinguish 'never started' from 'started and died', and either way the arm must be re-issued before autonomy is claimed.
- Before declaring a writer WEDGED to the operator, verify substance across the full commit chain and evidence files, never from HEAD alone: `git log --all --oneline` (fix and report commits may predate the tip you read), EXECUTOR_REPORT existence and section content, suite receipts. HEAD carrying only a brief-file commit while the work landed in EARLIER commits reads as 'stuck at the brief' and produces a false wedge declaration — misdiagnosis admitted to the operator costs more trust than the silence did.
- Treating a budgeted stop as a permanent feature FAIL, or extending a long job
  retroactively instead of predeclaring a bounded phase deadline.
- Reviewing a CHECKPOINT deliverable (a budgeted stop under a settle-window that
  produced a coherent checkpoint + explicit NOT-DONE list) as if it were a full
  delivery: frame the brief so the executor's DECLARED NOT-DONE items route to the
  fix round as scope gaps, never verdict findings, and instead task the reviewer
  with verifying the NOT-DONE list's honesty (nothing else materially missing,
  declared-PASS criteria genuinely hold). A review that files declared gaps as
  MAJOR findings burns a round arguing about sequencing the coordinator already
  settled, while an unstated gap hidden by a vague report is the real failure.
- Blindly retrying the same route after two unproductive attempts on the same slice,
  or confusing substantive review FAIL/fix cycles (no fixed limit while progress is
  evidenced) with unproductive provider attempts.
- A headless reviewer that runs its verification steps (scratch dirs updated, E2E logs
  written) and then goes SILENT for 10+ minutes - no child processes, buffered stdout
  empty, no deliverable - is WEDGED on a long LLM composition call, not composing:
  long agentic sessions through the same provider/proxy can wedge reproducibly while a
  tiny `-z` probe ("reply with one word") answers in seconds. Diagnose by that probe:
  probe healthy + N identical mid-session wedges = the LONG-session route is the
  unreliable leg, not the backend - after the second identical wedge, switch the
  reviewer to the APPROVED fallback model instead of a third same-route attempt, record
  the substitution in state (models.reviewer.resolved), and probe the original route
  again before returning to it on later reviews. Kill wedged reviewers by exact PID
  only (they are your own dispatched processes), and give each retry FRESH basetemp/
  data-dir paths so failed attempts never contaminate the verdict runs.
- Dispatching agents as hidden background runs the user cannot see; `terminal focus`
  with `navigated:false` is not proof of visibility, and moving an agent between UIs
  without rebinding handles/session risks duplicate writers.
- Issuing the SAME dispatch twice through different tool calls (e.g. a background
  dispatch whose result you did not see, then a direct re-issue "to be sure") creates
  TWO live writers, not a retry: a background command's create executes even when you
  cannot read its output. Issue a dispatch exactly once; immediately after ANY dispatch,
  list the worktree's terminals and close every handle but one before sending anything.
- A green unit suite is not a working feature; mock-only or unexecuted real integration is
  never "verified". A passing rerun does not make a failing acceptance run "flaky".
- An executor that 'fixes' a red test by WEAKENING the assertion (race-tolerant forms:
  `len(hanging) == len(pauses)`, 'under load both orders are valid' comments) instead of
  diagnosing the root cause fails the round: a failure that reproduces IDENTICALLY on
  every local run is not a race. Require an instrumented reproduction (dump the shared
  state at the resolution point) before accepting any semantic change, keep the strict
  assert, and after three failed attempts on the same defect the coordinator performs the
  root-cause diagnosis ITSELF and applies the fix directly when it is mechanical (single
  correct answer, no choice between reviewed contracts) - documented in the
  EXECUTOR_REPORT and flagged in the review brief for extra-hard scrutiny of the
  coordinator-authored change.
- Executor-authored idempotency tests cover RERUN-OF-COMPLETED-CASE only - the
  event-sourcing/state-marker bugs live in RESUME-AFTER-FAILURE of a partial pipeline
  (a mid-pipeline loud refusal leaves a marker pointing at a completed predecessor, so
  resume either re-executes a completed step - duplicate llm calls in the journal - or
  silently no-ops on an open case). The coordinator's independent E2E must include the
  interruption path: run to a forced failure, supply the missing input, resume, and
  count journal events for duplicates; require the same scenario as a permanent repo
  test in the fix round. An invariant proven on ONE driver does not transfer to
  another: when CLI and bot/UI both drive the same pipeline, run the interruption
  test per driver — the bot path can rebuild state differently and re-pay completed
  steps (duplicate step_completed in the journal, hundreds of k tokens per restart)
  while the CLI path stays green. Duplicate completions on the SAME driver can also
  come from UNSERIALIZED CONCURRENT STARTS (a second /start-recovery launching a
  racing run that rewrites the first run's checkpoints) — serialize starts per case
  (in-process lock + cross-process flock sidecar, second start gets an explicit
  busy error) and prove the class with a two-resume-cycle test asserting zero
  duplicate completions.
- A fix round on code that DISPATCHES across multiple engine/step tables must be
  proven against the PRODUCTION engine's real table/order: start/progress inference
  built against a mocked or LEGACY fallback table passes its own tests while the
  live path announces a PHANTOM step from the old table and fires start+completion
  back-to-back on real steps — the long first call the round meant to expose stays
  silent, just mislabeled. Require the round's permanent test to drive the real
  dispatch sequence (import the production step order, mock only the external
  calls) and have the reviewer verify the mechanism against the engine's actual
  sequence; a mock-masked FAIL is caught by review, not by the suite.
- When a frozen REFERENCE implementation or pilot exists (known-good run
  artifacts), acceptance includes a BASELINE DIFF: run the same frozen input
  through the pipeline and diff outcomes (verdicts, recommendation counts,
  structure) against the reference — a regression on identical inputs is a
  finding even with a green suite, and quality deltas (fewer recommendations,
  language mix, contradicting statements between sections) only surface against
  a baseline, never against unit tests.
- Before judging an executor's pipeline broken from your own bare invocation, read its
  report's command section (and the fixture README): pipelines with fixture-bootstrap
  steps (a bootstrap script that seeds the case, a REQUIRED context pin, a named
  context without which a late stage refuses) fail a bare run with a plausible loud
  error - "case not found under <data-dir>", "stage X requires <context>" - that is
  operator error, not a defect; the constructive refusal is the feature working as
  contracted. Replay the executor's exact command sequence (bootstrap/create/pin, then
  run), and only a failure of THAT sequence counts as a finding.
- Sanitize the coordinator's own environment before running ANY project suite or CLI probe:
  the agent runtime exports PYTHONPATH/PYTHONHOME pointing at its OWN interpreter's
  site-packages, and every subprocess inherits it - the project's venv then imports
  dependencies from the wrong interpreter (broken jsonschema, "No module named pytest")
  and a healthy codebase reads as broken. Run validations as `env -u PYTHONPATH -u
  PYTHONHOME -u VIRTUAL_ENV <suite command>` (or `PYTHONPATH=`) and BAKE the sanitized
  command verbatim into reviewer briefs - a red suite caused by your own env is not a
  code finding; rerun sanitized before classifying anything.
- A commit arriving is not "feature done": wait for the executor's explicit ready handoff,
  final runtime evidence, a clean frozen candidate, and an explicit complete independent
  verdict - shell rc=0 or a terminated review process is not PASS. A `READY-HANDOFF`
  string found by grepping the session transcript is NOT a handoff: the string also
  appears in echoed briefs and intermediate summaries, and the executor keeps working
  after it (final suite run, stub report) - gate on SUBSTANCE ONLY: report sections
  present in the FILE (grep headers + mtime), worktree status flipped to in-review,
  clean tree, tip matching the report. Mirror check for the executor's handoff LINE:
  verify substance (report section headers by grep + mtime,
  worktree in-review status, clean tree) before accepting; if the substance is complete
  but the literal `READY-HANDOFF` line is missing, record it as a process note and accept
  - burning a round trip to have the line re-typed helps nobody, while accepting a
  handoff whose SUBSTANCE (report sections, clean tree) is absent is the failure the
  line exists to prevent. The same acceptance rule covers a missed handshake STEP: the
  report carries the handoff but the worktree status stays in-progress while the session
  goes quiet — verify substance (tip matches the report, clean tree, report sections
  present), record the process note, and NAME it in the review brief so the reviewer
  does not file the un-flipped status as a code finding. If the executor dropped
  EXECUTOR_REPORT in the worktree root instead of the evidence path, copy it to
  `{prefix}_evidence/<task>/` yourself at acceptance (a mechanical archival, not a
  source edit) and verify the archived copy carries the handoff section. When the
  executor also COMMITTED those coordinator files on its branch, exclude them from
  the squash: after `merge --squash` list `git diff --cached --name-only`, `git
  rm --cached` every BRIEF.md/EXECUTOR_REPORT.md and delete the working copies
  before committing — they otherwise enter the target tree as tracked junk; the
  evidence copy is the only deliverable. `git rm --cached` with several pathspecs is
  all-or-nothing: if one path does not match, NONE are unstaged and the stray silently
  enters the target commit — re-list the staged files after the rm, and if a stray still
  landed (the commit is already made), drop it with a follow-up chore commit and record
  the archive path in the message.
- Every review brief must order the reviewer to FIRST verify the branch tip (`git rev-parse
  HEAD`) against the READY-HANDOFF sha before reading anything else: executors commit after
  declaring a handoff (verified in practice - a 4th undeclared commit appeared beyond the
  declared tip), and the reviewer must then review the ACTUAL full range and file the drift
  itself as a process finding, with the coordinator deciding include-or-rollback (an
  in-allowlist, tested, fully-reviewed extra commit can be accepted into merge scope with
  the decision recorded; the disclosure violation is still filed against executor
  discipline).
- Reviewing with the author's reassuring summary or a "already PASS, confirm" framing
  biases the reviewer; commission with the raw packet instead.
- Delivered GENERATED artifacts (dossiers, coverage reports, exports) are CLAIMS, not
  evidence: when the deliverable includes files produced by the pipeline, the review brief
  must have the reviewer re-derive them offline from durable state with the CURRENT code
  and diff against the shipped ones - an artifact generated by pre-fix code ships stale
  numbers that contradict the very code being reviewed, and the executor's report then
  "explains" the stale numbers with a narrative the event journal refutes (verify factual
  claims about live runs against journals/usage artifacts, never against report prose).
  Sibling store hazard: a keyed dedup in a shared evidence store (one file per URL/key)
  silently OVERWRITES the per-consumer note when two consumers hit the same key, so
  reconstruction from the store disagrees with the journal - have the reviewer exercise
  two-writers-one-key on any dedup store and require it as a permanent regression test
  - When a brief sets a QUANTITATIVE quality criterion (a prose ratio,
    a recommendation count, a coverage number), presence-of-section tests pass while the
    number stays unmet: require the fix round to add a test that MEASURES the number and
    re-measure the regenerated acceptance artifact before the handoff - a criterion
    verified only by existence comes back as a finding on an already-'done' round.
    Any LIMIT on the deliverable must be measured over the WHOLE artifact the operator
    opens, and the review packet must carry the coordinator's INDEPENDENT measurement of
    that whole artifact - a ceiling scoped to a section or an 'excluded appendix' is a
    loophole executors reproduce unprompted (twice in one campaign: the overflow wall
    moved into the non-counted zone, the doc grew while the gate passed, and test asserts
    were reworded to codify the inverted semantics). Review changed assertions for
    SEMANTIC rewording, not just value changes, and grade by total pages/words of the
    delivered file, never by an in-code counter's scope.
- Ban VACUOUS assertion forms BY NAME in every executor brief (`assert x in s or True`, `assert cond or flag`, any assert carrying an `or <truthy>` escape): they read as tests, pass every suite, and can never fail. Reviewers must grep the delta for `or True` and treat a vacuous assert as an assertion-weakening finding even when newly written; likewise treat the executor report's per-file test-count decomposition as a CLAIM — verify it against the actual suite decomposition (collect counts), not by quoting it back.
- Fixing one occurrence of a defect class (for example the claim path) and missing its
  siblings (release, rebind): re-review covers the corrected finding, sibling paths of
  the same class, and introduced regressions.
- Pasting a brief into the worktree startup shell or any fallback shell; JSON send
  success does not prove execution started.
- Answering an agent's modal `ask` overlay by PASTING text: the overlay captures key
  events only, so `--text` is rejected (`agent_prompt_blocked`) or lands in the composer
  behind the modal and is never delivered - the reliable freeze signal is a session JSONL
  stuck at the `ask` toolCall with no tool result. Unblock with an ESC byte
  (`terminal send --text $'\x1b'` without `--enter`), then deliver the coordinator
  decision as a regular message; record a decision that overrides a frozen constraint
  in state BEFORE delivering it (full mechanics:
  [references/hermes-orca-omp.md](references/hermes-orca-omp.md#monitoring-and-liveness)).
- Stale `in-review` status triggering early review after a fix dispatch - reset to
  in-progress on every remediation round.
- A fresh worktree inherits the base branch's tracked brief file - overwrite and verify
  the title before dispatch. Create the Orca worktree FIRST, then write coordinator
  files (BRIEF.md etc.) into it: a BRIEF.md pre-written at the worktree path leaves a
  premature non-git directory that `orca worktree create` will not populate (verified
  twice in one campaign - the directory had to be deleted and the create re-run). The
  same rule bites at cleanup in reverse: `worktree rm` refuses on ANY untracked file,
  so delete coordinator-authored files AND executor-generated untracked infra
  (`.serena/`, `uv.lock`, scratch) together with the brief before the rm - removing
  only the brief still fails the rm on the infra remnants. A DELETED tracked file
  blocks the rm too: if you removed a tracked stray the executor committed (e.g.
  an EXECUTOR_REPORT.md sitting in the worktree root), the rm fails with
  runtime_error — `git checkout -- <file>` to restore it, then remove the worktree.
- Cutting a worktree from a raw SHA/HEAD instead of a branch base: the campaign root
  takes the NAMED target branch and tasks take the recorded campaign branch, or the
  worktree detaches from the campaign grouping in Orca and can sit on a stale tip.
- Squash-merged branches look "unmerged" to git: never force-delete on status text; prove
  the recorded receipt instead.
- A squash merge that CONFLICTS with already-integrated tasks cannot be aborted with
  `git merge --abort` (a squash has no MERGE_HEAD - reset with `git reset --hard HEAD`,
  which keeps the squash commits already landed on the campaign branch): never
  hand-resolve the conflicted content yourself. Route it to the task's owning executor -
  it merges the campaign tip into ITS OWN branch, resolves so BOTH sides' reviewed
  contracts survive, proves the full suite green, commits - then you re-squash and smoke.
  The coordinator editing conflicted files is substantive code work and silently picks a
  winner between two independently reviewed contracts. Preempt the common trigger: a
  task branch that accumulates a NEW reviewed round while an EARLIER round of the same
  branch already squash-landed on the campaign branch will conflict on re-squash (both
  histories contain round 1, touching the same lines) - squash each round as it passes
  review before starting the next round, or land only the new round's commits instead of
  re-squashing the whole branch.
- Crash between squash and state checkpoint: compare campaign log/tree against receipts
  before any re-merge; ancestor checks do not work for squash.
- A CLEAN auto-merge is not a correct merge: two task branches independently adding the
  same manifest key (e.g. a `[project.optional-dependencies]` section in pyproject.toml)
  squash-merge with zero conflicts yet produce INVALID content (duplicate TOML key - the
  integrated suite then fails to parse at all). The post-merge smoke is the detector;
  when the resolution is a MECHANICAL union with a single correct answer and no semantic
  choice between reviewed contracts, the coordinator may apply it directly as disclosed
  conflict handling (commit message + state/events entry) - anything that picks a winner
  between two reviewed variants still routes back to an executor.
- Keeping state in chat memory or a temp directory; assuming main/master; running two
  coordinators; treating a status file as a scheduler that survives reboot.
- Archiving a reviewer's deliverable later "when convenient": write it to
  `{prefix}_evidence/` the moment the delegation batch completes, before waiting on
  siblings or user input - a coordinator death (reboot, crash) otherwise loses finished
  reviews that exist only in the session transcript.
- Resuming an interrupted campaign from disk alone: read the previous coordinator
  session by its id (session_search) and diff what the transcript shows was DELIVERED
  against the files actually on disk - the true interruption point is where delivered
  artifacts diverge from disk; redoing delivered work wastes a reviewer run, trusting
  disk alone silently drops finished output.
- Releasing dependents on an executor done message instead of post-merge smoke.
- On a Linux host, bare `orca` on the host is the wrong program - the host CLI is
  `orca-ide`; on macOS the host CLI is the app bundle's `orca` binary - resolve the
  executable per platform before scripting any dispatch command.
- Give a delegated review task an `output_schema` rooted at `{"type": "object"}` (all
  findings inside a property) - a non-object root (array/string) makes the delegation
  backend refuse that ONE task with a misleading "backend does not take 'type'" error
  while siblings still run: fix the schema and resend only the refused task, never the
  whole batch.
- Keep a carryover-findings ledger in STATE for cross-task defects that executors or
  reviewers surface as out-of-scope findings mid-execution (a contract change exposing a
  sibling class the task's allowlist cannot touch): route each entry to its owning task,
  the final hygiene task, or the user report AT DISPATCH TIME - findings left only inside
  evidence files resurface as surprise scope creep in the next task's review, and
  silently expanding a later task's allowlist is scope creep by another name. A PASS
  verdict can still carry a routable MAJOR ("real defect, not a breach of THIS task's
  AC") - the gate is not the verdict but downstream dependency: if a dependent task
  builds on the defective surface (or the defect blocks the campaign's own daily loop),
  fix NOW in the same owning executor while its session and context are alive; only
  carry it forward (marked MANDATORY in the receiving brief) when the owner is a later
  task's own file. Read the reviewer's remediation sketch before choosing - a fix with
  a single correct shape is cheap now and expensive after two more tasks merge on top. Execute the
  hygiene round as ONE executor on a fresh worktree cut from the campaign tip: the brief
  carries every routed CARRY-ID verbatim, marks the blocking ones MANDATORY, and requires a
  per-ID disposition (FIXED how / WON'T-FIX why / ALREADY-FIXED where) plus the full suite
  green - a hygiene round without per-ID receipts lets silent skips masquerade as closure,
  and the final review then has nothing to check against; items routed to the final review
  packet (decisions, interface limitations) are NOT executor work and must be excluded from
  the brief to keep the diff reviewable. Keep STATE bookkeeping current AT MERGE TIME
  (per-task merge_receipt, review.verdict matching the archived REVIEW file): the final
  review audits state-vs-evidence coherence, and stale or null bookkeeping fields come
  back as findings.
- When a task file grants a one-shot live scenario (a single live fetch/probe), say so in
  the review packet: the reviewer cannot re-run the live scenario under its read-only
  no-live-calls mandate, so the executor's live claim is accepted as a DISCLOSURE and
  verified via offline tests covering the same code path - omitting this makes reviewers
  either flag an unverifiable claim as a finding or quietly skip the scenario. A stated
  live budget ("one call per scenario") is a CLAIM, not enforcement: require the review
  packet to carry an ARTIFACT-BASED count of real live calls (case journals, temp
  data-dirs, saved stdout logs - each live run leaves one), and treat an understated
  disclosure as a process finding. Task file says "no live calls"? Watch the same leak:
  bounded `llm_call` probes during development are runs too. From the task onward,
  briefs declare live-call budgets as HARD caps with the accounting rule, never as vibes.
  A cap only binds if the brief says WHAT TO DO at it: instruct the executor that reaching
  the cap minus margin means STOP, journal the state, and request a coordinator extension
  - a cap that names a number but no action gets self-extended mid-scenario, because
  "converge the deliverable" always feels closer than "spend one round trip asking".
  When an executor exceeds a cap anyway with complete disclosure (as opposed to hiding
  it): recount the calls YOURSELF from artifacts/journal, record the accept/reject
  decision in state (user_decisions) with the verified count, file the cap breach as a
  process finding against executor discipline, and surface the overage to the operator
  in the next status report - silently absorbing an overage teaches every later task
  that caps are soft.
  A task whose live scenarios require OPERATOR PARTICIPATION (scenarios run from the
  user's own chat/account) is the stronger variant: neither executor nor reviewer can
  ever run them — brief the executor to ship an OPERATOR-ACCEPTANCE section (numbered
  steps, exact commands/buttons, matching the shipped code) as part of EXECUTOR_REPORT,
  and instruct the reviewer to verify offline instead: the same code paths covered by
  automated tests (stubs stand in for the transport) plus an instructions-vs-code
  consistency check; the operator runs the scenarios post-merge and the results land in the
  final review packet. Write operator-facing instruction steps with UI labels and menu
  paths in the operator's device/app language, not translated (this operator keeps device
  interfaces in English while surrounding prose is Russian); when the operator must enter
  a secret into a device/app, save it to a chmod-600 file outside the repo and hand over
  the path plus a copy command (`pbcopy < file`), never the value in chat.
- Fix rounds are selective by design: the steer names ONLY the findings routed to this
  round and explicitly lists which findings are delegated elsewhere (hygiene, a later
  task, the user report) - an unscoped "fix the review findings" steer makes the executor
  expand into findings outside its allowlist and invalidates the round's diff boundary.
- Frozen task files WILL contradict themselves at execution time (a shared contract
  requires a file the allowlist excludes, a scenario names a command/symbol the allowlist
  cannot touch, an acceptance criterion needs a CLI surface the allowlist excludes):
  resolve with the MINIMAL disclosed deviation when no behavioral choice exists - STOP
  and ask the user only when the options produce different user-facing behavior. When
  the contradiction is VISIBLE while you write the dispatch brief (grep the scenarios
  against the allowlist BEFORE dispatch), pre-approve it IN the brief as an explicitly
  headed "PRE-APPROVED MINIMAL DEVIATION" (scope the exact touch, demand a Deviations
  section in the report) and record it in state BEFORE launch - the executor bakes the
  disclosure in from commit one, no false scope finding surfaces, and no extra round
  trip. Discover it only after dispatch: deliver it as ONE scoped steer mid-flight and
  require the report disclosure; if the work already landed, approve post-hoc, record
  the extension in state, and list it in the review brief. An unasked behavioral choice
  is a silent contract override, and an undisclosed minimal deviation of either
  flavor poisons the review verdict with a false scope finding. When the contradiction
  is a task file's ACCEPTANCE WORDING against the PLAN's settled shared contracts rather
  than against its own allowlist, resolve toward the PLAN (the converged artifact the
  operator approved) and record the interpretation as a decision with its risk rationale
  in state; if the narrower literal reading would change user-facing behavior, that
  decision belongs to the operator, not to coordinator defaults.
- Post-campaign operator switches (mode: live, feature flags, credential rotation)
  often hit GUARD TESTS pinning the tracked config default: committing the switched
  state turns the suite permanently red and hides real regressions, and the
  coordinator committing it directly also breaks the never-write-source rule. Check
  the test tree for a guard pinning the default BEFORE flipping anything; the durable
  pattern is an executor round that adds an env override (env beats tracked config,
  consistent with the existing secrets-loader convention), the tracked file stays at
  its safe default, and the operator switch becomes one line in the gitignored env
  file the cron wrapper already exports - revert by deleting the line.
- Run post-merge smoke on the campaign tree with a CWD-pollution check (delete
  repo-relative data artifacts, run the FULL suite, verify nothing reappeared): one
  task's tests writing default relative paths pass in isolation and break ANOTHER
  task's guard tests only on the integrated tree. Find the polluter by running test
  files one-by-one - a polluter can hide behind alphabetical test ordering (the guard
  skips before the polluter runs, so a green suite does not prove hermeticity); fix
  isolation in the owning task, and when squashing the whole branch would conflict
  (the branch carries tangled merge history), cherry-pick the single fix commit
  (`git diff <fix>~1 <fix> | git apply --3way`) instead of re-squashing everything.
  Run the smoke against a FRESH synced environment (`uv sync --extra dev` into a clean
  resolve), never the executor's warm `.venv` - a warm venv carries dependencies the
  task added WITHOUT declaring them in pyproject, so the integrated tree imports fine
  there and CollectionErrors on every fresh checkout; the smoke exists to catch exactly
  that class (verified: undeclared python-docx caught only by the fresh sync).

- When a component parses output PRODUCED by another component (especially unversioned
  text formats like CLI listings), validate against fixtures GENERATED from the
  producer's own source (execute its print/formatting functions), never against
  implementer-hand-written "real" samples: fictional fixtures bake in a wrong format,
  so each repair closes the reviewer's named shapes while real-format variants keep
  escaping and the loop reads as progress without ever closing. If the format is
  unversioned text you do not control, prefer CONSTRUCTIVE REFUSAL (report honest
  `unknown` + document the manual verification command) over parsing — refusal by
  construction cannot escape, and a surfaced "can't assess this source" is correct
  behavior, not a defect.
- Pre-declare the non-convergence trigger INSIDE a repair brief for a recurring
  same-class finding ("an N-th escape of this class = task pause with evidence and
  options") and instruct the reviewer to state a fresh escape plainly for that
  decision: a reviewer who knows the loop contract hands back pause evidence instead
  of inviting repair round N+1, and the coordinator's pause is pre-authorized rather
  than argued after the fact.
- Bind every repair brief to the CLASS INVARIANT to satisfy ("no X on any non-conforming
  input", "output never lands inside ANY consumed input tree"), not the reviewer's probe
  instances, and require those probes as permanent repo tests: fixing probed instances
  while the invariant stays open produces green suites through every subsequent escape.
  When the round is driven by ONE concrete incident, require the fix as a generalizing
  mechanism plus a test on a SECOND hypothetical instance (different subject/locale/
  language): the incident's specific strings are expected OUTPUTS for that instance,
  never hardcoded inputs — a fix phrased in the incident's own strings is overfitting
  that surfaces on the next subject.
- Launch OMP writers with `--no-extensions`: auto-discovered extensions
  (agent-status/titlebar/prefill) can deadlock the boot forever at "Connecting to MCP
  servers" even when every MCP server is individually healthy (verify with a
  direct initialize handshake per server before blaming them) — the writer never
  reaches a composer and creates no session JSONL. The loss is cosmetic (status
  posting); visibility via `terminal read` is unaffected. Diagnose a boot hang by
  single-variable experiment, never by retrying the same command.
- Orca `terminal create` INJECTS `--extension <orca>/extensions/orca-agent-status.ts`
  into the omp argv BEFORE the flags you passed, so a trailing `--no-extensions` does
  NOT protect against the boot deadlock (writer frozen on the
  MCP-connect banner with all servers individually healthy and 0% CPU). Verify
  the actual argv (`ps -ef | awk '$3==<zsh-pid>'`) before diagnosing; if the injection
  is present, relaunch through the shipped wrapper script
  ([scripts/omp_cleanwrap.sh](scripts/omp_cleanwrap.sh)) that strips `--extension <path>`
  from its args and `exec`s omp with clean flags — a bare retry of the same command
  reproduces the hang. Kill any pre-existing orphan omp first. With the extension
  stripped the TUI renders a near-empty alt-screen
  (no splash art): screen text proves nothing either way - the connect
  line can persist in scrollback of a HEALTHY ready session (composer status line below
  it) and can be absent on a hung one.
  The reliable acceptance check after `terminal send --enter` is session-JSONL growth within
    ~60s: a prompt fired into a not-ready composer is SWALLOWED (lost, not queued), so
    silence after a send carries no duplicate-execution risk - verify by JSONL, and on
    silence just re-send. JSONL growth after the send is
    the definitive acceptance evidence. (History 18.11.2026: serena/codegraph MCP servers
    removed from `~/.omp/agent/mcp.json`, so the old serena-log readiness proof
    ("MCP server lifetime setup complete" in `~/.serena/logs/<date>/mcp_*.txt`) no longer
    exists; boots could also REUSE already-running serena daemons and write no new log -
    a zero-fresh-log result was never a failed boot, JSONL growth always was the real test.)
- Poll readiness in SHORT passes: an agent-tool code cell has a hard ~5-minute cap that
  kills the interpreter AND its persisted state, so a `time.sleep` wait-for-composer loop
  inside one call loses everything it accumulated - check once per call (or run the sleep
  in a terminal call) and let the next call continue; never build a multi-minute readiness
  loop inside a single code-cell call.
- Judge omp boot completion by the composer prompt in `terminal read`, never by
  session-JSONL existence: omp resolves the session path and writes its
  terminal-session bookmark at splash time but creates the session JSONL only on
  the FIRST user message — a missing JSONL mid-boot proves neither death nor
  liveness; a screen stuck on the connect line with all processes at 0% CPU and
  no composer does prove a hang.
- After an Orca app or host restart the runtime may come back on a DIFFERENT
  user-data-dir (the default app-support location) with a fresh, EMPTY terminal
  registry: unset any `ORCA_USER_DATA_PATH` exported earlier in the coordinator's
  own persistent shell (exports outlive calls and will silently point at the dead
  runtime), verify against the live serve process and its orca-runtime.json, and
  expect old handles to be gone from the registry while their writer processes
  survive as orphans — close stale terminals/processes before re-dispatching, or
  you create duplicate writers.
- Confirm the previous watcher PID has exited BEFORE spawning the next slice:
  two briefly-overlapping instances each fire their own event for the same
  transition, producing duplicate NEW_COMMIT notifications that waste coordinator
  turns. A watcher can also WEDGE silently: alive far past its slice budget with
  no exit notification, still holding the campaign lock - every re-arm then fails
  with lock-held and monitoring is down until you intervene. Verify your own
  known watcher PIDs by exact PID (`ps -p <pid>`), kill the wedged one by that
  exact PID, remove the stale `.d` lock dir it left, and arm fresh. When a
  mystery instance then holds the lock, expect DELAYED EXECUTION of your own
  queued background arm commands on a busy host (an arm can fire hours after you
  typed it): correlate your arm sessions' PIDs and start times before concluding
  foreign interference - if every instance you can tie to your own arm-calls is
  dead and the lock is still held, say monitoring is unverified and report the
  lock-path coexistence question to the operator instead of touching instances
  you cannot attribute.
- When the OPERATOR (not a crash) will recreate the coordinator session, stop at a
  CLEAN boundary and write the resume file yourself: wait for the writer to be idle
  after an explicit ready handoff (no dispatch, review, or merge in flight), then
  write a `{prefix}_RESUME.md` in the campaign directory — env exports to re-set,
  live terminal handles AND incarnations, numbered next steps in execution order,
  gates, and pinned model/CLI quirks — update STATE's resume_point to match, and
  hand the operator the old session id (for session_search) plus VERBATIM
  summoning text that names the RESUME file as the first read. A planned recreation
  with a self-written resume file is cheaper and safer than transcript archaeology;
  also state that the armed watcher dies with the old session so the fresh one
  re-arms it.
- Operator acceptance does not END at delivery: live feedback from the operator's
  first real use is acceptance EVIDENCE, and confirmed defects reopen a scoped fix
  round WITHOUT re-opening the whole campaign — cut the fix worktree from the MERGED
  TARGET branch (the campaign branch is done), quote the operator's words verbatim as
  the defect statement, run the coordinator diagnosis (read the code, name the root
  causes) into the brief, and after review merge to the target and REDEPLOY the
  service (restart the unit, verify from logs) before asking the operator to retry —
  handing back "fixed" without the redeploy makes the operator re-test the old binary.
  When the operator reports bot/chat failures, reconstruct the timeline yourself by
  pulling the bot chat history (Telegram MCP) and pair each failure with the event
  journal and code before writing the fix brief — the operator describes outcomes,
  the coordinator supplies the causal map; a diagnosis received from another AI
  session is a CLAIM: verify it against the repo before it becomes brief content.
- For a chat-bot deliverable, the top acceptance-complaint class is DISCOVERABILITY,
  not logic: verify at review time that (1) the bot REGISTERS its command menu at
  startup (aiogram `set_my_commands` or equivalent) — commands that exist in code are
  invisible to the operator otherwise; (2) a "create NEW entity" path remains reachable
  once any entity exists — an auto-attach-to-existing branch makes the primary
  capability unreachable after first use; (3) welcome-text wording and keyboard-button
  labels refer to the same actions in the same words. Sibling class - USER-FACING
  TEXT HYGIENE: raw exceptions, internal identifiers (UUIDs), and inside-out
  labels (attempt counters for errors that never retry, RU/EN jargon mix) must
  never reach the user channel - map error CLASSES to plain-language messages,
  route full detail to logs plus an explicit /debug-style command, keep a
  single step-name dictionary in one module, and give DELIVERED FILES
  human-identifiable names (candidate — org — date — operator, via the
  download API's filename parameter, disk layout unchanged) — a file named
  `dossier.docx` is unidentifiable in a chat history and mis-filed later. These also fail no unit test; add
  a brief line banning user-facing internals and require the dictionary as one
  reviewable surface. Three refinements from acceptance rounds: (1) DOMAIN
  rejections (the pipeline refusing for a business reason, e.g. a required
  context missing) ARE the operator's actionable information — relay the reason
  through the dictionary plus what to do, and reserve class-mapped generic
  messages for transport/technical faults; (2) an expensive pipeline must FAIL
  FAST at intake on missing user-supplied prerequisites (validate required
  contexts before the first paid step) — discovering the requirement at the
  last stage burns all prior paid work on every restart, and resume does not
  refund it; (3) silent RESUME is the default once a case exists — the explicit
  /new-style command is the only rebuild path, because a forced continue-or-new
  question on every start is the noise the operator asks to remove next round.
- A service deliverable (launchd/systemd unit, plist, Dockerfile) written by an
  executor carries ITS OWN WORKTREE's absolute paths (venv, WorkingDirectory,
  PYTHONPATH) - paths that die the moment you remove the worktree at cleanup.
  Treat the committed unit as a TEMPLATE, never install it as-is: at operator
  acceptance, generate the operator config at the permanent location
  (`~/Library/LaunchAgents/`, pointing at the target checkout's venv and paths),
  record the decision in state - installing deployment config outside the repo is
  not a source edit - and verify the service is actually serving from its logs
  (polling/listen line), not merely that launchd shows a pid. A service under
  launchd/systemd also runs WITHOUT your shell PATH: any external binary the code
  invokes by bare name dies with FileNotFoundError on the FIRST spawn while the
  identical call works from your shell. Make executors resolve external
  executables per call (explicit arg -> dedicated env var -> shutil.which ->
  known absolute path -> bare name last), never import-time, put the needed
  directories into the unit's EnvironmentVariables.PATH, and cover the priority
  order with permanent tests - "works in my terminal" proves nothing about the
  service environment.
- Restarting a service that runs pipelines IN-PROCESS (a chat bot driving case
  runs) kills the in-flight paid run mid-call — do not `kickstart -k` right after
  merging a fix. Gate the redeploy on the live journal: read the active case's
  events.jsonl and check the `step_completed` age; while a run is mid-flight
  (fresh events, no terminal event), hold the restart, re-check each slice, and
  only then restart, verify serving from logs, and tell the operator what (if
  anything) was interrupted. When a run blows past its predeclared budget with
  zero new events, treat it as wedged and let the redeploy be the kill: the
  checkpoint survives and the operator resumes with one command under the new
  code.
- Wrong-SUBJECT deliverables are the CRITICAL acceptance incident: a pipeline
  that can only process embedded fixture materials but accepts arbitrary subject
  intake will silently deliver a dossier about the FIXTURE subject under the
  real candidate's name. Verify at acceptance that the delivered artifact's
  subject matches the case's intake record (grep the artifact for the subject
  name AND the fixture name — zero mentions of the intake subject means total
  substitution). Quarantine the wrong artifact by MOVING the case dir out of the
  delivery path into a dated archive (never delete — it is incident evidence),
  then get the operator's explicit product decision before scoping the fix:
  when the only honest options are a live-research path versus a declared
  saved-materials mode, that choice changes user-facing behavior and belongs to
  the operator, not to a coordinator default.
- Swapping an ENGINE or evidence source does not carry the product spec: a new
  engine arrives with its own hardcoded questionnaire and report template, and the
  pipeline then emits a competent report of the WRONG KIND (an investor-DD report
  where the spec demands a meeting dossier — no character-read, no triggers, no
  recommendations) while every unit test stays green, because the dropped spec
  stages fail nothing that is tested. When a source/engine swap is accepted, port
  the spec's questionnaire → synthesis stages → renders onto the new engine (old
  spec questions become the research plan, the new engine's own template becomes
  an appendix at most), regenerate the acceptance artifact OFFLINE from already-
  captured evidence, and diff it against the operator checklist and a prior
  known-good baseline — a frozen completed case from the old engine (same
  sources, new question core) is a free regression fixture.
- Live-run evidence written under `/private/tmp` (or any system-pruned temp) is
  volatile: before campaign close, copy the durable artifacts (case journals,
  run logs, generated dossiers) to a permanent archive location outside the repo
  and record the path in state - the final review may cite them, and a pruned
  temp dir makes the citation unverifiable later.
- Before the final merge into the NAMED target checkout, check its
  `git status --porcelain` for UNTRACKED files whose paths collide with tracked
  campaign files (an early hand-written README.md is the classic case): the merge
  aborts with "untracked working tree files would be overwritten". Preserve the
  untracked content under a distinct name (the reviewed campaign version wins the
  canonical path), then re-run the merge - diff the two first if the untracked
  file may carry unique content.
- On a case-INSENSITIVE filesystem (macOS default), check every new campaign file
  name against ALL existing campaign directory names case-folded before writing:
  a task file `{prefix}_research.md` collides with the frozen `{prefix}_RESEARCH.md`
  (same name modulo case - the write silently hits the wrong artifact or is refused
  as a stale overwrite), and a task named "report" collides with `{prefix}_REPORT.md`.
  Put task files in a `tasks/` subdirectory (or rename the colliding slug), and state
  the resolved layout in the PLAN.
- A manifest-hashed file must NEVER embed the SHA of the commit that contains the
  manifest (a starting SHA written into HANDOFF chases an unresolvable fixed point:
  fixing the SHA changes the hash, which changes the commit, which changes the SHA).
  Record the starting SHA in mutable STATE (excluded from the manifest) and have
  HANDOFF point at STATE for it; commit the frozen files first, then write STATE's
  starting_sha from that commit in a follow-up mutable-only commit.
- "Proved" means a real end-to-end round trip with artifacts, not a `--help` probe:
  when the architecture's central runtime dependency is an agent/CLI invocation,
  demonstrate one actual request->result cycle (real inputs, measured wall time,
  the produced result file inspected) BEFORE the critique round - a help-text-only
  "verification" is exactly the gap an operator re-issues as an approval correction
  after CONVERGED, forcing a late spike plus a focused critique round that a
  pre-convergence spike would have made unnecessary.
- An approval gate can return APPROVED-WITH-CORRECTIONS: the operator grants WHAT
  and lists bounded corrections that must land before the HANDOFF freeze. Record
  each correction with its status in `{prefix}_PLANNING_STATE.json`, resolve every
  one, run a focused critique round ONLY on artifacts whose hashes changed (and a
  full round if INTENT/RESEARCH changed materially), and freeze - the corrections
  are inside the approved scope, so re-asking the gate is required only for a
  material scope or authorization change.
- With OCR installed, commissioning an inquisitor/session code review anyway, or
  silently falling back to one when OCR fails - the recorded engine binds the campaign;
  failures are remediated or escalated, never swapped.
- Treating an OCR run as a verdict because rc=0: `partial`, `failed`, `failed(budget)`,
  `skipped`, or zero reviewed files are not verdicts; `comments: []` is clean only when
  files were actually reviewed. Dropping blocking findings because line positioning
  failed (`start_line=end_line=0`) - locate them via `existing_code` instead.
- Letting `low`/style findings block, or letting `medium` findings pass: the blocking
  set is critical/high/medium. Using `ocr scan` for campaign review (its whole-file
  token model is far heavier) or delegation mode (review must run on OCR's own model).
- Storing OCR API keys in config or shell arguments instead of `api_key_cmd` against
  the secret store, or verifying the key helper under a sandboxed `$HOME` that cannot
  see the real token file.

## Verification

- Planning gate: INTENT records actual bounded read-only repository discovery; RESEARCH
  contains actually retrieved/cited web evidence plus architecture, Security, and UX
  analysis; `research.oss_library_evaluation_completed` is true in PLANNING_STATE and STATE
  with the live-verified OSS build-vs-reuse coverage (whole and partial) recorded in
  RESEARCH; an independent critic's final `CONVERGED` verdict binds the current exact
  INTENT/RESEARCH hashes and all findings have dispositions. DAG/task files do not predate
  this gate, and each task preserves design traceability. The manifest freezes INTENT,
  RESEARCH, CRITIQUE, PLAN, tasks/contracts, and HANDOFF.
- Campaign health: state revision advances with matching events; every active session has
  recent evidence; no task sits at a later stage than its bound evidence supports;
  dependents released only after prerequisite post-merge smoke; cleanup checkboxes reflect
  actual verified actions, not promises.
- Wakeup boundary: the execution session runs a VERIFIED wakeup mechanism whenever
  autonomous monitoring is claimed. Option A: the bounded event watcher proven by at
  least one full event exit AND one `SLICE_TIMEOUT` exit, each -> coordinator-turn
  cycle acting on the exit summary, fresh handle verification at every respawn, and
  NO respawn at terminal campaign states - a timeout-only run never exercises event
  detection and proves nothing about events. Option B: two automatic no-nudge loop-timer
  cycles with
  observer-timestamped duty receipts, completion/stall handling, stop control,
  installed via the guarded terminal-controller path with controller identity and
  duty receipts persisted in state; the controller stops it at terminal
  campaign states, reading the actual response back from the terminal.
- Start boundary: state lifecycle, sessions, and start records are coherent - start
  exists only in a distinct execution session whose recorded manifest hash matches the
  frozen files; the planning session created no execution worktrees or coding agents;
  resumes of a started campaign carry the original approval without re-gating.
- Progress claims distinguish last observed, last successful assistant, last completed
  tool (errors separate), and last semantic progress; unknown is never reported healthy.
- Review engine: the OCR gate ran at planning start; `review_engine` is recorded in
  HANDOFF/STATE; when `ocr`, every per-task and final review has an OCR output JSON with
  a valid run status, coverage of the acceptance surface, a coordinator-derived verdict
  bound to the exact SHA, and no inquisitor code-review session was commissioned;
  blocking severities are critical/high/medium. When `session`, the standard independent
  reviewer contract applies unchanged.
- Before relying on a modified copy of this skill, run the static checks and tabletop
  walkthroughs in [references/validation-tabletop.md](references/validation-tabletop.md).
- Dispatch mechanics and command shapes: [references/hermes-orca-omp.md](references/hermes-orca-omp.md);
  state and recovery: [references/state-and-recovery.md](references/state-and-recovery.md).
