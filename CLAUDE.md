# CLAUDE.md

**Keep It in Your Box** — a Docker sandbox for running Claude Code isolated. You are working on
this repo **from inside the sandbox it builds**. Full architecture, rationale, and the history
behind every rule below live in `docs/design-notes/` (see its `README.md` for the map) — read the
named file **before changing a subsystem**; most "obvious simplifications" here are documented dead
ends.

## Layout — the boundary is the tree

```
bin/kib     host entry: verb dispatch and nothing else
host/       runs as YOU, on the host. One file per subsystem, loaded by host/_load.sh; view/ is
            the Go redaction view, built by `kib build` for this host
guest/      crosses into a container: baked entrypoints, 3-line shims, policy
kib/        the one importable package — shared/ (both sides) host/ guest/ broker/
tools/      build-image.sh
tests/      lib.sh + check.sh runner + check/*.sh sections + the pytest suites
```

A file's directory says which side of the trust boundary it is on. `kib/shared/` may not import
`kib.host` or `kib.guest` — that back-edge would drag host-only code into the container.

## Hard constraints — working in this repo

- 🔴 **Never hand the user a delete (`rm`, `rmdir`, `find -delete`, a glob) for a view
  mountpoint or anything under kib's state dirs** (`views/*.mnt`, `kib-views/*`, `/mnt/kib/*`).
  A mounted view IS the project: on 2026-11-14 a cleanup of `views/*.mnt` went through the live
  mounts and wiped this repo, `.git` included; only `[protect]` files survived. An unmounted one
  is an empty 4 KB folder — leave it. Measure kib's disk use with `du -shx`, never plain `du`.
- **No `docker` binary or socket in here.** You cannot build the image or test a container
  end-to-end. Hand host-side commands to the user as a fenced block, pasteable as-is: no `!`
  prefix (that runs *in this container*), no `$` prompts, no placeholders.
- **Canonical `~/.claude` + `~/.claude.json` are LIVE host state** (the stock config a host
  `claude` also uses). kib keeps them untouched and assembles each container from them per launch
  into `$KIB_STATE_ROOT` scratch (`${XDG_STATE_HOME:-~/.local/state}/keep-it-in-your-box`), merging
  this project's slice back out on exit. Never aim destructive logic at canonical — build a fake
  `$HOME` in the scratchpad and test against that. The JSON/JSONL surgery is
  `kib/host/config_scope.py` (unit-tested by `tests/host/test_config_scope.py`).
- **Edits take effect on the next *container*, not the next terminal.** One long-lived container
  serves every terminal on the project; it is recreated only after the *last* session exits. The
  bind-mounted `kib/` package keeps running its old code until
  then, and `guest/entrypoint/*` and the `guest/bin/broker` shim are **baked into the image** —
  they need a rebuild, not a relaunch. The view (`host/view`, Go) needs `kib build` too, and runs
  from the project's next cold start. Before believing a "no change" result, check the
  container's birth time: `ps -o lstart= -p 1` inside it.
- **Editing a host script while a session is LIVE corrupts that running session.** `bash` reads a
  script incrementally by byte offset, so shortening `bin/kib` or a `host/*.sh` under a running
  `kib` makes it resume mid-token — seen as `_mcp_secrets: command not found` for a
  `warn_inline_mcp_secrets` call that is perfectly intact on disk. The same launch also holds the
  OLD sourced bash while `kib_py` execs the NEW bind-mounted python, so an argv contract changed
  on both sides still fails (`merge-out-json needs 3 argument(s), got 4`). Both are fail-closed
  and neither is a bug in the tree: **diagnose from a fresh launch, never from the session the
  edit landed under.** (`container-lifecycle.md`)
