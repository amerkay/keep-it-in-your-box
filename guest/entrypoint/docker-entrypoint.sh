#!/bin/sh
set -e

# Get host UID/GID from environment
HOST_UID="${HOST_UID:-1000}"
HOST_GID="${HOST_GID:-1000}"

# kib's own shims (the npx wrapper below). Its own directory, FIRST on PATH: every nvm Node ships
# an npx, and its bin sits ahead of /usr/local/bin, where this used to live, silently shadowed.
KIB_SHIM_DIR=/opt/kib-shims

# Fail-closed cap check. This container is created with no CAP_SYS_ADMIN at all — the redacted
# view is mounted by the FUSE sidecar, in its own container — so seeing it here means the launch
# path regressed to the shape where the agent could mount. Baked into the image, so a sandboxed
# session cannot edit it, and unconditional: refuse rather than run the agent cap-capable.
assert_no_sysadmin() {
    ans_bnd=$(awk '/^CapBnd:/{print $2}' /proc/self/status 2>/dev/null)
    [ -n "$ans_bnd" ] || return 0
    if [ $((0x$ans_bnd & 0x200000)) -ne 0 ]; then
        echo "✗ kib: refusing to run — CAP_SYS_ADMIN is in this session's bounding set." >&2
        echo "  The sandbox container is not supposed to have it at all; the redaction mount" >&2
        echo "  belongs to the sidecar. Aborting rather than run the agent with mount" >&2
        echo "  capability. (CapBnd=$ans_bnd)" >&2
        exit 1
    fi
}

# Claude Code builds its shell snapshot from ~/.bashrc and replays it on every Bash tool call, and
# docker's pre-created $HOME means /etc/skel never supplied one: seed it with the nvm init
# (anthropics/claude-code#31437). ~/.nvm holds only the per-terminal Node links, never versions.
# POSIX sh has no `local`, so the variables are prefixed to avoid clobbering the caller's.
ensure_user_nvm() {
    eun_home="$1"
    mkdir -p "$eun_home/.nvm" 2>/dev/null || true
    [ -e "$eun_home/.bashrc" ] \
        || printf '%s\n' '. /etc/kib-nvm.sh' >"$eun_home/.bashrc" 2>/dev/null || true
    if [ "$(id -u)" = "0" ]; then
        chown -h "$HOST_UID:$HOST_GID" "$eun_home/.nvm" "$eun_home/.bashrc" 2>/dev/null || true
    fi
}

# nvm, pixi and uv install into the project's persistent ~/.cache. Session branch only: root's
# passes must never resolve a command from a box-writable dir.
session_tools_path() {
    stp_cache="${XDG_CACHE_HOME:-$USER_HOME/.cache}"
    export NVM_DIR="$stp_cache/nvm" PIXI_HOME="$stp_cache/pixi" \
        UV_PYTHON_INSTALL_DIR="$stp_cache/uv-python" UV_TOOL_DIR="$stp_cache/uv-tools" \
        UV_TOOL_BIN_DIR="$stp_cache/bin" UV_PYTHON_BIN_DIR="$stp_cache/bin"
    # Under $NVM_DIR, or `nvm current` reads this terminal's Node as `system`; the link it goes
    # through ($NVM_DIR/terminals -> ~/.nvm) keeps the per-terminal links out of the volume.
    export KIB_NODE_CURRENT="$NVM_DIR/terminals/current.${KIB_SESSION_TAG:-default}"
    stp_tools="$KIB_NODE_CURRENT/bin:$NVM_DIR/project/default/bin:$PIXI_HOME/bin:$stp_cache/bin"
    export PATH="$KIB_SHIM_DIR:$USER_HOME/.local/bin:$stp_tools:$PATH"
}

