# {{prefix}} Campaign HANDOFF

> Template legend: replace every `{{placeholder}}`; delete this block when instantiating.
> Written by the PLANNING session after approval, together with
> `{{prefix}}_MANIFEST.json`. This file is the execution entrypoint - a curated pointer
> set, never a transcript dump. Every unknown stays null. After writing it, the
> planning session records `lifecycle: awaiting_fresh_session_start` and STOPS.

- Campaign: `{{campaign_name}}` (prefix `{{prefix}}`)
- Planning session identity: {{session_identity_or_null}}
- Written: {{date}} - plan approved by {{user}} on {{date}}

## Goal and scope (summary)

{{two to five sentences: what this campaign delivers and the approved scope. Key
  design, key decisions and clarifications, and converged INTENT/RESEARCH/CRITIQUE links;
  do not re-paste the transcript.}}

## Artifacts (repo-relative links)

- Plan: `plans/{{campaign_name}}/{{prefix}}_PLAN.md`
- Converged design: `{{prefix}}_INTENT.md`, `{{prefix}}_RESEARCH.md`,
  `{{prefix}}_CRITIQUE.md` (final verdict `CONVERGED`, exact hashes recorded in PLAN/STATE)
- Tasks: {{list every plans/{{campaign_name}}/{{prefix}}_{{task_name}}.md}}
- State: `plans/{{campaign_name}}/{{prefix}}_STATE.json` (lifecycle:
  `awaiting_fresh_session_start`)
- TODO: `plans/{{campaign_name}}/{{prefix}}_TODO.md`
- Manifest: `plans/{{campaign_name}}/{{prefix}}_MANIFEST.json`

## Repository and topology inputs

- Repo path: {{repo_path}}
- Original NAMED target branch: {{target_branch}} - starting SHA (full): {{starting_sha}}
- Campaign integration worktree (to create in the execution session):
  `{{prefix}}-campaign`

## Models (from the questionnaire)

| Role | Requested | Resolved |
|---|---|---|
| Coding | {{requested_or_default}} | {{resolved_id}} |
| Fallback | {{requested_or_default_or_none}} | {{resolved_id_or_none}} |
| Reviewer | {{requested_or_default}} | {{resolved_id}} |
| Final-review (optional) | {{requested_or_default_or_none}} | {{resolved_id_or_none}} |

## Code-review engine (OCR gate)

- review_engine: {{ocr_or_session}}
- OCR binary / version: {{absolute_path_and_version_or_null}}
- OCR provider / endpoint: {{provider_name_and_url_or_null}}
- Installation offer: {{accepted_declined_or_already_installed}}

When `ocr`: all per-task and final code review runs exclusively through OCR
([../references/ocr-review.md](../references/ocr-review.md)); the reviewer model above
is OCR's model (pinned, tool-call-verified); no inquisitor code-review sessions; OCR
failures are remediated or escalated, never silently swapped. When `session`: the
standard independent reviewer contract applies.

## Permissions

- Authorized by the plan approval: {{authorized_scope_summary}}
- Push / publication / deployment: {{not_authorized_or_exact_explicit_grant}}
- Final merge strategy: `--no-ff` (or the recorded override)

## Verified runtime commands, prerequisites, blockers

| Command / capability | Verified how | Status |
|---|---|---|
| {{command}} | {{verification}} | {{verified_or_blocker}} |

Prerequisites: {{prereqs_or_null}}. Known blockers: {{blockers_or_null}}.

## Monitoring and recovery policy

- Polling cadence while active: every 10 minutes across every active session; progress
  semantics per [../references/progress-watchdog.md](../references/progress-watchdog.md).
- Execution policy (approved): attempt budget {{2100_or_override}}s per attempt from
  actual launch (never reset by transport activity, watcher/coordinator restarts, or
  metadata churn); checkpoint due at {{1200_or_override}}s (at most ONE scoped steer);
  max {{2_or_override}} unproductive attempts per slice, then approved fallback or
  pause. Predeclared long-job extensions: {{none_or_list}}.
