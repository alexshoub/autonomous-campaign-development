# chatkind watch-shift v6 - the chat-kind coordinator backup loop instruction

> Copy this file into the campaign served directory at START, instantiating the two
> metavariables (campaign prefix; served directory path) with the sed pattern from
> `skills/acd/SKILL.md` step 2 of the mandatory chat-kind coordinator step - a plain
> `cp` does NOT instantiate them. Arm DEFERRED through the pinned controller:
> `$CAMPAIGN_CONTROLLER_BIN <served> set --after-idle <served>/chatkind_loop_instruction.md 30m --forever`
> (`--forever` = max_ticks=0; ARMED ≠ installed: autonomy only after receipt
> `installed` AND the durable `loop:<sid>` row is re-verified all-field; 1m interval
> only for acceptance runs). `<served>` below is the served directory path; the
> controller binary and every pin (including the MANDATORY `CAMPAIGN_STATE_PATH` and
> `CAMPAIGN_CONTROLLER_BIN`) are read from `<served>/campaign-chat.env`. The watcher
> (Option A) is the PRIMARY wakeup mechanism; this loop is a BACKUP tick: reconcile
> restores the monitoring surface (watcher, loop, same-day 11:01 one-shot cron) and
> watches lifecycle - nothing else. This is ONE bounded instruction per tick: no
> internal sleep loops, no extra sends.

## Step 0 - ESTOP sentinel (runs FIRST, before any state read)

If `$HERMES_HOME/ESTOP` or `$HOME/.hermes/ESTOP` exists, reply EXACTLY:

```
PAUSED-BY-ESTOP
```

- nothing else, and perform NO other action.

## Step 0.25 - identity binding (before ANY controller call, window duty, or send)

Determine the wake surface and verify the full identity chain for THAT surface.
ALWAYS re-read THIS file fresh at the start of every tick: an identity rule
remembered from an earlier tick's context is void - the served file is the only
authority, and a provisioned pair changes which rule applies.

- Bridge/portal surface (DECIDES FIRST, before any pin comparison): when the
  calling session id is a gateway route that differs from the served
  `CAMPAIGN_CHAT_ID` pin AND `<served>/provisioned_pair.json` exists, this is a
  PAIR-BOUND BRIDGE surface - do NOT refuse on the raw pin mismatch; run the
  controller's machine verdict first:

```bash
set -a; source <served>/campaign-chat.env; set +a
"$CAMPAIGN_CONTROLLER_BIN" <served> identity-check
```

  STALE-COPY GUARD: the ONLY valid controller binary is the literal value of
  `$CAMPAIGN_CONTROLLER_BIN` from `<served>/campaign-chat.env`, expanded with
  `source` + `set -a` as above. ANY other controller path - including
  anything under `~/.hermes-next/tools/orca-chat/` - is the STALE INSTALLED
  COPY (pre-r7, no identity-check); invoking it is a contract violation and
  its verdicts are void. If a command you are about to run contains a
  controller path you did not copy from the env pin, STOP and re-source.

  Exit 0 with `IDENTITY: ok (pair-bound surface route … = send …)` = the surface
  session is pair-verified (provisioned_pair.json, gate G1-G3 green): the
  route-keyed loop/heartbeat row is the campaign's OWN (pair-bound) for
  reconcile/restore/pause/status — proceed. Exit 0 with `IDENTITY: none` =
  single-id gateway-routed shape: proceed as today. Exit 3 `IDENTITY: refused`
  = bridge shape without/bad pair: refuse exactly as the existing
  IDENTITY-REFUSED verdict below.
- Session-surface wake: the calling session env chat id
  (`HERMES_SESSION_CHAT_ID` / `HERMES_CHAT_ID`) must equal the served
  `CAMPAIGN_CHAT_ID` pin, which must equal the `chat_id` in
  `<served>/ownership_stamp.json` and the STATE campaign identity.