- **kib never runs `sudo` on the host — not even after a prompt.** Security-aware users would drop
  a sandbox that escalates. Anything needing root (packages, `/etc`, root's Docker) is a pasteable
  block kib prints before it stops; it works from the next launch. `sudo` inside kib's own VM
  (`vm_root`) is not the host's.
- **`bash -n` every script you touch** before finishing — a syntax error leaves the user unable
  to start the sandbox at all.

## Commands

```bash
./dev.sh format               # ruff format + ruff --fix + shfmt -w
./dev.sh lint                 # ruff, mypy --strict, shfmt -d
./dev.sh check                # lint + tests/check.sh — exactly what CI runs
./tests/check.sh              # host-side suite: one section per file in tests/check/
pytest                        # just the Python suites
./tests/security-test.sh      # run INSIDE a sandbox; --list, -k <section>, --no-clipboard
```

Toolchain config is repo-root and shared by editor, container and host; the table of what lives
where, and the pins to keep in step, is in `CONVENTIONS.md`. 100-column lines everywhere.

Security-relevant changes must pass `security-test.sh`, run inside a sandbox.
Image build (host-side): **`kib build`** (or `./tools/build-image.sh`), never a bare
`docker build` — that pins `CLAUDE_VERSION` to the literal string `latest` and poisons Docker's
layer cache forever (`docs/design-notes/architecture.md`).

## The CLI: verbs win over programs

`kib bash` is an **error**, not a shell. Pass-through is explicit — `kib exec bash`. An unknown
first token prints the verb table and never launches anything. `cc` is an alias for `kib claude`,
which is what makes a vendor's `claude mcp add …` line work verbatim after swapping the first
word; everything else is a `kib` verb (`broker`, `mcp`, `audit`, `exec`, `build`, …).

## Portability contract

Host-side scripts (`bin/kib`, `host/*.sh`, `tools/build-image.sh`, …) must be
**bash-3.2/BSD-clean** — stock macOS, no brew. GNU-only tools (`flock`, `setsid`, `sha256sum`, `grep -P`, `notify-send`) and
bash-4isms (`declare -A`, `${var,,}`, `readarray`) are allowed only inside `host/portable.sh`'s
linux branches — call its shims instead (`lock_fd`, `hash8`, `detach_pgrp`, `notify_desktop`).
**All OS branching lives in `host/portable.sh`.** Enforced by `tests/check/portability.sh`, which
also proves the darwin code paths on Linux. Two more clauses it enforces:

- Any array ever assigned `()` expands as `${arr[@]+"${arr[@]}"}`, never bare — bash 3.2 reads an
  empty `"${arr[@]}"` as unbound under `set -u` and aborts the launch.
- `kib/host`, `kib/shared`, `kib/broker` must run on **python 3.9** (stock macOS `python3`): keep
  `from __future__ import annotations` at the top and no 3.10+ runtime API (`zip(strict=)`, …).
  Only `kib/guest` may assume the image's 3.13. (`macos.md`)

Bash reaches Python one way only: `kib_py <module> <args…>` (host/core.sh). Parameters travel in
**argv** — never environment variables, never JSON the shell has to assemble.

## Do not retry — settled dead ends

One line each; the full story is in the `docs/design-notes/` file in parentheses.

- **The redaction view runs on the HOST and serves NFS; VM root mounts it, the box binds that
  mount. Never a sidecar, a FUSE mount in the VM, or a raw project share.** The VM's shares are
  fixed (`~/.claude`, kib's dirs, over virtiofs), so it never restarts for a project: a restart
  lost the user's unsent input, `--resume` or not. Not a host FUSE in front of a share (two FUSE
  hops), not macFUSE/FUSE-T (installs), not SMB (AGPL), not the Mac's NFS client (stale handles).
  The view mounts once, by a secret path; `sync` makes a refused write fail at write(2). Its
  binary and rules live outside every VM share (`KIB_HOST_ONLY`). 9p writes ~6× slower; not kib
  inside the VM (no `~/.claude.json`, ssh breaks the TUI). Package caches are per project, never
  shared. (`PLAN_NFS_VIEW.md`, `microvm.md`)
- **The box runs on gVisor, so it has no Docker DNS, no NIC hot-plug, no host inotify and no
  `docker top`** — the broker is an `--add-host`, the box is created → connected → started,
  watchers poll, readiness is the entrypoint's `/run/kib-ready`. On macOS, Apple's virtiofs
  reports the asker as owner, so kib's bind sources get bindfs in the VM — never the project. On
  Linux, no VM is the default (`engine_choice`, `host/engine.sh`; the qemu VM measured ~2× the
  idle cost): rootless Docker when it runs, else a menu of rootless, rootful or the VM. Rootless
  runs gVisor only with `--ignore-cgroups` (no box limits) and its box is root (= the user);
  rootful's box is the user, its view FUSE `--allow-other`. (`microvm.md`, `docs/vm.md`)
- **VM memory stays Lima's 4 GiB until an out-of-memory kill; Docker updates only at the idle
  stop** — the VM never hands memory back while running, and a Docker restart kills every
  session's `docker exec`, `live-restore` or not. (`microvm.md`)
- **Keep build folders off the view** (`local_dirs` volumes) — `node_modules` through the view is
  the whole install cost (pnpm 130 s vs 6 s). (`microvm.md`)
- **Don't re-split `~/.claude` into a shared + per-project pair** — the destructive migration it
  needs breaks the seamless host⇄box switch (same login, `--resume`, history). Keep canonical
  stock; isolate by per-launch assembly + subtree merge-out. Unknown `~/.claude` entries stay
  container-private (fail-closed). (`container-lifecycle.md`)
- **Never give a user MCP route its own listen port** — one shared listener (8100), routes told
  apart by a `/mcp/<id>` prefix, every bind guarded, user routes fail-soft and named in
  `$BROKER_OUT/broken`. A per-route port with auto-assignment was tried; the number stays
  editable, two defs collided and the unguarded bind took the whole launch down.
  (`credential-broker.md`)
- **Never reintroduce a broker credential refresh loop; never broker `.credentials.json`** —
  rotating single-use refresh tokens logged the whole account out. Static `:ro` token only, for
  every provider. The broker is ON by default (`broker = off` or `KIB_BROKER=0` disables it); a
  first launch with no token auto-runs the login, else falls back to copying the real credential
  in (dir-backed, never a single-file bind — the rename footgun). (`credential-broker.md`)
- **Don't collapse `start_broker`'s token-mount walk into `broker_enabled_providers`** — only the
  walk carries the host `basename`, and its output feeds `broker_config_hash`, so collapsing
  shifts the attach-refusal hash to save six lines. Drift is closed by `tests/check/mcp.sh`
  ("both walks agree") instead. (`credential-broker.md`)
- **Never nest a bind inside another bind's destination** — Docker Desktop aborts the whole
  `docker run` (`mountpoint … is outside of rootfs`), and pre-creating the mountpoint does not
  help. Mount flat under `/run/kib/` via `bind_via_link`, or copy the file in. (`macos.md`)
- **`--publish` is 127.0.0.1-only and fixed at creation — don't add a bind address, don't try to
  publish onto a running container.** `-p` exists only on `docker run`, so the attach path refuses
  a port the container lacks instead of starting a session whose failure is indistinguishable from
  a dead dev server. (`container-lifecycle.md`)
- **Don't drop the main container's dual-homing** (`connect_broker_network`) — host dev servers
  and LAN must stay reachable alongside the broker net. (`credential-broker.md`)
- **Never stage the clipboard bridge's output in the spool** — it is bind-mounted rw, so a `>`
  there follows a symlink the box planted (any host file truncated and overwritten) and a re-open
  is a TOCTOU that lands unsanitised bytes on the real pasteboard. Build every answer in
  `$DIR.priv` and `mv` it in. (`clipboard-and-dns.md`)
- **Don't refuse clipboard writes outright, and don't gate them on who is asking** — refusal
  broke the fullscreen TUI's select-to-copy, and the sidecar's own PID namespace makes
  `SO_PEERCRED` useless (pid 0). The content is the boundary. (`clipboard-and-dns.md`)
- **Don't wrap Chrome image-wide with `--no-sandbox`** — the entrypoint's `npx` shim already
  points the stock `chrome-devtools-mcp` plugin at the project's `~/.cache/chrome` browser; a
  wrapper is redundant and disarms every other Chrome caller. (`terminal-and-security.md`)
- **No Docker for the agent: not a sidecar, not inside the box.** The sidecar worked but cost a container per project and a non-`localhost` address; in-box Docker needs seccomp and `no-new-privileges` off. Don't bake languages, browsers or services back into the image either: the agent installs them per project into `~/.cache`, whose `bin` dirs go on the session `PATH` only, never root's. (`userspace-tools.md`)
- **Sleep guard: Claude's own hook state, never a measurement of output** — byte sampling,
  transcript mtime and `claude agents --json` were each tried and removed; a background subagent
  writes almost nothing, so any output metric sleeps the machine mid-work. The verdict is
  `kib_session_state`, SOURCED by guard and diagnostic alike — never copied. Keep the poll
  subprocess-free (markers or nothing), keep `--what=sleep` (`idle` kills lid-shut tasks), keep the
  post-resume SETTLE window, and keep `--who` a space-free `claude-code` token. (`sleep-guard.md`)
- **Keep `sleep-pause.sh`'s park wait** — a no-VM box must be paused AND sit ~3 s under the delay
  lock before the suspend, so gVisor's clock updater parks; a bare `docker pause` still froze every
  timeout for the length of the sleep (gVisor #17667). (`sleep-guard.md`)
- **Don't re-enable `leftArrowOpensAgents`, and don't re-investigate the ←-key data loss** — the
  sandbox is exonerated; it's the binary's abort-then-fork. Keep the pin. (`terminal-and-security.md`)
- **Don't re-pin the box's config dir to a fixed `/home/hostuser` spelling** — it mounts at the
  host's OWN `~/.claude` (`/home/kay/.claude`, `/Users/veronica/.claude`). Claude records plugin
  paths absolute and *validates* them against the running config dir, so any other spelling
  makes it reject the state canonical hands it. Same path both sides = nothing to translate;
  translating per field instead was tried and thrown away. (`redaction-config-guard.md`)
- **Keep Claude under `kib/guest/unsuspend.py`** — Ctrl+Z stops it and the box has no shell to `fg`
  from. Keybindings, ignoring the signal and a bash `fg` loop all failed. (`terminal-and-security.md`)
- **No `tput reset`** (regression-guarded); keep `|| true` on `tput cols`/`lines` and `read`.
  (`terminal-and-security.md`)
- **The view (`host/view`, Go) is specced by `tests/fixtures/redaction`, for both front ends** —
  change a behaviour there first; `go test` runs in `kib build` (`./dev.sh` runs it where `go` is
  on PATH). Every check lives in the core (`view.go`); `nfs.go` and `fuse.go` only map calls. NFS
  reopens per WRITE, so the owner may write their own 0444 file (git) and a mirror's BYTES are
  checked once its writes stop (never its size: holes are NULs, which sh skips), before any move
  of it; go-nfs can't serve LINK, so it is refused. Rules match `fold`ed (APFS opens `.vſcode`
  as `.vscode`); the VM drops box traffic to the view's port. gVisor holds files
  open, so the VM's client moves a replaced or deleted file aside (`.nfs…`): a git config is
  hard-linked there instead and stays, so git's `config.lock` rename is still checked; a moved
  file still marks a git dir while its alias lives, a failed rename links its target back, and
  rmdir takes silly names along (listings hide them); any other guarded file refuses (`silly`).
  FUSE (no-VM mode):
  I/O is `pread`/`pwrite` (a shared fd offset truncates reads), the page
  cache is kept only while mtime+size hold (never `kernel_cache`: the host edits this tree), only
  the RULE verdict is memoised (existence stays live), `Flush` never fsyncs, and a listing
  re-reads on `Seekdir(0)` and carries `.`/`..` (gVisor rewinds one open dir fd; a replayed
  snapshot froze every listing in the box).
  Regression-guarded. (`redaction-config-guard.md`)
- **The VM's Docker stays on classic storage; the build cache is pruned whole.** On containerd storage `--cache-from` a local image silently rebuilds everything, and every image is stored twice. Keeping the last build's cache cost ~7 GB; `--keep-storage` reserves, never caps. (`microvm.md`)
- **gVisor stays on systrap — `--platform=kvm` measured ~3× slower for Node.** It does remove the per-process host stubs; the fd cost they multiply is capped by `--dcache` instead. (`microvm.md`)
- **No host video encoder for the box** — x264 `veryfast` in the box is 2× faster than sending frames to VideoToolbox. (`microvm.md`)
- **No FUSE passthrough, no writeback cache — both measured.** Passthrough needs a root daemon and
  speeds reads only; writeback never showed the box a host edit that changed a file's size.
- **Never `kill -TERM "-$pid"` from a pidfile — call `kill_pgrp`**, and never require `KIB_ROOT`
  from the environment in an *executed* host script (`detach_pgrp` gives it a fresh env; derive it
  from `$0`). A dead detached child's pid gets recycled into the next launch's own process group,
  so the stale pidfile made kib SIGTERM itself right after the banner: silent, no container, looks
  exactly like a `set -e` abort. Both regression-guarded. (`container-lifecycle.md`)
- **Never unlink lock files**, and every backgrounded host process must close fds 200/201
  (`200>&- 201>&-`) — one miss strands every project's containers. Lock fds are allocated, not
  picked: 200/201 project + boot, 202 teardown's exclusive re-take, 203 canonical `.claude.json`,
  204 the rule restage, 205 the Lima VM's session count, 206 its boot. Reusing one that is held higher up the call stack releases it.
  (`container-lifecycle.md`)
- **The host-executed-config guard is two tiers, split by WHEN a file fires — ambient trigger vs
  deliberate `claude` launch.** `[protect]` refuses the write, so it is only worth it where no
  report could arrive in time (`.git/hooks`, `.envrc`, `.vscode`). Everything that waits for a
  `claude` launch (`.claude/settings*.json`, `.claude/hooks/`, `.mcp.json`, `mise.toml`) is
  *detected* by `audit_project_configs`. **Don't promote one between tiers** — it breaks Claude's
  own "always allow" with nothing to replace it — and a tree-shaped detector must union git with
  an **mtime stamp**, because the box can commit past a dirty-file filter.
  (`redaction-config-guard.md`)
- **A nested `[protect]` write is allowed only as a byte-identical copy of the same guarded tail
  at the project ROOT — never carve out a worktree dir or an "editor config" tier.** Tried and
  reverted: it is bypassable with zero detection, because the box can `git commit` and so decides
  what "tracked" means. The anchor stays immutable; that is what makes a copy of it safe.
  (`redaction-config-guard.md`)
- **A session on `~/.claude` (`kib global`) sees an allowlist, `guest/policy/claude-home.scope`; its `.gitignore` is generated from the same file.** Never a list of what to hide: a new Claude version adds files. Its `plugins/` stays private to that box, or Claude drops every project's plugin records. Not a separate repo with links (the fold-back replaces a link with a file) or a synced copy. (`redaction-config-guard.md`)
- **Don't add a `[mask]` section — `[redact]` is format-aware** — dotenv, JSON and YAML read as
  keys with values replaced, everything else keeps the stub. Making it a policy choice needs a
  third verdict, a precedence table and an enable path, and lets a hostile repo pick the leakier
  renderer for its own paths. Format is a property of the file. (`redaction-config-guard.md`)
- **Shape is sniffed by `RENDERERS`, never read off the filename — and don't reorder it.**
  Name-based dispatch stubbed every project that spells its secrets file its own way
  (`env_vars/env_prod`, `env-dev.yml`) — the exact leak redaction exists to stop. Order is
  load-bearing (dotenv before YAML, JSON before its superset), each renderer vouches for the WHOLE
  file, and the YAML one bails on an alias **found on the event stream, never by regex**. Keep the
  two cheap bails that keep sniffing off the hot path: `":" not in text` before the `YAML_MAPPING`
  scan, and `CSafeLoader` over `safe_load`. (`redaction-config-guard.md`)
- **Shared assets are ONE open tier — don't re-lock `plugins`/`hooks`, don't "harden" it by
  refusing scripts.** The `:ro` lock cost ~460 lines and still never covered a skill shipping its
  own `.claude-plugin/plugin.json`, which auto-loads with no install step. It is `asset_scan`
  detection now (teardown, and only when a native `claude` exists); cross-project auto-execution is
  an accepted residual. The vetting line is auto-execution (a `hooks`/`mcpServers`/`lspServers`/
  `monitors` `command`), never the exec bit or a `#!` — most real skills ship a helper script.
  (`redaction-config-guard.md`)
- **Don't move the sandbox policy back into the assembled `CLAUDE.md`** — bound `:ro` at
  `/etc/claude-code/CLAUDE.md` it outranks user memory, survives a repo's `claudeMdExcludes` and
  cannot be edited from the box; the config-dir copy had none of the three.
  (`container-lifecycle.md`)
- **Don't put a hook back into the user's repos.** The checks live in `host/gitguard.sh` +
  `kib/host/gitaudit.py`, run at cold start, at teardown and on `kib audit`. Why a hook is not an
  option is in `kib/host/gitaudit.py`'s docstring. (`redaction-config-guard.md`)
- **Don't set `PYTHONPATH` in the image** — it would leak into every process the agent runs. The
  guest shims set it for their own exec only. Regression-guarded.
- **`daemon.log` noise is benign**: `bg adopt … dead=N`, `idle 5s … exiting`,
  `bg settled (killed)` — don't investigate them again. (`terminal-and-security.md`)
- **`notify()` is for problems only** — never add a launch-success notification. (`clipboard-and-dns.md`)

## Conventions

- Conventional commit style. Never commit unless asked.
- **Commit straight to `main` — never create a branch.** Solo repo, no PR flow; a branch only
  adds a merge step to undo.
- Keep the relevant `docs/design-notes/` file updated in the same change as the behaviour or
  rationale. Its `README.md` is the map.
