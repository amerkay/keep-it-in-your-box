# Sleep guard

Part of the Keep It in Your Box design notes (`docs/design-notes/`). See `CLAUDE.md` for the rules
that reference this.

`host/sleep-guard.sh`: one host-side daemon per terminal. Every 3s it reads **Claude Code's own
state**, published by hooks running inside the box, and holds `systemd-inhibit` while a session is
working — releasing 30s after it goes idle. Tunables: `SLEEP_GUARD_GRACE`, `SLEEP_GUARD_DEBUG=1`,
`SLEEP_GUARD_LID_SUSPEND`, `SLEEP_GUARD_SETTLE`.

## How the state gets out of the box

`guest/policy/managed-settings.json` registers `guest/policy/sleep-hook.py` on the lifecycle
events; both are bound `:ro` into `/etc/claude-code/`, the Linux **managed-policy** directory that
already carries the sandbox `CLAUDE.md`. The hook writes marker files into `$SLEEP_STATE`
(bind-mounted rw at `/run/kib/sleep`), and `host/session-state.sh` reads them.

- **Managed settings, never `~/.claude/settings.json`.** `hooks[].command` there is host code
  execution, the box can write that file, and it loads in every project *and* a host `claude` —
  which is exactly why `validate_shared_settings` **dies** on it. That guard stays. Managed scope
  is the one settings layer outside it: highest precedence, unwritable from in the box (`:ro`), and
  never folded back to canonical. Bound, not baked, so editing it needs a relaunch, not a rebuild.