- Optional watchdog: {{intent_and_config_pointer_or_none}} (observer-only; never
  authoritative; budget enforcement stays with the coordinator, not the scripts).
- Remediation ladder: [../references/state-and-recovery.md](../references/state-and-recovery.md#remediation-and-non-convergence).

## Wakeup mechanism + chat-kind loop pins (START checklist - do NOT skip)

The execution session is NOT autonomous until EVERY box below is checked and the
evidence is recorded in `{{prefix}}_EVENTS.jsonl`. For a chat-kind coordinator
(campaign chat served through the Orca chat gateway) ALL boxes are mandatory;
for a TUI-only coordinator the watcher boxes alone suffice.

Window contract (GLOBAL DEFAULT RULE, enforced at every stage: planning, this
HANDOFF, START, RESUME, interrupt recovery): Mon-Fri Europe/Warsaw, 07:00-11:01
FULL pause (writers, tests, builds, reviews, automatic retries); at 11:01 the
auto-continue resumes ONLY schedule-paused work, from its saved place; Sat-Sun
unrestricted; a manual pause ALWAYS outranks the auto-resume; per-campaign
override ONLY as an explicit override recorded in this frozen PLAN/HANDOFF
package - no recorded override means the default applies. {{window_override_or_null:
record any explicit override here; default applies when null}}

- [ ] **Action #0 - served surface (the FIRST durable mark)**: `<served-dir>`
      created (0700) with `campaign-chat.env` pinning `CAMPAIGN_CHAT_ID`,
      `ORCA_ASAR_DIR` (the ONE verified profile for everything:
      `/…/orca-chat/app-out` shape - the ASAR app-out directory, never a
      guess), `CHAT_SEND_JS`, `ORCA_USER_DATA_PATH`, `ORCA_CLI_PATH`,
      `ORCA_RUNTIME_ID`, `HERMES_STATE_DB` (read-only use only),
      `CAMPAIGN_ID` (the campaign id pin - the cron-surface identity anchor),
      `CAMPAIGN_STATE_PATH` (campaign STATE json - MANDATORY in production;
      creation is part of the normal START flow, no manual environment prep; a
      missing/unreadable pin ⇒ scheduler hold without send; skip ONLY via the
      designated isolated test mode `INSTALL_TEST_MODE=1`, recorded in the
      receipt), `CAMPAIGN_CONTROLLER_BIN` (absolute runtime path of the
      controller - the ONLY controller resolution mechanism; never a bare
      controller name, never a PATH search), `CAMPAIGN_SCHEDULER_BIN` (when
      used), plus the STATE skeleton; THEN the ONE canonical provisioning
      entrypoint
      `skills/acd/scripts/provision_served.sh provision <served-dir>
      <run-tree> <writer-jsonl> <writer-handle> [campaign-id]` self-creates the
      WHOLE provision-time mandatory set: the ownership stamp
      (`ownership_stamp.json`: campaign + chat id; sibling served dirs are
      NEVER pin sources), `runtime.json` (only when absent — dispatch-pinned),
      `runtime_shas.json` (hash-pin), `cron_identity.json`,
      `chatkind_loop_instruction.md` (instantiated), and
      `arm_watcher_wrapper.sh` (instantiated from
      `templates/arm_watcher_wrapper.template` — the surface the reconcile arm
      leg consumes; a served dir WITHOUT it fail-closes every arm with
      `watcher surface not provisioned`; a REAL-triplet provisioning run also
      records the `ARO_WATCH_*` duty pins the recovery arm reads back), plus
      `provisioned_pair.json` on pair-gate (bridge) surfaces. Idempotent and
      live-watcher-safe (F4: never kills, overwrites, or re-arms an existing
      age-matched watcher). Verify with `provision_served.sh inventory
      <served-dir>` before any later box. MIGRATION CONTRACT (repair-3): a
      pre-F1 surface is upgraded by THIS full provisioning run with the REAL
      writer triplet — NEVER by the in-reconcile recovery arm, which arms only
      from a full trustable `ARO_WATCH_*` triplet and refuses loudly
      (`triplet-incomplete` / `wrapper-defective` / no-duty verdicts) otherwise;
      a `"-"`-triplet wrapper is never instantiated by a reconcile and an
      existing defective (`-|-|-`) wrapper is never counted as readiness.
- [ ] **Runtime SHA assert BEFORE any arm**: `runtime_shas.json` in
      `<served-dir>` records SHA-256 of the pinned runtime copies; the
      checklist re-verifies the controller self-hash against the served record
      (and every other pinned file in the record: scheduler,
      `receipt_waiter.sh` when present) BEFORE arming any cron or loop; ANY
      mismatch ⇒ REFUSE to start and report (a stale-copies trap is the
      exact failure class this closes).
- [ ] **The FOUR stages are NOT interchangeable** — each is its own boundary,
      proven by DIFFERENT evidence, and an earlier stage never substitutes for
      a later one: (i) the file SHA-verified copy lands in the served runtime
      record = SOFTWARE INSTALLATION (drift gate only, no autonomy claim);
      (ii) the confirmed start-watchdog cron registration = boundary **#0b**
      (the recovery boundary — deaths BEFORE it are a documented residual);
      (iii) the receipt reads `installed` AND the durable `loop:<sid>` row is
      re-verified all-field = LOOP INSTALLATION (the arm itself is NOT
      installed — ARMED ≠ installed); (iv) the live autonomous wakeup (a real
      tick firing through the installed loop) = WAKE-MECHANISM PROOF (the
      campaign is autonomous only after THIS, never after any earlier stage).
- [ ] **Action #0b - start-watchdog one-shot cron (the recovery boundary)**:
      armed as the very first arming action, `grace_minutes` EXPLICIT = the
      setup budget + margin (the one-shot default grace silently drops the
      shot), `--timezone Europe/Warsaw`, the campaign id in the job prompt
      (cron wakes carry NO session env); installation CONFIRMED (cron list +
      served marker, e.g. `cron_installation.json`). A successful START
      idempotently DISARMS it (another durable mark). Deaths AFTER confirmed
      #0b recover autonomously via the watchdog's reconcile wake; deaths
      BEFORE confirmed #0b are a DOCUMENTED RESIDUAL (nothing campaign-side
      exists that could fire): NO automatic operator escalation is promised
      or claimed; a later watchdog waking into an incomplete surface
      escalates `DEGRADED-OPERATOR` and records the fact honestly; a
      gateway-side launch-acknowledgment watchdog is a FUTURE gateway
      campaign, out of scope here.
