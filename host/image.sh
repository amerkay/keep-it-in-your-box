#!/usr/bin/env bash
# Image existence, version lookup, the background-rebuild prompt and one-time upgrade notices.
#
# Reads:  KIB_ROOT KIB_CONFIG KIB_NODE_CACHE KIB_NODE_CONF IMAGE_NAME KIB_VIEW BUILD_LOCK BUILD_LOG BUILD_PID
# Writes: nothing global

CLAUDE_DIST_URL="https://storage.googleapis.com/claude-code-dist-86c565f3-f756-42ad-8dfa-d59b1c096819/claude-code-releases/latest"

latest_claude_version() {
    curl -sf "$CLAUDE_DIST_URL" 2>/dev/null | tr -d '[:space:]' || true
}

# tools/build-image.sh, never a `docker build` of our own: it is the one path that takes
# BUILD_LOCK, and the first launch is exactly when a second one can collide — `kib build` in one
# terminal while a first `cc` runs in another gave two concurrent builds on the same tag. It
# also resolves CLAUDE_VERSION (a literal `latest` poisons Docker's layer cache forever) and
# writes BUILD_LOG. Its exit status is deliberately NOT trusted — it exits 0 on a
# non-interactive failure, and 1 on an interactive one, which under `set -e` would abort kib
# here and leave the `die` below (the message the user needs) unreachable. `|| true`, then
# re-inspect: the image either exists or it does not.
_built() { docker image inspect "$IMAGE_NAME" &>/dev/null && [ -x "$KIB_VIEW" ]; }
build_image_if_missing() {
    _built && return 0
    echo "🔨 Building Claude Code image (first time, please wait)..." >&2
    "$KIB_ROOT/tools/build-image.sh" || true
    _built || die "the image build did not produce $IMAGE_NAME and $KIB_VIEW — see $BUILD_LOG."
}

check_for_updates() {
    mkdir -p "$KIB_BUILD_DIR" 2>/dev/null || true
    # Never unlink build.lock (see host/core.sh). Test it in place instead; flock creates
    # the file if it is absent.
    if ! lock_fd -n "$BUILD_LOCK" true 2>/dev/null; then
        local running
        running="$(cat "$BUILD_PID" 2>/dev/null || true)"
        echo "🔨 Background image rebuild in progress... (log: $BUILD_LOG)" >&2
        [ -n "$running" ] && echo "   To cancel: kill -TERM -$running" >&2
        return 0
    fi

    echo "🔍 Checking for Claude Code updates..." >&2
    local installed latest
    # No `claude --version` fallback: the Dockerfile has written /etc/claude-code-version since
    # the second commit in this repo's history, and tools/build-image.sh is the only way an
    # image is produced — so an image without the file cannot exist. An empty answer here means
    # the `docker run` itself failed, and paying for a second failing container start to learn
    # that again only slowed the launch down. `${installed:-unknown}` already covers it.
    installed="$(docker run --rm --entrypoint="" "$IMAGE_NAME" cat /etc/claude-code-version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
    latest="$(latest_claude_version)"
    echo "   Installed: ${installed:-unknown}" >&2
    echo "   Latest:    ${latest:-unknown}" >&2

    if [ -z "$latest" ] || { [ -n "$installed" ] && [ "$installed" = "$latest" ]; }; then
        echo "   ✓ Up to date" >&2
        return 0
    fi

    echo "⬆️  Claude Code update available: $installed → $latest" >&2
    # `|| answer=""`: read exits 1 on EOF, which under `set -e` would kill a
    # non-interactive run (`kib claude -p '…' < /dev/null`) before the session started.
    local answer=""
    read -rp "Rebuild image in background? [y/N] " answer || answer=""
    [[ "$answer" =~ ^[Yy]$ ]] || return 0
    # Its own process group, so `kill -TERM -PGID` kills the whole build tree. `--background`
    # plus the redirect are belt-and-braces for the same thing: setsid leaves fd 1 on the
    # user's terminal, so without them the build streams its BuildKit UI over the session.
    # 200>&- 201>&- is LOAD-BEARING: a build outlives the session that started it, and an
    # inherited shared lock stops the last terminal out from taking it exclusively — teardown
    # is then skipped and the containers are stranded until the build ends.
    detach_pgrp "$KIB_ROOT/tools/build-image.sh" --background >/dev/null 2>&1 200>&- 201>&- 205>&-
    echo $! >"$BUILD_PID"
    disown
    echo "🔨 Starting background rebuild... (log: $BUILD_LOG)" >&2
    echo "   To cancel: kill -TERM -$(cat "$BUILD_PID")" >&2
}

# After the upgrade that removed `--node-version`, until its shared cache is deleted.
retire_node_cache() {
    local cache="${KIB_NODE_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/keep-it-in-your-box/node}"
    rm -f "${KIB_NODE_CONF:-${KIB_CONFIG%/*}/node-versions}"
    [ -d "$cache" ] || return 0
    echo "📦 kib: Node now installs per project: \`nvm install\` in the session; it persists." >&2
    docker image inspect -f '{{.Config.Env}}' "$IMAGE_NAME" 2>/dev/null | grep -q kib-nvm.sh \
        || echo "   This needs the new image: run \`kib build\` once, with no kib session open." >&2
    echo "   The old shared Node cache is unused. Once no kib session is open, free it with:" >&2
    echo "   rm -rf $cache" >&2
}