- **Marker files, never a counter.** Hooks run concurrently; create/unlink are atomic where a
  read-modify-write of a shared count loses updates. One file per live subagent, so
  `SubagentStart`/`SubagentStop` never have to pair up in a single number.

      <root>/<tag>/live          hooks are working at all (every event but SessionEnd)
      <root>/<tag>/sid.<id>      Claude's session id: a VM restart resumes it (SessionStart)
      <root>/<tag>/turn          a turn is in flight (UserPromptSubmit → Stop/StopFailure)
      <root>/<tag>/wait          blocked on the USER (question tool, permission prompt)
      <root>/<tag>/agents/<id>   one file per live subagent

      <root>/<tag>/tools/<id>.<min>  one tool call in flight (PreToolUse → PostToolUse*)
      <root>/<tag>/tools/<task>.2    one background shell, kept warm by an in-box watcher

      BUSY := (turn AND NOT wait) OR any agents/* OR any tools/* — each counted only while
              younger than ITS OWN window: turn 2 min, agents 15, a tool call its own timeout

- **`wait` suppresses only the turn, never the agents.** Background subagents keep running while a
  question sits unanswered, and since 2.1.198 background is the *default* for subagents.
- **Scoped per terminal by `KIB_SESSION_TAG`**, which the hook inherits from the session's environ.
  One container serves every terminal, so container-wide state would have three tabs take three
  inhibitors for one tab's work.
- **The hook never writes stdout and always exits 0.** Stdout on `UserPromptSubmit`/`SessionStart`
  is injected into the model's context, and exit 2 blocks the event. A sleep inhibitor must not be
  able to break a session.

## Why the `wchar` byte sampler was retired

It sampled `wchar` from `/proc/<pid>/io` and inferred "working" from the volume of bytes written to
the terminal. Two holes, neither closable by tuning the threshold:

- **A background subagent writes almost nothing to the terminal.** N agents grinding read as idle,
  the guard released, and the machine slept mid-work. This was the reported failure.
- **A question waiting on the user is indistinguishable from a long think.** Both are silent, so
  the threshold had to choose which to get wrong.

Measured before the change: idle 218–374B/poll, spinner 1.4–2.4KB, streaming 3.5KB+, flush spikes
76–250KB. The numbers were never the problem; *inferring state from output volume* was.

`host/sleep-sample.sh` is **deleted**, along with `sleep-monitor`'s two container-side samples, the
per-tag max, and the system-wide top-writers list. It was briefly kept as "forensics", which was
sentiment: byte volume never held an inhibitor — only a lock does — so it explained nothing about a
machine that will not sleep. What the monitor kept from that window is phantom-input detection,
which *is* a real independent cause of a machine staying awake.

## Failure modes, and what closes each

**There is no fallback, and the poll forks nothing.** A stat of the marker tree is the entire
per-poll cost — no byte sampling, no transcript mtime, no `claude agents --json`, no `docker exec`.
A power-saving daemon that spawns a subprocess every 3s is working against itself, and every one of
those alternatives is a dead end below.

- **Hooks not loading** → no `live` marker → verdict `unknown` → treated as **idle**. That is the
  fail-safe direction: a guard that cannot see state must let the machine sleep, never pin it awake
  on a tree it knows nothing about. The guard warns once, but only `UNKNOWN_WARN=90s` after its own
  launch — it starts *before* the session it watches, so the markers are legitimately absent for the
  first seconds of every launch and an immediate warning would fire every time and mean nothing.
- **The warning is a desktop alert, and only for `kib claude`.** Printed to stderr it landed in Claude's prompt; and a `kib exec bash` session runs no hooks, so it warned at 90 s every time.
- **A nested `claude`** (`claude -p` in a tool call) inherits the tag, so its `SessionEnd` deleted the outer session's folder: verdict `unknown`, machine free to sleep mid-work. The hook spots one by `CLAUDECODE` in the environ of its own Claude (`CLAUDE_PID`; the hook's env has it either way) and gives it a single `agents/nested-<session>` marker. Every other event also re-creates `live`.
- **`kill -9`** fires neither `Stop` nor `SessionEnd`, so a stale `turn` could in principle pin the
  machine awake — except `kib_cleanup` kills the guard when the session exits, so **no guard can
  outlive the session whose markers it reads**. A liveness probe was written for this and removed as
  dead weight. A lock still held with no live guard is an *orphaned inhibitor*, which is a different
  bug and is what `sleep-monitor`'s ORPHANED check is for.
- **Turn died on an API error** → `StopFailure` clears `turn`; without it nothing would.
- **The user pressed Esc** → **no event fires at all**, and that was the laptop-on-all-night bug.
  Verified in 2.1.270: the hook runner's first act is `if (signal?.aborted) return`, and an
  interrupted turn's `Stop`, `PostToolUse` and `PostToolUseFailure` (which even carries an
  `is_interrupt` flag) are all invoked with `abortController.signal` — the one that just fired.
  Subagents survive only because their cleanup deliberately passes `signal: undefined`. `wait` is
  no backstop either: the `idle_prompt` notification is armed only while
  `getLastInteractionTime() <= lastQueryCompletionTime`, so **one keystroke in the composer after
  Esc cancels it permanently**. `turn` outlived the work and existence alone read as busy for the
  rest of the session.

  **Nor is anything written.** Measured on a session stuck in this exact state: the transcript's
  last write was the user's own prompt — no assistant reply, no `[Request interrupted by user]`
  entry. That entry appears only when the session next continues, far too late to be a signal. So
  the only question left is how long a marker may be trusted without fresh evidence, and every
  event doubles as a heartbeat for the work it belongs to. Windows, by what each can plausibly
  keep quiet:

  - **`turn`: 2 min** — between events a live turn is quiet only while the model thinks and
    streams. This number *is* the delay before an interrupted session lets the machine sleep, so
    it is as short as live work can bear; whole-minute `find -mmin` plus `GRACE` makes the real
    release ~2.5–3 min.
  - **`tools/<id>.<min>`: the call's own timeout** (Claude's default when undeclared, capped at
    15), named into the marker by the hook. A call cannot outlive its timeout, so that is both
    how long a live one may be silent and how long an abandoned one can lie. This marker is the
    whole reason `turn` can expire in 2 min rather than 15 — a silent ten-minute build is now
    something the host can see rather than a possibility every quiet turn gets credit for. The
    two human-blocking tools get no marker: they are not work.
  - **`agents/<id>`: 15 min** — this file is all the host sees of a subagent, and one of ITS tool
    calls can be silent for a whole timeout.

  **DEAD END — reading the interrupt out of the transcript.** Built and removed: a detached
  per-turn poller tailing the session's own transcript for the interrupt entry, clearing `turn`
  in ~5s. Nothing is written at interrupt time, so it never fired. Two lessons kept: the check
  must be an equality on the entry's content, never a substring (a tool result is a `type:"user"`
  entry, so any turn that greps for the marker — this repo's own tests included — would clear its
  own live turn); and a host-side grep of that file is worse than any in-box reader, since it
  puts conversation content on a second channel through the box↔host boundary and drags
  `$SESSION_BASE` plus a session-id→path translation into the guard.
- **A background shell** (`run_in_background`) fires its PostToolUse at launch, so its tool marker was gone at once and the machine slept mid-job; a subagent's too, since its `SubagentStop` fires while that shell still runs. The hook now marks it `tools/<task>.2` and double-forks a watcher that refreshes the marker every 30 s while some process other than Claude (the hook's ancestors) holds the task's output file open. It lets go after **15 min with no output** (an idle dev server) or **1 h** from launch (a server that keeps logging). A dead watcher's marker expires in 2 min.
- **A subagent's own tool calls** carry `agent_id` and share the parent's `session_id`, so the hook
  ignores every event that carries one except `SubagentStart`/`SubagentStop`. Otherwise a subagent's
  `PostToolUse` would clear a `wait` the user is still sitting on.
- **A hostile session** can only lie about *itself*: the tree is bind-mounted rw, so the guard tests
  marker EXISTENCE and never opens one (nothing for a planted symlink to redirect into), and rejects
  a session dir that is itself a symlink. The worst outcome is a session losing its own inhibitor.

## Unchanged, and still load-bearing

- **Proactive suspend:** logind fires the lid-close suspend exactly **once**; blocked by the
  inhibitor it is dropped, never retried — so a task finishing after lid-close stranded the machine
  awake till morning. On going idle the guard runs `systemctl suspend` itself, only when
  unambiguous: lid shut (`/proc/acpi/button/lid/*/state`), no external display
  (`/sys/class/drm/*/status`, non-eDP/LVDS/DSI connected → docked, keep working), no other
  `claude-code` inhibitor held. Retries each idle poll.
- **Screen off while blocking a lid close:** the blocked suspend leaves the panel lit in a shut
  lid, so while the lock is held, lid shut and undocked, the guard runs `kscreen-doctor --dpms
  off` once per close (KDE only; absent elsewhere, silently skipped).
- **Low battery** (`SLEEP_GUARD_BATTERY_MIN=7`): the lock also blocked KDE's one-shot critical-battery sleep, and the laptop died. At or below it on battery, the guard drops the lock and never re-takes it. Lid open, that is all: the desktop's own critical action sits below the floor. Lid shut and undocked, our lock swallowed logind's one-shot lid suspend, so the guard re-issues it once per discharge. A guard suspends only for a discharge it saw begin, so a new terminal at low battery, or a sibling guard after a wake, never puts the machine to sleep.
- **Post-resume SETTLE window** (`SLEEP_GUARD_SETTLE=15`): without it the guard re-suspended 273ms
  after wake and wedged AMD s2idle.
- **DEAD ENDS:** `--what=idle` inhibitor (makes lid-close always suspend, killing running tasks —
  the block must stay, the re-trigger is the fix); summing bytes or CPU ticks across pids (any sum
  crosses a fixed threshold once the set is big enough, however idle each member — this pinned sleep
  overnight); **transcript mtime** (measured: **80s of total silence during a single long tool
  call**, because transcripts are written at message boundaries — and `wchar` already counted those
  writes anyway, being the same process); **`claude agents --json` as a fallback** (it does report
  `busy`/`waiting` correctly, but it is a ~0.35s `docker exec` of a Node CLI, and a sleep guard that
  forks one of those on a timer to decide whether to save power has lost the plot — markers or
  nothing).
- macOS: `caffeinate -is`; no proactive-suspend port needed (macOS re-evaluates sleep on assertion
  release). Note Claude Code also runs its own `caffeinate -i -t 300` respawner on macOS with no
  opt-out (anthropics/claude-code#21432); there is no Linux equivalent, which is why the guard
  carries the whole job here.

## Laptop power for the box

gVisor hides `/sys/class/power_supply`, so the guard publishes it: every 30 s `host_power` (sysfs on Linux, `pmset -g batt` on macOS) is written, on change only, to `$st.power/state`, mounted `:ro` at `/run/kib/power`. Never into the rw sleep tree: a host write there follows any symlink the box planted (the clipboard-spool trap). `guest/policy/power-hook.sh` puts one line in Claude's context at every SessionStart and on each battery ⇄ AC switch; the percentage alone moving stays silent.

## gVisor boxes freeze after a host sleep (no-VM engines)

**Bug (gVisor #17667; 20261102.0 and 20261109.0):** the TSC keeps counting through
s2idle, but host `CLOCK_MONOTONIC` does not. For up to 1 s after wake, gVisor's calibrated clock
extrapolates from stale parameters and reads "now + the whole sleep". Any Sentry read in that
window raises `Timekeeper.monotonicLowerBound`, and nothing lowers it again (only restore does).
Sentry-side MONOTONIC then stands still for about as long as the host slept. Every timeout in the
box stalls (`sleep 1`, Claude's TUI), and `SampledTimer`s spin at 100–400% CPU. Guest vDSO reads
skip the clamp, so `time.monotonic()` in the box looks fine; test with a raw `clock_gettime`
syscall. It is a race, so short sleeps often escape. gVisor #14429's logs show the same error.

**Fix (`host/sleep-pause.sh`, no-VM sessions):** park gVisor's clock updater before the suspend.
The updater parks after one clock-quiet interval (1 s) with no running task, and a parked updater
recalibrates *before* its next read (`Timekeeper.addRef` → `update(true)`), so the first read after
wake is fresh and the floor is never raised. On logind's `PrepareForSleep(true)` the script holds a
*delay* lock (WHO `kib-pause`, never `claude-code`), runs `docker pause` on the box, waits
`SLEEP_PAUSE_PARK=3` s while paused tasks' pending timers fire out, then releases the lock. It
unpauses on wake, re-taking the lock *first*: on 2026-11-27 the lid bounced shut 1 s after wake, the
suspend beat the re-lock, and the box slept running (frozen ~7 min). That parked first update calibrates across the suspend, so the clock runs slow
for about 1 s until the normal "Extreme clock error" reset; it lags and never jumps ahead. It needs
`gdbus`; `dbus-monitor` and `busctl monitor` need root. **Residual:** a clock read in the last second
before the suspend (a repeating timer, late network traffic) leaves the updater active, and the
race is back. **Patched at the source too, 2026-12-05:** kib's gVisor build carries
`host/gvisor/clock-after-suspend-17667.patch` (`microvm.md`, "kib's gVisor patches"); host A/B by
then: stock froze 3 of ~12 wakes, stuck about as long as it slept, patched 0. The pause and park
wait stay until the patch has held for a while. kib's VM (`kib engine`) avoids the bug entirely: under KVM the guest's TSC and its
clock both count host sleep. The broker runs on runc and needs nothing.

**DEAD ENDS:**
- `docker pause` with no park wait (tried 2026-11-14, still froze). The suspend followed within
  ms, the updater was still active, and Sentry timer or netstack goroutines read the clock first.
- SIGSTOP or a cgroup freeze. gVisor's recalibration is frozen too, so the race is unchanged;
  systemd already freezes `user.slice`.
- Restarting a stuck box (loses progress).
- Pinning gVisor or switching platform (the clamp is in every version and on every platform).

## Diagnosing an incident

Run on the **host** — the box sees no journal. Each tool writes one report to the repo root
(gitignored) for the box to read.

| Symptom | Tool |
|---|---|
| "It slept mid-work" / "Claude stopped overnight" | `scripts/sleep-incident.sh [hours=12] [project_dir]` |
| "It never slept" (forensic, after the fact) | `scripts/sleep-postmortem.sh [hours]` |
| "It won't idle-suspend" (live) | `kib sleep-monitor` |

Read `sleep-incident`'s **VERDICT INPUTS** and **silences** first. 0 suspends plus no
silence longer than a few minutes means the machine never slept. A locked, dark screen is
not sleep. 2026-11-04: a "slept at 3am" report was ~300 API calls an hour all night, still
holding its inhibitor. The guard only logs to its terminal with `SLEEP_GUARD_DEBUG=1`, so
the journal and the transcripts are the record.