- Cron-surface wake: cron jobs carry NO session env by design - the job prompt
  must carry the campaign id, which must equal the canonical campaign id
  resolved by the controller (the served `CAMPAIGN_ID` pin when present and
  non-empty, else the served `CAMPAIGN_CHAT_ID` pin; NEVER a literal campaign
  name) and the `campaign` in the ownership stamp. Sibling served directories
  are NEVER pin sources. Legacy installs (pre-canon, no `CAMPAIGN_ID` pin):
  the controller additionally recognises the old ambient-regime one-shot
  `aro-aro-return-1101` as this campaign's own (fired/expired removal +
  one-time MIGRATION note, `.cron_legacy_migration_noted`) and accepts an
  `aro` legacy stamp on the cron surface; a dir WITH a `CAMPAIGN_ID` pin gets
  none of that tolerance.
- ANY mismatch or missing mandatory identity -> refuse: no controller call, no
  window duty, no send; reply EXACTLY one line and stop. A bridge surface whose
  `identity-check` exited 3 refuses here too — an unknown/absent pair on a
  bridge shape ALWAYS refuses (never weakened):

```
IDENTITY-REFUSED | surface <session|cron>
```

## Step 0.5 - quiet window (GLOBAL DEFAULT RULE: weekday 07:00-11:01 Europe/Warsaw)

The quiet window is a GLOBAL DEFAULT RULE enforced at every stage (planning,
HANDOFF, START, RESUME, interrupt recovery): Mon-Fri Europe/Warsaw, 07:00-11:01
is a FULL pause (development, tests, builds, reviews, automatic retries); at
11:01 the auto-continue resumes ONLY schedule-paused work, from its saved
place; Sat-Sun are unrestricted; a manual pause ALWAYS outranks the
auto-resume. A campaign overrides this ONLY with an explicit override recorded
in its frozen PLAN/HANDOFF package - no recorded override means this default
applies verbatim.

If the current time (resolve with `TZ=Europe/Warsaw date +%H:%M %u`) is on a
weekday (`%u` 1-5) and 07:00 <= HH:MM < 11:01, run the WINDOW DUTY once, then
reply:

- **WINDOW DUTY (idempotent, through the pinned controller)**: run the Step 1
  reconcile - it verifies/restores the watcher AND the same-day 11:01 one-shot
  return cron (after a fired or completed one-shot it arms the next applicable
  workday, weekends skipped - the chain spans consecutive workdays only).
  Never create a follow-up window event: the ONLY output of a window tick is
  its one reply line to THIS wake.
- Duty succeeded -> reply EXACTLY:

```
WINDOW-PAUSED
```

  nothing else, and perform NO other action: no state read, no watcher work, no
  further controller calls. The timer STAYS ARMED - window ticks REPLACE the
  normal watch-shift work; normal shifts resume at 11:01. Never simulate the
  window (no clock tricks): the gate runs on the real clock at tick time.
- Duty held or refused (controller pin missing, or a hold/refusal verdict from
  reconcile) -> reply that verdict line instead (see Step 1 for the exact
  `RECONCILE-HOLD` wording), still nothing else; the timer stays armed. An arm
  or resume that is impossible is reported here - this reply line is the
  advance-warning duty (the tick itself never sends anything).
- NEVER end a window tick with `LOOP_COMPLETE` (see the LOOP_COMPLETE section).

## Step 1 - RECONCILE (the mandatory FIRST work of every continued tick)

This is also the mandatory first work after any RESUME (operator permission),
recovery wake, return-to-executing, or a new round after an operator wait.

Resolve the controller ONLY from the served pin: read `CAMPAIGN_CONTROLLER_BIN`
from `<served>/campaign-chat.env`. Pin absent, empty, or unreadable -> reply
EXACTLY one line and stop:

```
RECONCILE-HOLD | controller pin missing
```

NEVER fall back to a bare controller name or a PATH search: an invocation
outside the served pin is a stale-copy trap and a forbidden send surface.

Run `$CAMPAIGN_CONTROLLER_BIN <served> reconcile` and relay its verdict.

If the reconcile SUBCOMMAND itself is unavailable (the pinned controller
refuses the unknown subcommand - exit 3 REFUSED; a pre-t1 runtime), do NOT
relay that refusal as a repeated verdict and do NOT self-stop: reply EXACTLY
one line, nothing else; the timer STAYS ARMED:

```
RECONCILE-UNAVAILABLE | monitoring unverified
```

The reconcile contract assumes the merged-tip controller that implements the
subcommand (t1); until that merge, every tick ends with this one line.

Reconcile contract (enforced by the controller; the tick never reimplements it):