- [ ] **11:01 return cron armed IN ADVANCE**: at START (and again at RESUME)
      for the NEAREST APPLICABLE workday - weekends skipped (the window is
      weekdays only); a START before 11:01 arms TODAY's one-shot itself;
      `grace_minutes` explicit, `--timezone Europe/Warsaw`, campaign id in
      the job prompt; installation CONFIRMED (cron list + served marker).
      Pre-window and WINDOW-PAUSED ticks idempotently verify and restore it;
      after a fired one-shot the next pre-window tick arms the next
      applicable workday (a chain across consecutive workdays). The 11:01
      auto-continue touches ONLY schedule-paused work; a manual pause is
      NEVER self-released by it. Campaign completion or terminal lifecycle
      REMOVES the campaign's own cron jobs (cleanup step + verification).
      ADDRESSEE SEMANTICS (repair-3): the arm creates the job with
      `--deliver origin` (the origin chat captured at CREATE time from the
      session env). On a JSON listing the reconciling surface classifies the
      row PRESENT only when the addressee is VERIFIED — deliver=origin counts
      as the campaign's own channel ONLY on a surface whose verified session
      identity IS the create-origin (the session/bridge reconcile); a cron
      wake or a surface without own-platform evidence emits an honest
      ADDRESSEE UNVERIFIABLE verdict (no silent present, no dormant bin, no
      duplicate create) and treats the chain as NOT confirmed. On the table
      fallback a row that LOST its deliver field is never a silent
      confirmation: a non-active status bracket gets the unverifiable
      diagnostic; a bracket-active row keeps the pre-fix shape with the loud
      addressee caveat riding the verdict line.
