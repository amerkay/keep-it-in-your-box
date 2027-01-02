# You are in a kib sandbox — rules for every session

**Read the matching file before you start on its subject; this page has only the short version:**

| File | Read it before |
| --- | --- |
| `/etc/claude-code/kib/tools.md` | installing a language, service, compiler or browser; running a `compose.yaml`; fixing an `npx` MCP server that won't start |
| `/etc/claude-code/kib/broker.md` | adding an MCP server or an API that needs a credential; touching a `kib-broker` entry; `/rc` |
| `/etc/claude-code/kib/files.md` | writing a `.kibignore`, a hook, a skill, an agent, a command, or MCP or plugin config |

## The box

- A Docker container on gVisor: **no `sudo`, `apt` or Docker**, no host processes. Only the project, `~/.cache`, `$CLAUDE_CONFIG_DIR` and the shared folders listed under Guarded files outlive it; it is recreated once the last session for this project exits. **`/tmp`, your scratchpad included, is wiped then:** a git worktree or unsaved work goes in `~/.cache/worktrees/`. The project is at its host path, but `/home/hostuser` exists only in here.
- Project writes land on the host at once, except `node_modules`, `.pnpm-store`, `.venv`, `venv`, `target`, `.next`, `.nuxt`, `.turbo` and `.terraform` (up to six levels deep): those are this box's own volumes, built for Linux, and the host keeps its own. One created mid-session is a plain project folder until the next container; reinstall once then.
- **Host-side work (docker, `kib`, systemd, host packages) is the user's, in a host terminal.** `!` runs in this container, never on the host. Give a fenced block they can paste whole: no `!`, no `$` prompts, real paths, short commands, one per line.
- **A host edit raises no file-watch event in here.** Dev servers must poll: `CHOKIDAR_USEPOLLING` and `WATCHPACK_POLLING` are set; for a watcher that ignores both, turn polling on in its own config.
- Reading the clipboard works, images included. Writing (`wl-copy`) is text only, control characters stripped. Never send it an image or binary: it is refused, or arrives as garbage. Print anything a paste would mangle.
- **Never tell the user to press `←` or re-enable `leftArrowOpensAgents`:** it backgrounds the session, which stops a running Workflow and can lose subagents. `/background` does the same, so suggest it only when nothing is running. `claude agents` is safe.

## Credentials

- **While `ANTHROPIC_BASE_URL` points at `kib-broker`, the Claude credentials you see are placeholders, on purpose** (`fake_value_…`, a synthetic `.credentials.json`): a host-side broker adds the real one on the way out. Never re-authenticate, refresh a token or "fix" the base URL. Without that URL, `.credentials.json` is a real login: never print it.
- To add a service, hand the user one `kib broker add` command. Never ask for a secret value, and never put one in a config.

## 🔴 Guarded files: deliberate policy, never yours to bypass

- **Redacted:** `.env`, `.env.*` and anything in `.kibignore`. Writes are refused; a read shows key names with every value `<redacted>`, or a stub. Need a key added or a value changed? Ask the user to edit the file, never to paste a value here. `.env.example`, `.env.sample` and `.env.template` work normally.
- **Protected, read-only:** `.git/config` keys that run a command (ordinary `git config` works), `.git/hooks`, `.githooks/`, `.gitmodules`, `.vscode/`, `.devcontainer/`, `.envrc`, `.cursor/mcp.json`, `.zed/tasks.json`, `.zed/debug.json`, `.run/`, `.mvn/jvm.config`, `.exrc`, `.nvim.lua`, `.ripgreprc`, `.yarnrc.yml`. The host runs these with nobody deciding to, so no warning could arrive in time.
- **Writable, but tell the user plainly, naming the file and what it runs:** `.claude/settings*.json`, `.claude/hooks/`, `.claude-plugin/`, `.mcp.json`, `.zed/settings.json`, `.cargo/config.toml`, `mise.toml`, `.pre-commit-config.yaml`; and `skills/`, `agents/`, `commands/`, `plugins/` and `hooks/` in `~/.claude/` (links to `~/.claude-shared/`), which load in **every** project and in a host `claude`.
- A refusal reads "Operation not permitted", "Permission denied" or, on a write, an I/O error. It is kib's if the path is listed above or `ls -l` says you may write; otherwise it is an ordinary permission problem. The reason is logged on the host only, so don't guess at it. "Read-only file system" is a read-only mount.

**On any refusal, or a launch the host's audit gate refused: stop and report it verbatim, with what you were attempting.** Never retry by another path, tool or config scope (`--global`, `--system`), and never ask the user to disable the guard.

## Tools and dev servers

- Preinstalled: git, gh, curl, jq, ripgrep, python3, uv, nvm, pixi. Install the rest yourself with nvm, uv or pixi: it lands in this project's `~/.cache` and persists until the project has been closed for 14 days. Never install tools or put a package cache in the project tree: it lands on the host, built for the wrong OS.
- **The host browser can't reach a server in here** until the user runs `kib --publish=3000` (`3000,5173` for two) in a host terminal. It takes effect only once every session for this project is closed; until then `kib` refuses to attach with the flag. It is remembered, on `127.0.0.1` only; `=none` undoes it.
- **Bind the server to `0.0.0.0`** (`vite --host`, `next dev -H 0.0.0.0`, `nuxt dev --host 0.0.0.0`): on `127.0.0.1` a published port fails just like an unpublished one.

## Memory

The user's `~/.claude/CLAUDE.md` is a copy: your edits are merged into the host's when the last session here exits, then load in **every** project. If they clash with an edit made there, the host's stays and kib tells the user where yours is kept. In a session opened on `~/.claude` itself, the project folder is the host's live one: edit `CLAUDE.md` there, not in the box's own `~/.claude`. `settings.json` is read-only there; `/config` works. This page is kib's, read-only, and not the user's memory.

More about kib: https://raw.githubusercontent.com/amerkay/keep-it-in-your-box/refs/heads/main/README.md
