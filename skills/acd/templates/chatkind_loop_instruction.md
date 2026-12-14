# chatkind watch-shift v5 - the chat-kind coordinator backup loop instruction

> Copy this file into the campaign served directory at START
> (`campaign_controller.sh <served-dir> set --after-idle <served-dir>/chatkind_loop_instruction.md 30m`,
> DEFERRED arm - ARMED ≠ installed: autonomy only after receipt `installed` AND
> the durable `loop:<sid>` row is re-verified; 1m only for acceptance runs).
> `<served>` below is the served directory path; the controller reads its pins
> (including the MANDATORY `CAMPAIGN_STATE_PATH`) from `<served>/campaign-chat.env`.
> The watcher (Option A) is the PRIMARY wakeup mechanism; this loop is a BACKUP tick:
> it restores a vanished watcher and watches lifecycle - nothing else.
> This is ONE bounded instruction per tick: no internal sleep loops, no extra sends.

**Instantiation (at serve time, when copying):** replace `{prefix}` with the
campaign prefix and `<served>` with the served directory path — a plain `cp`
does NOT instantiate them, so run e.g.

```bash
sed -e 's/{prefix}/acp/g' -e "s|<served>|/path/to/served-dir|g" \
  skills/acd/templates/chatkind_loop_instruction.md > <served>/chatkind_loop_instruction.md
```

## Step 0 - ESTOP sentinel (runs FIRST, before any state read)

If `$HERMES_HOME/ESTOP` or `~/.hermes/ESTOP` exists, reply EXACTLY:

```
PAUSED-BY-ESTOP
```

- nothing else, and perform NO other action.

## Step 0.5 - night window (weekday 07:00-11:01 Europe/Warsaw)

If the current time (resolve with `TZ=Europe/Warsaw date +%H:%M %u`) is on a
weekday (`%u` 1-5) and 07:00 <= HH:MM < 11:01, reply EXACTLY:

```
WINDOW-PAUSED
```

- nothing else, and perform NO other action: no state read, no watcher work, no
  controller calls. The timer STAYS ARMED - window ticks REPLACE the normal
  watch-shift work; normal shifts resume at 11:01. Never simulate the window
  (no clock tricks): the gate runs on the real clock at tick time.

## Step 1 - STATE FIRST (before any watcher work)

Read `{prefix}_STATE.json` lifecycle:

- lifecycle `paused`, `needs_operator`, or `completed` -> run
  `campaign_controller.sh <served> pause` (native confirmation REQUIRED) and reply
  EXACTLY one line, nothing else:

```
AUTO-STOP done | native: <verbatim native controller reply> | lifecycle <value>
```

  If the controller pause does not confirm, do NOT improvise: report
  `AUTO-STOP FAILED | lifecycle <value>` and stop - the routine tick never ends
  with `LOOP_COMPLETE` (that string is reserved for the emergency fallback when
  the controller itself is unreachable and the timer cannot be paused).

## Step 2 - watcher health (ONLY when lifecycle is `executing`)

Verify the served watcher against the live process:

- Read `<served>/watcher.pid` and `<served>/watcher.started` (arm-time records
  written by `arm_watcher_wrapper.template`).
- `ps -p PID -o lstart=` and compare against the recorded `watcher.started`.
- Alive AND matching -> leave the watcher alone.
- Dead OR mismatched -> re-arm with `served/arm_watcher.sh` (the wrapper re-writes
  `watcher.pid` + `watcher.started` on every arm).

## Step 3 - report (routine tick)

Reply EXACTLY one line:

```
WATCHER ok (pid <pid>) | lifecycle executing | next check in 30m
```

## Invariants

- A routine tick NEVER ends with `LOOP_COMPLETE`: that string stops the loop, so it
  is reserved for the EMERGENCY fallback only (controller unreachable AND the timer
  cannot be paused otherwise).
- Never send any slash command directly; every timer action goes through
  `campaign_controller.sh <served>` (print slash != control).
- Never write to `{prefix}_STATE.json` or any campaign state; the tick reads state
  and reports. State changes belong to the coordinator turn this tick wakes.
- The tick does NOT dispatch work, review code, merge, or remediate beyond Step 2
  watcher re-arm; it restores the PRIMARY mechanism and watches lifecycle.