- [ ] **Watcher (Option A, PRIMARY)**: bounded watcher armed from
      [../templates/bounded_watcher.sh](../templates/bounded_watcher.sh) via
      the served `arm_watcher_wrapper.sh` (instantiated from
      [../templates/arm_watcher_wrapper.template](../templates/arm_watcher_wrapper.template)
      by the Action #0 provisioner — never hand-edited) with FRESHLY verified
      handles; chain proven -
      at least one event exit AND one `SLICE_TIMEOUT` exit, each -> completion
      notification -> coordinator turn acting on the exit summary
      ([../references/coordinator-heartbeat.md](../references/coordinator-heartbeat.md)).
- [ ] **Instruction copied**: instantiated with sed (`{prefix}`, `<served>`) -
      `skills/acd/templates/chatkind_loop_instruction.md` to
      `<served-dir>/chatkind_loop_instruction.md` (a plain `cp` does NOT
      instantiate metavariables; the quiet-window step ships inside the
      template).
- [ ] **Backup loop armed DEFERRED with receipt (ARMED ≠ installed)**:
      `$CAMPAIGN_CONTROLLER_BIN <served-dir> set --after-idle
      <served-dir>/chatkind_loop_instruction.md 30m --forever` (the set text
      carries `--forever`/max_ticks=0 ALWAYS - a restore re-sets the budget in
      the SAME step, never a bare resume) exited 0 `ARMED: receipt
      <served-dir>/install_receipt.json`; autonomy claimed ONLY after the
      receipt reads `installed` AND the durable `loop:<sid>` row is
      re-verified all-field (status active); `refused-agent-running`/
      `budget-exhausted` ⇒ re-arm with backoff (max 2), then operator ping.
      The scheduler NEVER sends on a manual operator pause, on lifecycle
      paused/needs_operator/completed in the pinned campaign STATE, inside
      the quiet window (Mon-Fri 07:00-11:01 Europe/Warsaw unless an override
      is recorded above), or without BOTH-leg idle confirmation. 1m is
      allowed ONLY for acceptance runs, never a production campaign.
- [ ] **Install-waiter arming duty (W2) - FIRST-ARM SEQUENCE, repeat
      VERBATIM at START, at RESUME, and on EVERY new arm**: (1) `set
      --after-idle` → ARMED (receipt `install_receipt.json`; ARMED ≠
      installed). (2) the scheduler launch mints THE `attempt_id` into
      `install_intent.json` — WAIT for it BOUNDED (poll ≤ the arming budget +
      margin) for the attempt_id OF THIS ARM. (3) if a TERMINAL receipt for
      THIS attempt_id has ALREADY appeared — handle it per its status
      (`installed` → the loop-installation verification path; any other
      terminal status → the corresponding handling above); NO waiter. (4)
      otherwise arm EXACTLY ONE tracked waiter
      (`"$(dirname "$CAMPAIGN_CONTROLLER_BIN")/receipt_waiter.sh"
      <served-dir> <attempt-id>` — the SIBLING of the pinned controller;
      `background=true` + `notify_on_complete=true`) BEFORE the current turn
      ends — the first-time waiter MUST NOT depend on an installed loop or
      its next tick. (5) if the attempt_id does NOT appear within the
      bounded budget — record the fault in `{{prefix}}_EVENTS.jsonl` + STATE
      and apply the recovery mechanism (re-arm with backoff, max 2, then
      `DEGRADED-OPERATOR` operator ping per the standing contract). (6)
      repeat this whole sequence on every new arm; the W2 tick duty STAYS:
      re-arm while in-flight per Fence F6 — a matching TERMINAL receipt, or
      an intent without an `attempt_id`, means NOTHING to wait for and NO
      waiter is armed. TERMINAL RECEIPT (canonical): ANY
      `install_receipt.json` whose `attempt_id` matches THE attempt AND
      whose `status` is one of `installed` | `budget-exhausted` |
      `interrupted` | `refused-agent-running` | `env-error` = the attempt is
      FINISHED, NO waiter is armed for a finished attempt. ONLY
      `installed` + the durable `loop:<sid>` row re-verified all-field =
      SUCCESSFUL installation; no other status substitutes. Every other
      terminal status = its named handling: `budget-exhausted` → re-arm the
      scheduler with backoff (max 2), then operator ping; `interrupted` →
      attempt finished, recovery per contract (bounded re-arm of the
      scheduler while the setup is still owed; Fence F6 respected);
      `refused-agent-running` → re-arm the scheduler with backoff (max 2),
      then operator ping; `env-error` → record the fault in
      `{{prefix}}_EVENTS.jsonl` + STATE and escalate `DEGRADED-OPERATOR`
      (the environment is not self-healing). The waiter itself still returns
      `RECEIPT-FOUND <attempt-id> <status>` rc 0 for ANY terminal status —
      that is the WAKE, not the verdict on success; success vs failure is
      decided by the coordinator on the status.
- [ ] **Install receipt durable and re-verified**: the receipt
      `<served-dir>/install_receipt.json` exists with `status: installed`
      (atomic write, `session_id` + `prompt_sha256` recorded) and the
      coordinator's OWN read-only durable check matches all fields
      (exact instruction, interval numeric, status active) - a coordinator
      restatement of receipt text is NOT the durable verification.
- [ ] **Identity chain verified per surface**: session surface - caller env
      chat id (`HERMES_SESSION_CHAT_ID`/`HERMES_CHAT_ID`) ↔ served
      `CAMPAIGN_CHAT_ID` ↔ ownership stamp ↔ STATE campaign identity ↔
      target chat; cron surface - campaign id baked into the job prompt ↔
      the canonical campaign id (the served `CAMPAIGN_ID` pin when present
      and non-empty, else the served `CAMPAIGN_CHAT_ID` pin) ↔ ownership
      stamp (cron wakes carry no session env by design; a stamp carrying
      the legacy pre-canon literal `aro` is accepted ONLY when the served
      dir has NO `CAMPAIGN_ID` pin — the M-3 migration rule for in-place
      upgrades; a `CAMPAIGN_ID`-bearing dir never gets that tolerance);
      detached path - verified inheritance or explicit invoker-identity
      snapshot. ANY mismatch or missing mandatory identity ⇒ refusal with a
      verdict line, NO send.
- [ ] **`status` capture BEFORE autonomy is declared**:
      `$CAMPAIGN_CONTROLLER_BIN <served-dir> status` run and its
      `ROWS: loop=… legacy=…` recorded; a foreign timer means
      escalate/isolate, never overwrite.
- [ ] **Verdict recording duty acknowledged**: a recovery verdict is
      `AUTONOMOUS-PASS` ONLY when the campaign's own channels restored
      monitoring with ZERO operator contact; ANY operator action or
      operator-exclusive rung records `DEGRADED-OPERATOR` (a watcher FYI
      alarm without operator action does NOT degrade). An operator ping is
      emergency escalation, NEVER a recovery PASS. Evidence paths recorded
      per verdict in `{{prefix}}_EVENTS.jsonl`.
- [ ] **Scheduler-wake waiter contract (t3-owned; DESCRIBE, do not
      implement here)**: after a scheduler terminal verdict a BOUNDED waiter
      (poll ≤ scheduler budget + margin; always exits with a verdict
      `receipt-found <attempt id>` | `no-receipt-timeout`) wakes the
      coordinator; the wake prompt carries campaign id + attempt id; the
      receipt is bound to a specific attempt id; re-arm ONLY while an
      install attempt is actually in flight; a wake that finds nothing to
      do replies one quiet line and ends (no wake-of-wake loops). The
      mechanics ARE part of the delivered chain (`receipt_waiter.sh` ships
      with the controller + scheduler as one pinned trio; it resolves to the
      SIBLING of the pinned controller). This box is checked by
      t4-acceptance only after the FOUR-stage chain holds: SHA-verification
      of the installed trio = SOFTWARE INSTALLATION (stage i, a drift gate
      ONLY — no autonomy claim); autonomy on this leg is claimed ONLY from
      the live WAKE-MECHANISM PROOF (stage iv — a real tick firing through
      the installed loop), never from an earlier stage, and not from the
      merge. t4-acceptance MUST add the FIRST-START EXHAUSTION SCENARIO —
      attempts exhausted BEFORE the first successful loop with NO external
      intervention: the W2 sequence handles it (attempt_id never appears →
      step 5 recovery; scheduler verdict recorded honestly; no phantom
      autonomy claim, no waiter leak).
- [ ] **Auto-stop invariant acknowledged**: the routine tick never ends with
      `LOOP_COMPLETE` - that string is reserved EXCLUSIVELY for genuine
      campaign completion (STATE `completed`, terminal cleanup verified); a
      completed ROUND, an operator wait (STATE `needs_operator` ⇒ the tick
      AUTO-STOPS the loop and the coordinator's reconcile restores it on
      resume - never a `LOOP_COMPLETE`) or a window pause is NEVER a
      `LOOP_COMPLETE`; at paused/needs_operator/completed lifecycle the tick
      runs `$CAMPAIGN_CONTROLLER_BIN <served-dir> pause` and replies
      `AUTO-STOP done | …`.
- [ ] **Stop control proven**: `/loop stop` through the pinned controller on
      the same verified path answers `✓ Loop stopped.` (or
      `No active loop.` = ALREADY); on a dual-row session the SECOND stop
      reaches the legacy row - pausing the loop does NOT unlock legacy
      controls.
- [ ] **Live-campaign manual-intervention note (directive 24)**: any manual
      intervention in a LIVE campaign uses the pinned runtime path
      (`CAMPAIGN_CONTROLLER_BIN`); LIVE campaigns' served instruction copies
      stay bare-name BY DESIGN - no retro-migration, no retro-risk.

## Exact START prompt

Hand this prompt to the user; the user pastes it into a NEW, clean coordinator session.
The planning session never executes it itself.

```text
START campaign {{campaign_name}}.
Repo: {{repo_path}}. Plans directory: plans/{{campaign_name}}/.
Validate {{prefix}}_MANIFEST.json against {{prefix}}_STATE.json and the frozen plan
files, run the START checks from {{prefix}}_HANDOFF.md, then begin execution.
```

## Companion manifest (`{{prefix}}_MANIFEST.json`)

The planning session materializes this shape as a separate file in the same directory -
never embedded here (the manifest hashes this file; no recursive self-hash):

```json
{
  "manifest_version": 1,
  "campaign": "{{campaign_name}}",
  "prefix": "{{prefix}}",
  "created_at": "{{iso8601}}",
  "algorithm": "sha256",
  "files": {
    "plans/{{campaign_name}}/{{prefix}}_INTENT.md": "{{sha256}}",
    "plans/{{campaign_name}}/{{prefix}}_RESEARCH.md": "{{sha256}}",
    "plans/{{campaign_name}}/{{prefix}}_CRITIQUE.md": "{{sha256}}",
    "plans/{{campaign_name}}/{{prefix}}_PLAN.md": "{{sha256}}",
    "plans/{{campaign_name}}/{{prefix}}_{{task_name}}.md": "{{sha256}}",
    "plans/{{campaign_name}}/{{prefix}}_HANDOFF.md": "{{sha256}}"
  }
}
```

Include every task file, all three converged design artifacts (INTENT, RESEARCH, CRITIQUE),
and every standalone shared-contract file under `files`. Never
include STATE, TODO, EVENTS, evidence, or the manifest itself - those are mutable or
self-referential. The manifest is immutable once written; any frozen-file change after
approval invalidates consent until the user re-approves.