ensure_user_local_claude() {
    eulc_home="$1"
    eulc_target="$eulc_home/.local/bin/claude"
    eulc_claude="$(command -v claude 2>/dev/null || true)"

    [ -n "$eulc_claude" ] || return 0

    mkdir -p "$eulc_home/.local/bin" 2>/dev/null || true
    if [ ! -e "$eulc_target" ]; then
        ln -sf "$eulc_claude" "$eulc_target" 2>/dev/null || true
    fi
}

# macOS clipboard bridge (KIB_CLIP_BRIDGE=1): install container-side shims that talk to the
# host pbpaste watcher over the /kib-clip spool. Reads (wl-paste / xclip -o) drop a request
# and read the response; writes (wl-copy / pbcopy / xclip without -o) leave a deny marker
# and fail — one-way by construction. Placed in /usr/local/bin
# (ahead of /usr/bin), so they shadow the real wl-clipboard, which has no socket here anyway.
install_clipboard_shims() {
    cat >/usr/local/bin/wl-paste <<'SHIM'
#!/bin/sh
# kib clipboard bridge — READ ONLY. Requests a selection from the host over /kib-clip.
DIR=/kib-clip
[ -d "$DIR" ] || exit 1
type=text
while [ $# -gt 0 ]; do
	# Both spellings: wl-paste uses -l/--list-types and --type, xclip -t/-target with a
	# TARGETS value for the same two questions. The xclip shim execs straight into here.
	case "$1" in
		-l | --list-types)      type=list ;;
		-t | -target | --type)
			# $2, not a shift-then-$1: `shift` is a special builtin, so a TRAILING -t left the
			# loop's own shift with nothing to take and dash aborted the shim outright (rc=2,
			# no request written, no output). One shift per iteration can never over-shift.
			case "${2:-}" in image/*) type=png ;; TARGETS) type=list ;; esac
			;;
		--type=image/*)         type=png ;;
		--type=TARGETS)         type=list ;;
	esac
	shift
done
id="$$.$(date +%s%N 2>/dev/null || date +%s)"
printf '%s\n' "$type" > "$DIR/req.$id"
# 10s, not 2: the host answers text with pbpaste (instant) but a png with osascript, whose
# cold start plus a large image routinely passed 2s — the read then returned empty and the
# paste silently produced nothing.
i=0
while [ ! -e "$DIR/done.$id" ] && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i + 1)); done
[ -e "$DIR/resp.$id" ] && cat "$DIR/resp.$id"
rm -f "$DIR/req.$id" "$DIR/resp.$id" "$DIR/done.$id" 2>/dev/null
SHIM

    cat >/usr/local/bin/xclip <<'SHIM'
#!/bin/sh
# kib clipboard bridge — xclip-compatible. `-o`/`-out` reads via the bridge; anything else
# is a write and goes through the same spool as wl-copy.
# "$@" is forwarded, not dropped: xclip asks for an image as `-t image/png -o`, and without
# the args wl-paste defaulted to text and returned the wrong selection entirely.
for a in "$@"; do case "$a" in -o | -out) exec /usr/local/bin/wl-paste "$@" ;; esac; done
exec /usr/local/bin/wl-copy "$@"
SHIM

    for w in wl-copy pbcopy; do
        cat >"/usr/local/bin/$w" <<'SHIM'
#!/bin/sh
# kib clipboard bridge — WRITE, spooled. The host half strips control characters before it
# calls pbcopy or wl-copy (kib.shared.clipboard):
# a VERBATIM write would be host code execution at the user's next terminal paste.
#
# Text only, like the Wayland side — the filter guarantees nothing about bytes it cannot read
# as text, and there is no select-to-copy for an image to serve.
DIR=/kib-clip
[ -d "$DIR" ] || { echo "kib: no clipboard bridge — write refused." >&2; exit 1; }
for a in "$@"; do
	case "$a" in
		-t | --type | -target) t=next ;;
		text/* | TEXT | STRING | UTF8_STRING) [ "${t:-}" = next ] && t=ok ;;
		-*) ;;
		*) [ "${t:-}" = next ] && { t=bad; break; } ;;
	esac
done
if [ "${t:-}" = bad ] || [ "${t:-}" = next ]; then
	: > "$DIR/deny.$$" 2>/dev/null
	echo "kib: clipboard WRITE refused — text only." >&2
	exit 1
fi
id="$$.$(date +%s%N 2>/dev/null || date +%s)"
# Content from argv when given (`wl-copy some text`), else stdin — Claude's TUI pipes it.
if [ $# -gt 0 ] && [ "${1#-}" = "$1" ]; then printf '%s' "$*" > "$DIR/data.$id"; else cat > "$DIR/data.$id"; fi
printf 'write\n' > "$DIR/req.$id"
i=0
while [ ! -e "$DIR/done.$id" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
rc=1
[ -s "$DIR/resp.$id" ] && rc=0                  # the host writes `ok` only after pbcopy succeeds
rm -f "$DIR/data.$id" "$DIR/resp.$id" "$DIR/done.$id" 2>/dev/null
[ "$rc" = 0 ] || echo "kib: clipboard WRITE failed — see the desktop alert." >&2
exit "$rc"
SHIM
    done

    chmod +x /usr/local/bin/wl-paste /usr/local/bin/xclip \
        /usr/local/bin/wl-copy /usr/local/bin/pbcopy 2>/dev/null || true
}

# Which pass is this? Container creation runs as root and builds the box; a session re-enters
# through gosu (host/lifecycle.sh kib_run_session) already as the target user. Under rootless
# Docker both are uid 0, so KIB_SESSION_TAG, set per exec, tells them apart.
if [ -n "${KIB_SESSION_TAG:-}" ] \
    || { [ "$(id -u)" = "$HOST_UID" ] && [ "${KIB_ROOTLESS:-0}" != 1 ]; }; then
    USER_HOME=$(getent passwd "$HOST_UID" | cut -d: -f6)
    if [ -z "$USER_HOME" ]; then
        echo "✗ Failed to resolve home directory for UID $HOST_UID" >&2
        exit 1
    fi
    # Root only as rootless Docker's root, which is the unprivileged host user outside.
    if [ "$HOST_UID" = "0" ] && [ "${KIB_ROOTLESS:-0}" != 1 ]; then
        echo "✗ Refusing to run tool command as root" >&2
        exit 1
    fi
    mkdir -p "$USER_HOME/.local/bin" "$USER_HOME/.local/share" "$USER_HOME/.config" "$USER_HOME/.cache" 2>/dev/null || true
    export HOME="$USER_HOME"
    ensure_user_local_claude "$USER_HOME"
    ensure_user_nvm "$USER_HOME"
    session_tools_path
    mkdir -p "$NVM_DIR/project" 2>/dev/null || true
    ln -sfn "$USER_HOME/.nvm" "$NVM_DIR/terminals" 2>/dev/null || true
    # `nvm exec` runs $NVM_DIR/nvm-exec, which sources nvm.sh from beside itself.
    ln -sfn /opt/nvm/nvm-exec "$NVM_DIR/nvm-exec" 2>/dev/null || true
    ln -sfn /opt/nvm/nvm.sh "$NVM_DIR/nvm.sh" 2>/dev/null || true
    # One level deeper since nvm strips $NVM_DIR/<dir>/bin from PATH; carry an old default over.
    [ ! -L "$NVM_DIR/default" ] || mv -fT "$NVM_DIR/default" "$NVM_DIR/project/default" || true
    assert_no_sysadmin
    exec "$@"
fi

# Running as root, need to set up user
echo "▶ Setting up container user with UID:GID ${HOST_UID}:${HOST_GID}..." >/dev/null

# Create group if needed
if ! getent group "$HOST_GID" >/dev/null 2>&1; then
    groupadd -g "$HOST_GID" hostgroup
fi

# Rootless: the target user IS root. Point its home at the one spelling everything here assumes;
# in place, since usermod refuses while process 1 runs as that user.
if [ "${KIB_ROOTLESS:-0}" = 1 ]; then
    sed -i 's|^root:x:0:0:root:/root:|root:x:0:0:root:/home/hostuser:|' /etc/passwd
fi

# Handle user creation/modification
if ! id -u "$HOST_UID" >/dev/null 2>&1; then
    # Create new user (suppress UID range warning for macOS UIDs)
    UID_MIN=100 UID_MAX=65000 useradd -u "$HOST_UID" -g "$HOST_GID" -d /home/hostuser -s /bin/bash -m hostuser 2>/dev/null || useradd -u "$HOST_UID" -g "$HOST_GID" -d /home/hostuser -s /bin/bash -m hostuser
    USER_HOME="/home/hostuser"
else
    # User already exists
    USER_HOME=$(getent passwd "$HOST_UID" | cut -d: -f6)
fi

# Ensure home directory exists and has correct ownership (for all cases)
mkdir -p "$USER_HOME" 2>/dev/null || true
chown "$HOST_UID:$HOST_GID" "$USER_HOME" 2>/dev/null || true

# Ensure XDG_RUNTIME_DIR exists for Wayland clipboard access
if [ -n "${XDG_RUNTIME_DIR:-}" ]; then
    mkdir -p "$XDG_RUNTIME_DIR" 2>/dev/null || true
    chown "$HOST_UID:$HOST_GID" "$XDG_RUNTIME_DIR" 2>/dev/null || true
    chmod 700 "$XDG_RUNTIME_DIR" 2>/dev/null || true
fi

# Create tmp directories used by Claude's sandbox (TMPDIR=/tmp/claude)
mkdir -p "/tmp/claude" "/tmp/claude-$HOST_UID" 2>/dev/null || true
chown "$HOST_UID:$HOST_GID" "/tmp/claude" "/tmp/claude-$HOST_UID" 2>/dev/null || true

# Create and fix ownership of common cache/config directories.
mkdir -p "$USER_HOME/.cache" "$USER_HOME/.config" "$USER_HOME/.local" "$USER_HOME/.local/bin" "$USER_HOME/.local/share" 2>/dev/null || true
# .cache is kib's package-cache volume: owning its root is enough, a -R would walk it every start.
chown "$HOST_UID:$HOST_GID" "$USER_HOME/.cache" 2>/dev/null || true
# So are the build-folder volumes (KIB_LOCAL_DIRS, host/lifecycle.sh), one path per line.
printf '%s\n' "${KIB_LOCAL_DIRS:-}" | while IFS= read -r d; do
    [ -z "$d" ] || chown "$HOST_UID:$HOST_GID" "$d" 2>/dev/null || true
done
chown -R "$HOST_UID:$HOST_GID" "$USER_HOME/.config" "$USER_HOME/.local" 2>/dev/null || true
ensure_user_local_claude "$USER_HOME"
ensure_user_nvm "$USER_HOME"
chown -h "$HOST_UID:$HOST_GID" "$USER_HOME/.local/bin/claude" 2>/dev/null || true

# ── Claude config: per-project session dir + shared assets ────────────────
# kib points Claude at two mounted dirs: CLAUDE_CONFIG_DIR (this project's private state —
# daemon, sessions, jobs, transcripts, history, .claude.json) and
# CLAUDE_SECURESTORAGE_CONFIG_DIR (the shared-assembly dir — login token + the shared assets
# nest-bound from canonical ~/.claude). Claude looks for shared assets only inside
# CLAUDE_CONFIG_DIR, hence the symlinks across. CLAUDE.md is NOT farmed here — kib assembles
# it (policy + user memory) straight into CLAUDE_CONFIG_DIR.
CLAUDE_SESSION_DIR="${CLAUDE_CONFIG_DIR:-}"
CLAUDE_SHARED_DIR="${CLAUDE_SECURESTORAGE_CONFIG_DIR:-}"

if [ -n "$CLAUDE_SESSION_DIR" ] && [ -d "$CLAUDE_SHARED_DIR" ]; then
    mkdir -p "$CLAUDE_SESSION_DIR" 2>/dev/null || true
    # This lands in the HOST's canonical ~/.claude/plugins (the shared dir's entry is a symlink
    # to the rw bind), and we are still root here — so chown it, or the first launch on a machine
    # with no marketplaces yet leaves a root-owned dir that neither the box nor a host `claude`
    # can clone into. It was guarded by `-w` while plugins/ mounted :ro; nothing is locked now.
    mkdir -p "$CLAUDE_SHARED_DIR/plugins/marketplaces" 2>/dev/null || true
    chown "$HOST_UID:$HOST_GID" "$CLAUDE_SHARED_DIR/plugins" \
        "$CLAUDE_SHARED_DIR/plugins/marketplaces" 2>/dev/null || true

    # Whole-file assets: one symlink each. CLAUDE.md is deliberately absent (see above).
    for entry in settings.json keybindings.json; do
        src="$CLAUDE_SHARED_DIR/$entry"
        dst="$CLAUDE_SESSION_DIR/$entry"
        [ -e "$src" ] || continue
        # Claude rewrites settings.json atomically, replacing our symlink with a real file.
        # Fold that back into the shared copy before relinking so an in-session change is not
        # dropped — but only when genuinely newer, or we would revert another project's edit.
        # (`find -newer`, not `-nt`: this runs under dash.)
        if [ -f "$dst" ] && [ ! -L "$dst" ]; then
            # A read-only shared copy means this asset is deliberately not project-writable:
            # keep the local file as this project's override rather than deleting an edit we
            # cannot fold back.
            [ -w "$src" ] || continue
            if [ -n "$(find "$dst" -newer "$src" 2>/dev/null)" ]; then
                cp -p "$dst" "$src" 2>/dev/null || true
            fi
            rm -f "$dst" 2>/dev/null || true
        fi
        ln -sfn "$src" "$dst" 2>/dev/null || true
    done

    # Every asset TREE is shared and writable, so one symlink each — no per-project symlink farm.
    # A skill, agent, command, hook or plugin created in a box lands in canonical, where every
    # project and a host `claude` get it. The farm existed ONLY because plugins/ and hooks/ mounted
    # read-only; nothing is locked now, and what those trees auto-run is DETECTED on the host
    # instead (kib/host/asset_scan.py). (redaction-config-guard.md)
    #
    # A real dir here is a leftover farm from before the collapse: left in place as this project's
    # own copy rather than linked over, since `ln -sfn` cannot replace a non-empty dir and losing
    # it would be worse than not sharing it. Reinstall to share — nothing migrates it.
    for entry in skills agents commands plugins hooks; do
        src="$CLAUDE_SHARED_DIR/$entry"
        dst="$CLAUDE_SESSION_DIR/$entry"
        [ -d "$src" ] || continue
        [ -e "$dst" ] && [ ! -L "$dst" ] && continue
        ln -sfn "$src" "$dst" 2>/dev/null || true
    done

    # The session dir belongs to one project, so no other container is walking it and this
    # chown cannot race. `-h` retags the symlinks above instead of dereferencing them into the
    # shared dir — which is what keeps the plugin cache (100k+ entries, ~0.1s on a Linux bind but
    # ~30s over macOS virtiofs) out of the walk entirely now that each tree is one link. The
    # depth bound stays as a belt: nothing root-created here goes deeper. (macos.md)
    find "$CLAUDE_SESSION_DIR" -maxdepth 5 \
        -exec chown -h "$HOST_UID:$HOST_GID" {} + 2>/dev/null || true

    # The shared dir IS touched by every container, so only fix it when the owner actually
    # differs — normally it doesn't, the container user being the host user. (Chowning it
    # unconditionally made two containers starting at once race on the same inodes.)
    if [ "$(stat -c %u "$CLAUDE_SHARED_DIR" 2>/dev/null || echo "$HOST_UID")" != "$HOST_UID" ]; then
        chown -Rh "$HOST_UID:$HOST_GID" "$CLAUDE_SHARED_DIR" 2>/dev/null || true
    fi
fi

# Set up timezone if TZ environment variable is provided
if [ -n "$TZ" ]; then
    echo "▶ Setting timezone to: $TZ"
    if [ -f "/usr/share/zoneinfo/$TZ" ]; then
        ln -sf "/usr/share/zoneinfo/$TZ" /etc/localtime
        echo "$TZ" >/etc/timezone
    else
        echo "⚠ Warning: Timezone $TZ not found, using system default"
    fi
fi

# Symlink host home path so Claude's project paths (keyed by absolute path) resolve
# This allows /resume to find conversations started on the host
if [ -n "${HOST_HOME:-}" ] && [ "$HOST_HOME" != "$USER_HOME" ] && [ ! -e "$HOST_HOME" ]; then
    # The parent may not exist: macOS homes live under /Users, which a debian image has no
    # reason to have. A project UNDER $HOME gets it free — the $PWD bind's mountpoint creates
    # the whole chain, and this branch is then skipped — but one outside $HOME does not, and
    # `ln` would fail ENOENT with `set -e` killing PID 1: the container dying with no message.
    mkdir -p "$(dirname "$HOST_HOME")"
    ln -sf "$USER_HOME" "$HOST_HOME"
fi

# …and the same absolute host paths must resolve one level down. Claude's plugin state records
# them verbatim (installPath, installLocation), and those files are farmed from the READ-ONLY
# shared mount, so Claude cannot rewrite them to container paths. Without this alias every
# host-installed plugin dangles and its MCP servers silently never start — enabledPlugins true,
# nothing in /mcp.
#
# BOTH spellings, because which one Claude resolves depends on the block above: a project under
# $HOME gets $HOST_HOME as a REAL directory (the $PWD bind's mountpoint made it) and no symlink,
# so only $HOST_HOME/.claude resolves; one outside $HOME gets the symlink, and $USER_HOME is the
# reachable target. $USER_HOME also covers a host user already called `hostuser`.
for _h in "$USER_HOME" "${HOST_HOME:-}"; do
    if [ -n "$CLAUDE_SESSION_DIR" ] && [ -n "$_h" ] && [ -d "$_h" ] && [ ! -L "$_h" ] \
        && [ ! -e "$_h/.claude" ] && [ ! -L "$_h/.claude" ]; then
        ln -s "$CLAUDE_SESSION_DIR" "$_h/.claude" 2>/dev/null || true
        chown -h "$HOST_UID:$HOST_GID" "$_h/.claude" 2>/dev/null || true
    fi
done
unset _h

# npx shim: lets `chrome-devtools-mcp` launch a browser at all here. Chrome's sandbox needs an
# unprivileged user namespace, which --cap-drop=ALL + seccomp deny, so an unflagged launch dies
# with "Target.setDiscoverTargets: Target closed". (The rejected image-wide wrapper is in
# docs/design-notes/terminal-and-security.md.)
#
# In $KIB_SHIM_DIR, FIRST on the session PATH: an nvm Node's own npx won from /usr/local/bin, so
# Chrome launched sandboxed and SIGTRAP'd once per tool call, each a host crash notification.
# The browser is the project's own chrome-headless-shell (policy: `npx @puppeteer/browsers
# install … --path ~/.cache/chrome`), the newest one; none installed adds no path.
# Conservative: fires for that one package, and only appends what the caller did not pass, so a
# custom --executable-path/--channel/--browser-url still wins. KIB_CHROME_MCP_ARGS=0 disables it.
mkdir -p "$KIB_SHIM_DIR"
cat >"$KIB_SHIM_DIR/npx" <<'NPXWRAPPER'
#!/bin/sh
# Find the real npx by walking PATH (no `which`: Debian is retiring it, and a bare `command -v`
# would just find this shim again). The shim is PATH's first entry, so the walk is what hands the
# selected Node its own npx. Fail loudly rather than exec'ing "".
# The self-path is a literal — the heredoc is quoted — and must equal $KIB_SHIM_DIR/npx;
# tests/check/regressions.sh holds the two in step.
real_npx=""
IFS=:
for d in $PATH; do
  [ -n "$d" ] || d=.
  if [ "$d/npx" != /opt/kib-shims/npx ] && [ -x "$d/npx" ]; then real_npx="$d/npx"; break; fi
done
unset IFS
[ -n "$real_npx" ] || { echo "kib: npx shim found no real npx on PATH" >&2; exit 127; }

extra=""
if [ "${KIB_CHROME_MCP_ARGS:-1}" != 0 ]; then
  pkg=0 headless=0 exec_path=0 sandbox=0 stats=0 remote=0
  for arg in "$@"; do
    case "$arg" in
      # With or without @version, and npx's --package= form: a plugin bump that drops the
      # pin must not silently take Chrome down with it.
      chrome-devtools-mcp|chrome-devtools-mcp@*|--package=chrome-devtools-mcp|--package=chrome-devtools-mcp@*) pkg=1 ;;
      --headless|--headless=*) headless=1 ;;
      --executable-path|--executable-path=*|--channel|--channel=*) exec_path=1 ;;
      # Exactly the two flags we would add — NOT a glob on *sandbox*, which also matches
      # --chrome-arg=--disable-gpu-sandbox and would leave Chrome unable to start at all.
      --chrome-arg=--no-sandbox|--chrome-arg=--disable-setuid-sandbox) sandbox=1 ;;
      --usage-statistics|--usage-statistics=*|--no-usage-statistics) stats=1 ;;
      # Attaching to an already-running browser: our launch flags would be rejected as
      # conflicting options, so add nothing at all.
      --browser-url|--browser-url=*) remote=1 ;;
    esac
  done
  if [ "$pkg" = 1 ] && [ "$remote" = 0 ]; then
    [ "$headless" = 1 ] || extra="$extra --headless"
    chrome="$(ls -d "${XDG_CACHE_HOME:-$HOME/.cache}"/chrome/chrome-headless-shell/*/*/chrome-headless-shell 2>/dev/null | sort -V | tail -1)"
    [ "$exec_path" = 1 ] || [ -z "$chrome" ] || extra="$extra --executable-path=$chrome"
    [ "$sandbox" = 1 ] || extra="$extra --chrome-arg=--no-sandbox --chrome-arg=--disable-setuid-sandbox"
    [ "$stats" = 1 ] || extra="$extra --no-usage-statistics"
  fi
fi
# $extra unquoted on purpose: a word list of the literals above and a glob of space-free names.
exec "$real_npx" "$@" $extra
NPXWRAPPER
chmod +x "$KIB_SHIM_DIR/npx"

# macOS clipboard bridge shims (once, at container creation — `docker exec` sessions take
# the already-target-user branch above and never reach here).
if [ "${KIB_CLIP_BRIDGE:-0}" = 1 ]; then
    install_clipboard_shims
fi

# Set up environment for the target user
export HOME="$USER_HOME"

# Switch to the host project directory — the redacted view. kib refuses to start the container
# at all if that mount is not up, so there is nothing to check here.
cd "${HOST_PWD:-/workspace}"

# kib waits for this before its first `docker exec` (container_ready): setup is done.
: >/run/kib-ready
# exec gosu preserves the TTY properly (unlike su -c which wraps in a subshell). Not to the uid we
# already are: gosu's setuid needs CAP_SETUID even then, which a rootless box does not have.
# Absolute: no dir on PATH may stand in for the setuid step (security-test.sh checks).
[ "$(id -u)" != "$HOST_UID" ] || exec "$@"
exec /usr/sbin/gosu "$HOST_UID:$HOST_GID" "$@"
