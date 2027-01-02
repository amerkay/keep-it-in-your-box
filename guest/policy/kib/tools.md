# Installing tools and services in a kib box

Everything goes to this project's `~/.cache`: it outlives the container, never touches the host, and no other project sees it. **It is deleted once the project has been closed for 14 days** (`cleanup_days`), databases included: tell the user before keeping data there that can't be rebuilt. Every 14 days kib also empties the download caches in it (`uv`, `pnpm-store`, `pnpm`, `npm`, `rattler`, `go-build`, ...) and every `node_modules/.cache`, so never keep anything there that can't be rebuilt; installed tools stay. Services don't survive a new container: start them each session, stop them when done.

- **Node:** `nvm install` (reads `.nvmrc`) or `nvm install 22`. The last one installed is this project's default in later sessions; `nvm alias default 20` changes it. `nvm use 20` holds for this terminal, your later tool calls included. A fresh project has no Node, so `npx` MCP servers fail until you install one; then ask the user to run `/mcp` to reconnect them.
- **pnpm, yarn:** `npm i -g pnpm@<version from packageManager>`, once per Node version. Never set `store-dir` or `cache-dir` to a folder in the project.
- **Python:** `uv python install` (reads `.python-version`), `uv venv`, `uv pip install`, `uvx <tool>`. There is no `pip` and no `python3 -m venv`.
- **Services and system tools:** `pixi search <name>`, then `pixi global install <pkg>` from conda-forge: `postgresql`, `redis-server`, `mysql-server`. Never `pixi init`: it writes `.pixi/` into the project, on the host.
- **Compilers:** `pixi global install gxx make`. Native Node modules (node-gyp) are untested with them, so read the build output.
- **Browser:** `npx @puppeteer/browsers install chrome-headless-shell@stable --path ~/.cache/chrome`, then ask the user to run `/mcp` to reconnect the browser tools.
- **A `compose.yaml`:** Docker can't be added. Install the same services at the same versions with pixi, bind them to `127.0.0.1`, keep their data in `~/.cache/<service>`. If the app's `.env` names compose hosts (`db`, `redis`), ask the user to change them.

**When `id -u` is 0:** native Postgres refuses to start. `npx @electric-sql/pglite-socket --db ~/.cache/pglite` speaks its protocol, one connection at a time. `tar` may say it can't change owners or modes; the files still extract.

**Uninstall what you replace or stop using**, since `~/.cache` is the user's disk: `nvm uninstall`, `uv python uninstall`, `pixi global uninstall`, old `chrome-headless-shell` versions, then `pixi clean cache` and `uv cache prune`. Never uninstall the project's default Node.