- the watcher and the backup loop are checked INDEPENDENTLY, across row states
  active, paused, absent, cleared, done;
- on permitted continuation (STATE executing, no operator stop) the campaign's
  own `done`/`cleared` loop is RESTORED once - a completed round is not a
  stopped campaign;
- a pause is resumed only with a STATE-backed auto-stop or budget origin marker;
  a manual pause is NEVER self-released; an unmarked pause holds and is
  reported; a marker that disagrees with STATE is refused and notified;
- a budget-exhausted restore re-sets the tick budget to unlimited (max_ticks=0,
  `--forever` semantics) in the SAME step - never a bare resume;
- foreign timers (other chats' rows) are read-only facts - never modified,
  replaced, or stopped;
- fail-closed on every unreadable check: a hold or refusal verdict ends the
  tick with that one verdict line.

On success continue to Step 2. On a hold/refusal verdict relay it VERBATIM as
the tick's one line and stop.

### Step 1.5 - W2 install-waiter arming duty (runs after the reconcile verdict)

TERMINAL RECEIPT (canonical): ANY `install_receipt.json` whose `attempt_id`
matches THE attempt AND whose `status` is one of `installed` |
`budget-exhausted` | `interrupted` | `refused-agent-running` | `env-error` =
the attempt is FINISHED and there is NOTHING to wait for; NO waiter may be
armed for a finished attempt. ONLY `installed` + the durable `loop:<sid>` row
re-verified all-field = SUCCESSFUL installation; no other status substitutes.
Every other terminal status = its named handling, applied by the coordinator
turn this tick wakes: `budget-exhausted` → re-arm the scheduler with backoff
(max 2), then operator ping; `interrupted` → attempt finished, recovery per
contract (bounded re-arm of the scheduler while the setup is still owed;
Fence F6 respected); `refused-agent-running` → re-arm the scheduler with
backoff (max 2), then operator ping; `env-error` → record the fault in
EVENTS + STATE and escalate `DEGRADED-OPERATOR` (the environment is not
self-healing). The waiter itself still returns
`RECEIPT-FOUND <attempt-id> <status>` rc 0 for ANY terminal status - that is
the WAKE, not the verdict on success.

While an install attempt is IN FLIGHT - `<served>/install_intent.json` carries
an `attempt_id` and a matching TERMINAL receipt (`install_receipt.json` with
that `attempt_id`, status one of the terminal statuses above) is ABSENT -
this tick must RE-ARM the
bounded waiter as a TRACKED background process pinned to THE attempt id:

```
terminal(background=true, notify_on_complete=true): \
  "$(dirname "$CAMPAIGN_CONTROLLER_BIN")/receipt_waiter.sh" <served> <attempt-id>
```

`receipt_waiter.sh` resolves to the SIBLING of the pinned controller -
`"$(dirname "$CAMPAIGN_CONTROLLER_BIN")/receipt_waiter.sh"`: the served pins
resolve the controller and the waiter ships in the same pinned trio - never
a bare name, never a PATH search. Exactly one waiter per in-flight
attempt_id; the completion notification is consumed on the NEXT tick (never
the same one that armed it). Fence F6: re-arm ONLY while the attempt is in
flight - a matching TERMINAL receipt, or an intent without an `attempt_id`,
means there is NOTHING to wait for and NO waiter may be armed. This re-arm
is the per-arm repeat of the W2 FIRST-ARM SEQUENCE (HANDOFF checklist,
"Install-waiter arming duty"): (1) `set --after-idle` → ARMED → (2) bounded
wait for THIS arm's `attempt_id` → (3) existing-receipt handling per its
status (no waiter) → (4) exactly ONE tracked waiter armed BEFORE the turn
ends → (5) bounded-absence fault + recovery (re-arm with backoff, max 2,
then DEGRADED-OPERATOR operator ping) → (6) repeat on every new arm.

## Step 2 - lifecycle watch (auto-stop duty)

Read `{prefix}_STATE.json` lifecycle (reconcile has already verified row
agreement):

- lifecycle `paused`, `needs_operator`, or `completed` -> run
  `$CAMPAIGN_CONTROLLER_BIN <served> pause` (native confirmation REQUIRED) and
  reply EXACTLY one line, nothing else:

```
AUTO-STOP done | native: <verbatim native controller reply> | lifecycle <value>
```

  If the controller pause does not confirm, do NOT improvise: report
  `AUTO-STOP FAILED | lifecycle <value>` and stop - the routine tick never ends
  with `LOOP_COMPLETE`. `needs_operator` is the operator-wait state: an
  operator-wait is NOT a campaign completion and NEVER emits `LOOP_COMPLETE`;
  the tick AUTO-STOPS the loop through the pinned controller (idle cycles at a
  needs-user campaign burn tokens - SKILL.md auto-stop semantics), the
  scheduler holds without sending while it is set, and the coordinator's
  reconcile restores the loop when execution resumes (Step 1 own-done
  restore).
- lifecycle `executing` -> WATCHER DUTY IS THE CONTROLLER'S: the Step 1
  reconcile ARMS the watcher itself when the pidfile is dead/absent AND a
  full trustable watched-writer triplet exists (the served `ARO_WATCH_*`
  duty pins; a REAL-triplet `provision_served.sh provision` run records
  them) — its verdict line names the outcome: `WATCHER: armed (pid <pid>)`,
  `WATCHER: ok (pid <pid>, age-match)`, or a
  `WATCHER: arm REFUSED <reason>` line that is relayed verbatim as this
  tick's report. NO writer duty on the surface (no duty pins) is the honest
  no-duty verdict — it is NEVER silently armed, and the migration path is a
  FULL provisioning run with the real handles, never a `"-"`-triplet
  instantiation (a `-|-|-` watcher ERROR-exits within seconds; an existing
  defective wrapper is refused, not readiness). The tick DOES NOT spawn any
  watcher process, does NOT write watcher.pid/watcher.started, and never runs
  an arm wrapper of its own: a tick-spawned watcher would bypass the
  single-flight lock, duplicate a live one, or outlive the tick's own
  bookkeeping. Relay the reconcile's watcher verdict in the Step 3 report
  line.

## Step 3 - report (routine tick)

Reply EXACTLY one line (pid and row state from the reconcile verdict; the
watcher token is the reconcile's verdict - `ok (pid <pid>, age-match)` /
`armed (pid <pid>)` / `arm REFUSED <reason>`):

```
RECONCILE ok | watcher ok (pid <pid>, age-match) | loop <loop row state> | lifecycle executing | next check in 30m
```

## LOOP_COMPLETE - reserved EXCLUSIVELY for genuine campaign completion

- `LOOP_COMPLETE` may be emitted ONLY when the campaign itself has genuinely
  ended: STATE lifecycle `completed`, all approved scope delivered, terminal
  cleanup done (the campaign's own cron jobs removed and verified). Only the
  coordinator's own turn may emit it - NEVER a backup tick.
- A completed ROUND is not a campaign end: after a round the campaign continues
  and its own `done` loop is restored by reconcile (Step 1). Round boundary is
  not campaign end.
- An operator wait is not a campaign end: STATE `needs_operator` is the
  operator-wait state - the tick AUTO-STOPS the loop (Step 2) and the
  coordinator's reconcile restores it when execution resumes; it NEVER emits
  `LOOP_COMPLETE`.
- A window pause or schedule pause is not a campaign end: window ticks reply
  `WINDOW-PAUSED` and stay armed.

## Invariants

- A tick NEVER ends with `LOOP_COMPLETE`: that string is reserved exclusively
  for genuine campaign completion (see the LOOP_COMPLETE section above).
- Never send any slash command directly; every timer action goes through
  `$CAMPAIGN_CONTROLLER_BIN <served>` (print slash != control).
- Never write to `{prefix}_STATE.json` or any campaign state; the tick reads
  state and reports. State changes belong to the coordinator turn this tick
  wakes.
- The tick does NOT dispatch work, review code, merge, or remediate beyond the
  reconcile duty; it restores the PRIMARY mechanism and watches lifecycle.
- At lifecycle `paused`/`needs_operator`/`completed` the tick AUTO-STOPS the
  loop through the pinned controller (Step 2) - a needs-user campaign never
  keeps idle cycles burning, and never emits `LOOP_COMPLETE`.
- Every path the tick prints or acts on is `$HOME`-absolute from the served
  pins: never `~`, never a bare controller or scheduler name.
