# User-space tools: a slim image, installs per project

The image carries only the basics: shell tools, git, gh, python3 (kib's own guest code), uv, nvm, pixi and Chrome's runtime libraries. Node, Python versions, services and the browser are the agent's to install, without root, into the project's `~/.cache` volume, where they persist across containers. The policy (`guest/policy/etc-CLAUDE.md`, "Installing tools and services") tells the agent how.

## How it is wired

- **Paths:** the entrypoint's session branch (`session_tools_path`) exports `NVM_DIR`, `PIXI_HOME` and the `UV_*` install dirs under `~/.cache`, and puts their `bin` dirs on `PATH`. Only there: root's creation pass and `docker exec` run with the image's `PATH`, and `gosu` is called as `/usr/sbin/gosu`. `~/.cache` is box-writable and persistent, so a dir from it on root's `PATH` would let a session plant a binary root runs. `security-test.sh` checks this from inside a box.
- **nvm:** sourced read-only from `/opt/nvm` (an `NVM_VERSION` bump reaches every project); `$NVM_DIR` holds only versions. `/etc/kib-nvm.sh` (`guest/entrypoint/kib-nvm.sh`) stays lazy: root's shells load it via `BASH_ENV`, and an eager `nvm.sh` would read the box-written `$NVM_DIR/alias/default`.
- **Two Node links on `PATH`:** the per-terminal `$NVM_DIR/terminals/current.<tag>`, which `nvm use` and `nvm install` repoint. `terminals` links to the container-local `~/.nvm`, so links do not pile up in the volume, yet the path stays under `$NVM_DIR`: nvm reports any `node` outside it as `system`, then the project default `$NVM_DIR/project/default`, which follows the last install and `nvm alias default`. It sits two levels down because nvm strips any `$NVM_DIR/<dir>/bin` from `PATH`. The entrypoint also links `nvm-exec` and `nvm.sh` into `$NVM_DIR`: `nvm exec` runs the helper from there. The default is what gives every later session, and its `npx` MCPs, a Node.
- **Chrome:** `chrome-headless-shell` via `@puppeteer/browsers` into `~/.cache/chrome`. The `npx` shim hands chrome-devtools-mcp the newest one, or no path when none is installed.

## Why

| Decision | Why |
|---|---|
| Per project, not a shared cache | A writable shared cache lets one project plant a binary another runs. A host-filled read-only cache (the removed `--node-version`) needed a host fetcher at a trust boundary and a host command per version. Duplication is reclaimed with the volume after `cleanup_days`. |
| No Docker for the agent | A sidecar dockerd worked (19/19 probes on rootless), but cost a container per project, `kib-docker:<port>` instead of `localhost`, and packet-forging powers. Docker inside the box needs seccomp off (`unshare`), `no-new-privileges` off (`newuidmap`) and SETUID/SETGID. |
| Not a persistent box with `sudo` | Root next to Claude by design, and apt installs vanish at each recreate anyway. |
| Chrome's libraries in the image (~20 MB) | The same libs as a pixi env cost 105 MB per project plus an `LD_LIBRARY_PATH` wrapper; user-space apt worked but needs its own helper. `libgbm.so.1` is extracted from its `.deb`: through apt it pulls mesa and LLVM (190 MB), GPU backends headless Chrome never loads. |
| No `TAR_OPTIONS` | As uid 0 with no caps, GNU tar fails to restore owners, and gVisor also refuses symlink `chmod`, so tar exits non-zero with or without `--no-same-owner`. nvm installs fine regardless. |

## Limits and accepted risks

- **Rootless-engine boxes run as uid 0 with no caps.** Native Postgres refuses uid 0; PGlite (`npx @electric-sql/pglite-socket`) is the fallback. VM and rootful boxes run as the user.
- **The cache holds executables now.** Ephemeral sessions share the project's `~/.cache` volume (`PKG_CACHE`), so a "clean slate" session runs what an earlier session installed.
- **Integrity** is a developer laptop's: nvm checks `SHASUMS256` from the same host, conda-forge is signed per channel, `@puppeteer/browsers` checks nothing. pixi itself is pinned to its published sha256 in the `Dockerfile`.
- **A fresh project has no Node**, so an `npx` MCP fails until `nvm install`, and the browser tools until Chrome is installed.
- **Disk per project:** Node ~150 MB per version, Python ~100 MB, Chrome 283 MB; Postgres, Redis, MySQL, Node and Python via pixi ~2 GB (copies, not hard links; `pixi clean cache` frees about half).
- **Unverified:** node-gyp with pixi's compilers; `npm i -g pnpm` for every pnpm a repo pins; fonts in screenshots.

## Probe numbers (rootless box, 2026-11-24)

| | Install | Size |
|---|---|---|
| pixi 0.84.2 | 3 s | 70 MB binary |
| Postgres / Redis / MySQL via pixi | 2–3 s each | |
| `nvm install 20` | 7 s | 154 MB |
| `uv python install 3.12` | 1.5 s | 96 MB |
| `chrome-headless-shell` | ~20 s | 283 MB |
| Chrome libs as a pixi env | | 105 MB |
| Chrome libs as Debian packages | | 19 MB (+190 MB if `libgbm1` comes through apt) |
| Image | | 1.08 GB; 1.28 GB with mesa via apt (was 3.2 GB) |
