# Plan: a slim image, with tools installed per project by the agent

**Status 2026-11-24: implemented, `./dev.sh check` green; waiting on `kib build` and the three-engine proof.** The image stops preinstalling languages, browsers and services. The agent installs what a project needs, without root, into the project's `~/.cache` volume, where it persists.

## Checklist

**🧱 Image (`Dockerfile`, needs `kib build`)** — drop only these; everything else stays
- ✅ NodeSource `nodejs`, the global npm installs (`ts-node`, `tsx`, `yarn`, `pnpm`) and their smoke tests
- ✅ Playwright, its Chrome, its `--with-deps` libraries, the `google-chrome-stable` link
- ✅ `build-essential`, `python3-dev`, `python3-pip`, `python3-venv`, `postgresql-client`, `sqlite3`
- ✅ Media: `ffmpeg`, `librsvg2-bin`, `python3-pil`, `python3-cairosvg`, `python3-cairocffi` and their smoke tests
- ✅ `/opt/dev-tools` (this repo's ruff, mypy, …: 89 MB) and `/opt/nvm-versions`
- ✅ Add pixi v0.84.2, pinned to the sha256 its release publishes, as literals in the `Dockerfile` (not fetched beside it)
- ✅ Add Chrome's runtime library packages (35, 19 MB beyond `libc6`; list in the probe below); `fontconfig` + fonts already stay
- ✅ Measure the built image: 1.28 GB of layers (estimate was ~0.9 GB): apt 569 MB, Claude Code 399 MB, Debian 134 MB, pixi 73 MB. Next cut: `libgbm1` pulls mesa + `libllvm19`

**📦 Per-project install paths**
- ✅ Changed: the entrypoint's `session_tools_path` sets them, not `host/lifecycle.sh`, so root never even sees them: `NVM_DIR`, `UV_PYTHON_INSTALL_DIR`, `UV_TOOL_DIR`, `UV_TOOL_BIN_DIR`, `PIXI_HOME` under `~/.cache`
- ✅ 🔴 Their `bin` dirs go on `PATH` **only in the entrypoint's session branch** (after gosu drops to the user), never via `-e PATH`: root's creation pass and `docker exec` must never see a box-writable dir
- ✅ 🔴 `gosu` by absolute path in `host/lifecycle.sh:581` and the entrypoint
- ✅ nvm: source `/opt/nvm/nvm.sh` read-only (an `NVM_VERSION` bump reaches every project); only versions live in `NVM_DIR`
- ✅ Per-project default Node: `~/.cache/nvm/default` link, set on `nvm install` and `nvm alias default`, on `PATH` after the per-session link, so every later session has Node
- ✅ Per-session `KIB_NODE_CURRENT` links stay outside the persistent volume (they would pile up)
- ➖ ~~`TAR_OPTIONS=--no-same-owner` on the rootless engine~~: gVisor also refuses symlink `chmod`, so tar exits non-zero either way; nvm installs fine without it
- ✅ Entrypoint: delete the `/opt/google/chrome/chrome` link (`:451-452`); the `npx` shim points chrome-devtools-mcp at the newest `chrome-headless-shell` under `~/.cache/chrome`, or adds nothing when none is installed

**🗑️ Delete the shared Node cache (~800 lines)**
- ✅ `host/node.sh` (90) and `guest/bin/node-fetch.sh` (105)
- ✅ `bin/kib:35-100, 251-256`: `--node-version` parsing, help, resolve/fetch/remember calls (~40)
- ✅ `host/lifecycle.sh:583-590`: `KIB_NODE_VERSION` riding each `docker exec` (~8)
- ✅ Entrypoint `:67-135`: `resolve_node_version` and the cache half of `apply_node_version` (~60); keep the session-sticky `KIB_NODE_CURRENT` link
- ✅ Entrypoint `ensure_user_nvm`: the per-container nvm copy and cache link (~20 of 30)
- ✅ `host/vm.sh:34` and `tests/check/vm.sh:66`: the Node cache share in the Lima VM
- ✅ Move the nvm/`BASH_ENV`/`kib-nvm.sh` tests out of `tests/check/nodeversion.sh` (`:272-290`), then delete it (~400)
- ✅ `--node-version` prints "removed: run `nvm install` in the session"
- ✅ One-time launch notice when `~/.keep-it-in-your-box/node-versions` exists, naming the old cache to delete (exact path, banner)

**🔗 Other references to removed pieces**
- ✅ `tests/check/pytest.sh:18`, `CONVENTIONS.md:83,114`: the `/opt/dev-tools` fallback (~10)
- ➖ ~~Delete `tests/check/regressions.sh:591-610`~~: it guards shim-first on `PATH`, still needed; reworded
- ✅ `host/net.sh:25`: comment cites `node_versions_remember`; reword
- ✅ `docs/design-notes/architecture.md:37,44`; `container-lifecycle.md:68`; `terminal-and-security.md`; `microvm.md`: Node cache and Chrome sections
- ✅ `CLAUDE.md`: Chrome dead end now names `~/.cache/chrome`; add "Docker sidecar: probed, dropped" and "Docker inside the box: seccomp + `no-new-privileges` block it"

**🟰 Simplified, but stays**
- `npx` shim: still adds `--no-sandbox`; only its Chrome path changes
- Session-sticky `nvm use`: Claude's tool calls are fresh shells; Node now comes from `~/.cache/nvm`
- Lima VM: one share fewer, one less reason to restart it

**🚫 Looks removable, isn't**
- `local_dirs` build-folder volumes: `node_modules` and `.venv` must stay off the view (the sn-workspace bug fix is still needed)
- `KIB_SHIM_DIR` first on `PATH`: every nvm Node ships an `npx` that would shadow kib's shim
- pnpm-store / npm-cache env: still keeps caches out of the project
- `python3` + `python3-cryptography`: kib's guest code and the broker run on them

**📝 Policy (`guest/policy/etc-CLAUDE.md`)**
- ✅ Replace "Node versions" with "Installing tools and services" (draft below)
- ✅ Rewrite line 21 (installs are no longer the user's job), line 166 (`EROFS` under the Node cache), and "never `npm i -g pnpm`"

**📚 Docs**
- ✅ Design note: why user-space installs, with the probe numbers below
- ✅ README: what is preinstalled; per-project disk (2–3 GB possible, reclaimed after `cleanup_days`); one VM restart on macOS at upgrade

**✅ Proof**
- ✅ `./dev.sh check`; `bash -n` every touched script
- ✅ `security-test.sh` (added; the BASH_ENV check fails on the old image, by design): no box-writable dir in `PATH` of any root process; `gosu` resolves to `/usr/sbin/gosu`; a root `docker exec` shell (which loads `BASH_ENV`) has no `nvm.sh` sourced and no Node from `~/.cache` on `PATH`
- ✅ Rootless: security-test 172 passed; probe 16/17 (native Postgres refuses uid 0, as designed; PGlite answers); `nvm install 22` → a NEW exec has `node` v22.23.5 and `nvm current` agrees (after moving the terminal link under `$NVM_DIR`); uv Python 3.12 in 1.1 s; chrome-devtools MCP launches `~/.cache/chrome`'s chrome-headless-shell 158
- ✅ Rootful (uid 1000): security-test 174 passed (root-PATH check runs here and passes); probe 17/17 incl. native Postgres 19; `nvm install 22` → new shell has it; Chrome installs. Each engine has its own volumes, so a project starts empty per engine
- ✅ Lima VM (uid 1000, project and cache over 9p): security-test 174 passed; probe 17/17 incl. native Postgres 19; `nvm install 22` → new shell has it; Chrome installs
- ✅ Native Postgres as a normal user: rootful and VM
- ✅ Delete `tools/probe-play.sh` and `tools/probe-userspace.sh`

## Progress

- ✅ Docker sidecar probed (19/19 on rootless), then dropped
- ✅ Docker inside the box probed: blocked by seccomp and `no-new-privileges`
- ✅ User-space installs probed in a real rootless box (uid 0, no caps, gVisor): all but native Postgres work
- ✅ Chrome without root: three routes verified; chose libraries in the image, browser per project
- ✅ Plan reviewed (UX, DX, agent automation, security); fixes folded in above
- ✅ Removals mapped: ~800 lines go (mostly the shared Node cache and its tests)
- ✅ Implemented: 27 files, ~800 lines net removed; new `tests/check/nvm.sh` runs the wrapper, session `PATH` and `npx` shim against fakes
- ✅ `security-test.sh -k` no longer writes the real clipboard (it only filtered output before)
- ✅ `kib build` (needed `xz-utils`, which came with `build-essential` before)

## Policy draft

```markdown
## Installing tools and services
Only the basics are preinstalled. Install what the project needs; it persists in this project's `~/.cache`, never touches the host, and is gone for other projects.
- Node: `nvm install` (reads `.nvmrc`; or `nvm install 22`). It becomes this project's default for every later session. pnpm/yarn: `npm i -g pnpm@<version from packageManager>`.
- Python: `uv python install` (reads `.python-version`), `uv venv`, `uv pip`, `uvx <tool>`. No `pip`, no `python3 -m venv`.
- Services and system tools: `pixi global install <pkg>` (conda-forge; `pixi search`). Compilers: `pixi global install gxx make`.
- Browser: `npx @puppeteer/browsers install chrome-headless-shell@stable --path ~/.cache/chrome`, then `/mcp` to reconnect the browser tools.
- No `sudo`, `apt` or Docker. For a `compose.yaml`: install the same services at the same versions with pixi, bind `127.0.0.1`, data under `~/.cache/<svc>`. If the app's `.env` points at compose hostnames (`db`, `redis`), ask the user to change them.
- Services do not survive a new container: start them each session; stop them when done.
- If `id -u` is 0, native Postgres refuses to start: `npx @electric-sql/pglite-socket --db ~/.cache/pglite` (one connection at a time).
- Never install into the project tree (`pixi init`, `.pixi/`, a repo-local store).
```

## Decisions

| Decision | Why |
|---|---|
| No Docker for the agent | The sidecar worked, but adds a container per project, `kib-docker:<port>` instead of `localhost`, and packet-forging powers; the real need (services, runtimes) is covered in user space. |
| Not Docker inside the box | Needs seccomp off, `no-new-privileges` off and SETUID/SETGID: 9 setuid binaries become root paths next to `claude`. |
| Not a persistent box with `sudo` | Root next to Claude by design; apt installs vanish at each recreate anyway. |
| Per-project `~/.cache`, not a shared cache | A writable shared cache lets one project plant a binary another runs. Duplication is reclaimed by `cleanup_days`. |
| No Node in the image | User's call. A per-project default link gives every session after the first install a Node; the first session reconnects MCPs with `/mcp`. |
| Chrome libraries in the image (~20 MB), browser per project (283 MB) | User's call. pixi libs cost 105 MB per project plus an `LD_LIBRARY_PATH` wrapper; user-space apt needs a new helper. |
| `chrome-headless-shell` | Renders, and chrome-devtools-mcp drives it with `--executable-path … --headless`. |
| Cache `bin` dirs only in the session `PATH` | The cache is box-writable and persistent; root's `docker exec` resolves `gosu` and friends via `PATH`. |

## Nuances

- **Rootless-engine boxes run as uid 0 with no caps.** Native Postgres refuses uid 0; PGlite is the fallback. VM and rootful boxes run as the user (native Postgres unverified there).
- **`/etc/kib-nvm.sh` must stay lazy for root.** Root's `docker exec` loads it via `BASH_ENV`; sourced eagerly, `nvm.sh` would read the box-writable `$NVM_DIR/alias/default` and put a box-written Node on root's `PATH`.
- **The cache now holds executables.** Ephemeral sessions share `PKG_CACHE` (`host/lifecycle.sh:26`), so a "clean slate" session can run what an earlier session installed. Document it.
- **Integrity**: nvm checks `SHASUMS256` from the same host; `@puppeteer/browsers` checks nothing; conda-forge is signed per channel. Same trust as a developer laptop; pixi itself gets a literal sha in the image.
- **Fresh projects**: an `npx` MCP fails until `nvm install`; the Chrome MCP until the browser is installed.
- **Disk per project**: Node ~150 MB/version, Python ~100 MB, Chrome 283 MB, Postgres+Redis+MySQL+Node+Python via pixi ~2 GB (copies, not hard links; `pixi clean cache` frees about half).
- **Unverified**: node-gyp with pixi compilers; `npm i -g pnpm` for every pnpm a repo pins; fonts in screenshots.

## Probe numbers (rootless box, 2026-11-24)

| | Install | Size |
|---|---|---|
| pixi 0.84.2 | 3 s | 70 MB binary |
| Postgres / Redis / MySQL via pixi | 2–3 s each | |
| `nvm install 20` | 7 s | 154 MB |
| `uv python install 3.12` | 1.5 s | 96 MB |
| `chrome-headless-shell` | ~20 s | 283 MB |
| Chrome libs as a pixi env | | 105 MB |
| Chrome libs as Debian packages | | 19 MB (+13 MB `libc6`, in base) |
| Docker sidecar memory | | 24 MB idle, 68 MB dockerd up |

Chrome's Debian packages: `libasound2t64 libatk-bridge2.0-0t64 libatk1.0-0t64 libatomic1 libatspi2.0-0t64 libdbus-1-3 libdrm2 libexpat1 libffi8 libgbm1 libglib2.0-0t64 libnspr4 libnss3 libx11-6 libxau6 libxcb1 libxcomposite1 libxdamage1 libxdmcp6 libxext6 libxfixes3 libxi6 libxkbcommon0 libxrandr2 libxrender1` (plus base: `libc6 libgcc-s1 zlib1g libblkid1 libmount1 libselinux1 libpcre2-8-0 libcap2 libsystemd0 libudev1`).

## Rejected

- **Docker sidecar**: works (19/19), dropped as above.
- **Rootless Docker in the box**: `unshare` blocked by seccomp; `newuidmap` blocked by `no-new-privileges`.
- **Host fetcher into a shared read-only cache**: best disk use, but a new host daemon at a trust boundary.
- **User-space apt (`kib-apt`)**: verified; extra helper for what 20 MB of image solves.
- **One LTS Node baked in / Chrome baked in**: user chose per project.
- **Chrome sidecar container**: another container, and its `localhost` is not the box's.
- **Two images (slim/full)**: two builds, no version choice.
- **First-use shims**: deferred; the per-project default Node covers later sessions.
