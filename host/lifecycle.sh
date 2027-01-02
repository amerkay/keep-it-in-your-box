#!/usr/bin/env bash
# Container lifecycle: identity, locks, create-or-attach, readiness, teardown, and the
# `docker exec` that becomes this terminal's session.
#
# ONE long-lived container per project, every terminal attached by `docker exec`. Claude's own
# concurrent-session arbitration (pid registry + daemon.lock) assumes the sessions share a PID
# namespace and a /tmp — true for two terminals, false for two containers — so giving it one
# container makes it see exactly what it sees on the host and arbitrate for itself.
# (docs/design-notes/container-lifecycle.md)
#
# Reads:  KIB_ROOT IMAGE_NAME VERB and the globals host/config.sh sets
# Writes: PROJ_HASH CNAME VIEW_STATE VIEW_MNT PATTERNS_STATE PROJECT_RULES
#         RESOLV_STATE CLIP_STATE CLIP_HOST SLEEP_STATE SLEEP_STATE_CPATH POWER_STATE
#         CRED_WITNESS SESSION_CDIR SHARED_CDIR SHARED_ASSET_CDIR
#         TRANSCRIPTS_CPATH BROKER_CNAME BROKER_NET BROKER_DIR BROKER_OUT
#         BROKER_HASH BROKER_ENABLED REDACTION_ARGS ARGS
#         SLEEP_GUARD_PID SESSION_TAG EPH_ROOT
# shellcheck disable=SC2034  # most of the above are consumed in the other host units

# ── Identity ─────────────────────────────────────────────────────
# Stable per project: hash $PWD so same-basename projects do not collide. Paths derive from the
# hash rather than mktemp so ANY kib process can address them, not just the creator.
kib_identity() {
    PROJ_HASH="$(hash8 "$PWD")"
    CNAME="kib-$(basename "$PWD" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/-/g' | cut -c1-40)-$PROJ_HASH"
    PKG_CACHE="$CNAME-cache" # before the scratch suffix: an ephemeral session shares it

    if [ "${KIB_FORCE_NEW_SESSION:-0}" = "1" ]; then
        # Clean slate: its own container and config dirs, so its daemon cannot collide with
        # the project's. Discarded on exit, merge-out disabled.
        EPH_ROOT="$PROJ_STATE/$SLUG.ephemeral.$$"
        SESSION_BASE="$EPH_ROOT/session"
        SHARED_BASE="$EPH_ROOT/shared"
        CNAME="$CNAME-eph-$$"
        EPHEMERAL=1
        # Its own scratch dirs: sharing the project's would have this session's startup sweep
        # and its exit both tear down the real container's live view, unmasking files.
        SCRATCH_SUFFIX=".eph.$$"
    fi

    # The redaction view: its process's files (.pid .addr .log) and staged rules, host-only;
    # and where it is mounted for the box, in the VM.
    VIEW_STATE="$KIB_HOST_ONLY/views/${SLUG}${SCRATCH_SUFFIX}"
    PATTERNS_STATE="$VIEW_STATE.patterns"
    PROJECT_RULES="$KIB_HOST_ONLY/views/$SLUG" # no scratch suffix: a clean slate compares with it too
    VIEW_MNT="/mnt/kib/${PROJ_HASH}${SCRATCH_SUFFIX}"
    # No VM: the view mounts itself here. Not under ~/.local/share: home backups walk into it.
    ! engine_native || VIEW_MNT="${XDG_RUNTIME_DIR:-$KIB_HOST_ONLY}/kib-views/${SLUG}${SCRATCH_SUFFIX}"
    # Per-container files.
    local st="$STATE_DIR/${SLUG}${SCRATCH_SUFFIX}"
    RESOLV_STATE="$st.resolv"
    CLIP_STATE="$st.clip"
    CLIP_HOST="$st.clip" # the bridge's pidfile and staging dir
    # The sleep guard's marker tree: written by the in-box hook, read by host/sleep-guard.sh.
    # Host-side state like the rest here, NOT under a bind the session already owns — but this
    # one is bind-mounted rw (the hook has to write it), so the guard only ever tests EXISTENCE
    # of a marker, never reads content. (sleep-guard.md)
    SLEEP_STATE="$st.sleep"
    # The laptop's power state: written by the sleep guard, mounted :ro for the box.
    POWER_STATE="$st.power"
    # Written at creation when the box got the REAL credential. A host-side FILE, not a shell
    # variable: the last terminal out often merely ATTACHED and never ran stage_credential, so
    # a per-process flag would skip merge_out_credential and leave canonical holding a token
    # the box has already rotated away — which logs the account out.
    CRED_WITNESS="$st.credfallback"
    # This project's own `kib --rc` login: host-only, beside the witness, never canonical.
    RC_CRED="$st.rc-credentials.json"

    # Always defined so teardown/attach can reference them unconditionally. The network name
    # maps the ephemeral suffix's dots to dashes to stay inside docker's charset.
    BROKER_CNAME="${CNAME}-broker"
    BROKER_NET="kib-broker-net-${PROJ_HASH}$(printf '%s' "$SCRATCH_SUFFIX" | tr '.' '-')"
    BROKER_DIR="$st.broker"
    BROKER_OUT="$st.broker-out"
    BROKER_HASH="$BROKER_DIR/hash"
    BROKER_ENABLED=0

    # prepare_redaction fills this with the bind of the VM's mount of the view over $PWD. The seam
    # is deliberate: redaction.sh stays the only file that knows how the view is served.
    REDACTION_ARGS=()
}

# Container-side paths. The two dir mounts, then the flat ones for the binds that would
# otherwise nest inside them (see bind_via_link).
#
# The session dir is mounted at the HOST user's OWN ~/.claude path — /home/kay/.claude,
# /Users/veronica/.claude — never a fixed /home/hostuser spelling. Claude records plugin paths
# absolute (installLocation, installPath) and now VALIDATES them against the running config
# dir, so a box whose config dir is spelled differently refuses the state canonical hands it
# ("corrupted installLocation … expected a path inside …"). Same spelling both sides means
# there is nothing to translate, and no per-field rewrite to keep in step with upstream.
SESSION_CDIR="${HOME%/}/.claude"
# …except for a project INSIDE canonical's own store, where that would nest the $PWD bind in
# this one and abort the whole `docker run` on Docker Desktop (macos.md). Rare; step aside.
case "$PWD/" in "$SESSION_CDIR"/*) SESSION_CDIR=/home/hostuser/.claude-session ;; esac
SHARED_CDIR=/home/hostuser/.claude-shared
SHARED_ASSET_CDIR=/run/kib/shared
TRANSCRIPTS_CPATH=/run/kib/transcripts
PLACEHOLDER_CRED_CPATH=/run/kib/placeholder-cred
# A SIBLING of the binds above, never nested inside one — Docker Desktop aborts the whole
# `docker run` on a bind whose destination sits inside another's. (macos.md)
SLEEP_STATE_CPATH=/run/kib/sleep
POWER_STATE_CPATH=/run/kib/power

container_running() { [ -n "$(docker ps -q -f "name=^${CNAME}$" 2>/dev/null)" ]; }
broker_running() { [ -n "$(docker ps -q -f "name=^${BROKER_CNAME}$" 2>/dev/null)" ]; }

# ── Nested binds are refused — mount flat, link into place ───────────────────
# A bind whose destination sits INSIDE another bind aborts the whole `docker run` on Docker
# Desktop: runc resolves the mountpoint through the parent, lands on the engine VM's
# /run/host_virtiofs view of it, finds a path outside the container rootfs and errors. The
# check runs after resolution either way, so pre-creating the mountpoint does not help.
# Mount at a flat path instead and leave a symlink to it in the parent bind's HOST-side dir:
# dangling on the host (kib scratch — nothing reads it there), resolved in the container.
bind_via_link() { # <host src> <flat container dest> <link path in the parent's host dir> [:ro]
    local src="$1" dest="$2" link="$3" opts="${4:-}"
    # An older kib left docker's own mountpoint here, ROOT-owned; unlinking it needs only the
    # parent's write bit, which we have.
    if [ ! -L "$link" ]; then
        rm -rf "$link" 2>/dev/null || true
    fi
    mkdir -p "$(dirname "$link")" 2>/dev/null || true
    ln -sfn "$dest" "$link" 2>/dev/null \
        || warn "could not link $link -> $dest; it will be missing inside the box."
    ARGS+=(-v "$src:$dest$opts")
}

# One shared asset dir into the box, or a stale link dropped. `if`, not `[ … ] && ARGS+=`: a
# false test on a caller's final iteration would make its whole loop exit 1, which under
# `set -e` kills kib before the container starts.
_bind_shared_asset() { # <asset name> <mount opts>
    if [ -e "$CLAUDE_HOME/$1" ]; then
        bind_via_link "$CLAUDE_HOME/$1" "$SHARED_ASSET_CDIR/$1" "$SHARED_BASE/$1" "$2"
    elif [ -L "$SHARED_BASE/$1" ]; then
        # Gone from canonical since the last launch — drop our link rather than dangle.
        rm -f "$SHARED_BASE/$1" 2>/dev/null || true
    fi
}

# One open tier: host/config.sh has the why. All five mount WRITABLE, so an install or an authored
# skill lands in canonical exactly as it would on the host, and the entrypoint needs only one
# symlink each. What they AUTO-run is detected at teardown (validate_shared_assets), never merely an
# executable file: that rule was tried and thrown away.
bind_shared_assets() {
    local _entry
    for _entry in ${KIB_ASSETS_OPEN:-}; do
        # A session on ~/.claude has its config dir elsewhere (SESSION_CDIR), so Claude finds the
        # shared plugin records' paths invalid and may drop them for every project. Private there.
        if [ "$_entry" = plugins ] && in_claude_home; then
            [ ! -L "$SHARED_BASE/plugins" ] || rm -f "$SHARED_BASE/plugins"
            mkdir -p "$SHARED_BASE/plugins"
            continue
        fi
        # Always present, so the entrypoint has something to symlink: with no dir there is
        # nowhere in the box for `/agents`, skill authoring or `/plugin install` to land.
        mkdir -p "$CLAUDE_HOME/$_entry" 2>/dev/null || true
        _bind_shared_asset "$_entry" ""
    done
}

# The entrypoint touches this as its last root step, just before it execs `sleep infinity`: an
# exec any sooner lands mid-setup (no home dir yet, a chown walking the tree under us). Not
# `docker top`, which gVisor cannot answer.
container_ready() { docker exec "$CNAME" test -e /run/kib-ready 2>/dev/null; }

# Ready, or gone — either way there is no point waiting longer. The caller decides which.
_container_ready_or_gone() { container_ready || ! container_running; }

wait_for_container_ready() {
    wait_until 600 0.1 _container_ready_or_gone # ≤60s; a cold entrypoint is ~1s
    container_ready && return 0
    if container_running; then
        echo "❌ kib: the project container never finished starting up (60s)." >&2
    else
        echo "❌ kib: the project container exited during startup. Logs:" >&2
    fi
    docker logs "$CNAME" 2>&1 | tail -20 | sed 's/^/   /' >&2 || true
    # Leave nothing half-started behind: a running-but-never-ready container would make
    # every later kib attach to it and hit this same timeout.
    teardown_container
    exit 1
}

teardown_container() {
    docker stop -t 5 "$CNAME" >/dev/null 2>&1 || true
    # Explicit, because the container is NOT created with --rm: a container that dies during
    # startup has to survive long enough for `docker logs` to report why. With --rm the engine
    # reaped it first and the only diagnostic was "No such container". Every cold start calls
    # this before `docker run`, so a stopped leftover never blocks the name.
    docker rm -f "$CNAME" >/dev/null 2>&1 || true

    # After the container, so nothing holds the view's mount when it goes.
    teardown_redaction
    stop_clipboard_bridge

    # After the main container is stopped, so its network has no endpoint and `network rm`
    # succeeds.
    stop_broker
}

start_container() {
    # Stages the rule file and pushes the mount flags onto REDACTION_ARGS below.
    prepare_redaction
    # Must precede the mounts below, which bind its spool dir.
    start_clipboard_bridge

    # Must precede the ARGS below, which add its base-URL env and placeholder shadow.
    start_broker
    # Only when the broker is not shadowing a synthetic credential: copy the real one into the
    # shared-assembly DIR (never a single-file bind — rename footgun). Folded back on exit.
    stage_credential

    # --init: PID 1 is `sleep infinity`, which would never reap the zombies left behind by
    # exec'd sessions. Docker's init does.
    ARGS=(
        --init
        --name "$CNAME"
        # gVisor: the box's syscalls meet its own kernel, not the VM's.
        --runtime="$GVISOR_RUNTIME"

        # This project's private state: daemon, sessions, jobs, and the three files assembled
        # from canonical (.claude.json, history.jsonl, CLAUDE.md). No other project mounts it.
        -v "$SESSION_BASE:$SESSION_CDIR"

        # Shared-assembly dir: a real host directory holding the credential (synthetic shadow,
        # or the real one copied in) and one symlink per shared asset (below). A real dir, so
        # Claude's atomic credential rename works.
        -v "$SHARED_BASE:$SHARED_CDIR"

        # The sleep guard's marker tree, rw: the in-box hook writes it, the host guard reads it.
        # rw is the whole point and is safe here because the guard only tests marker EXISTENCE —
        # it never opens one, so there is nothing for a planted symlink to redirect into.
        -v "$SLEEP_STATE:$SLEEP_STATE_CPATH"
        -v "$POWER_STATE:$POWER_STATE_CPATH:ro"

        # config (+ .claude.json) resolve to the per-project session dir; the credential store
        # to the shared-assembly dir.
        -e CLAUDE_CONFIG_DIR="$SESSION_CDIR"
        -e CLAUDE_SECURESTORAGE_CONFIG_DIR="$SHARED_CDIR"

        # Host UID/GID/HOME for runtime user creation. `docker exec` inherits these from the
        # container config, so attached sessions get them too.
        -e HOST_UID="$(box_uid)"
        -e HOST_GID="$(box_gid)"
        -e HOST_HOME="$HOME"
        -e HOST_PWD="$PWD"

        # Drop everything; the five the entrypoint needs for user setup + gosu are added back
        # below, and only where they are needed.
        --cap-drop=ALL

        # The image still ships setuid binaries (su, mount, passwd). Defence in
        # depth — the session's caps are already empty, so this closes a route, not a hole.
        --security-opt no-new-privileges

        # NOT here: no --cap-add=SYS_ADMIN, no --cap-add=SETPCAP, no --device /dev/fuse, and no
        # apparmor override. This container is capless at CREATION — a kernel fact — rather than
        # capless once a shell has dropped things, and it keeps docker-default's `deny mount,`.

        # Bridge network + Claude's own domain allowlist. --add-host so a dev server on the
        # host stays reachable. host/vm.sh swaps in Lima's host address.
        --add-host="host.docker.internal:${KIB_HOST_GATEWAY:-host-gateway}"

        -e DISABLE_TELEMETRY=1
        -e DISABLE_ERROR_REPORTING=1
    )

    if engine_rootless; then
        # The box is root here, which is this user outside: Claude's root check takes the
        # sanctioned IS_SANDBOX, and the five caps would land in CapEff, so none are added.
        ARGS+=(-e KIB_ROOTLESS=1 -e IS_SANDBOX=1)
    else
        # useradd + gosu into hostuser, inert at a non-root uid under no-new-privileges.
        ARGS+=(--cap-add=SETUID --cap-add=SETGID --cap-add=CHOWN --cap-add=DAC_OVERRIDE
            --cap-add=FOWNER)
    fi

    # The project comes in here and ONLY here: prepare_redaction binds the redacted view over
    # $PWD. There is no second, unredacted path to it: the VM never sees the raw project.
    ARGS+=(${REDACTION_ARGS[@]+"${REDACTION_ARGS[@]}"})

    # The sandbox rules, read-only at Claude's managed-policy path (host/config.sh has the why).
    add_policy_args

    # The clipboard bridge's spool; a no-op if it did not come up.
    add_clipboard_bridge_args

    # The VM's resolvers: Docker's embedded DNS is unreachable under gVisor.
    vm_resolv "$RESOLV_STATE"
    ARGS+=(-v "$RESOLV_STATE:/etc/resolv.conf:ro")
    # gVisor sees no inotify event for a host edit, so dev servers watch by polling.
    ARGS+=(-e CHOKIDAR_USEPOLLING=1 -e WATCHPACK_POLLING=true)

    # An empty template dir, so `git init`/`clone` create no .git/hooks at all. Git copies the
    # sample hooks from /usr/share/git-core/templates otherwise, and the guard rightly refuses
    # to let the box create a directory the host executes — which failed the whole clone. The
    # samples are all disabled examples, so nothing is lost. (redaction-config-guard.md)
    ARGS+=(-e GIT_TEMPLATE_DIR=)

    # Package caches outlive the container, per project: a shared one would let one box plant a
    # package another project's box installs. XDG tools (uv, pip, yarn, …) land here unasked.
    local c=/home/hostuser/.cache
    ARGS+=(-v "$PKG_CACHE:$c" -e XDG_CACHE_HOME="$c")
    # Both store names: pnpm ≤ 11 reads npm_config_, 12 reads pnpm_config_ (a repo pins either).
    ARGS+=(-e pnpm_config_store_dir="$c/pnpm-store" -e npm_config_store_dir="$c/pnpm-store")
    ARGS+=(-e npm_config_cache="$c/npm")
    # Python's caches would sit in every package folder: moved into the cache, not mounted.
    ARGS+=(-e PYTHONPYCACHEPREFIX="$c/pycache" -e MYPY_CACHE_DIR="$c/mypy"
        -e RUFF_CACHE_DIR="$c/ruff" -e PYTEST_ADDOPTS="-o cache_dir=$c/pytest")
    # Build and install folders live on volumes: off the view (installs are ×5 faster) and off
    # the host, built for Linux. Kept like the cache; one made mid-session is on the view until
    # the next container. The entrypoint gives each root to the user.
    local d vol dirs="" vols=""
    while IFS= read -r d; do
        vol="$CNAME-local-$(hash8 "$d")"
        ARGS+=(-v "$vol:$PWD/$d")
        dirs="$dirs$PWD/$d
"
        vols="$vols$vol
"
    done < <(local_dirs)
    # None found may be a failed look at the view, so that deletes nothing.
    [ -z "$vols" ] || drop_local_volumes "$vols"
    ARGS+=(-e KIB_LOCAL_DIRS="$dirs")

    local git_name git_email
    git_name="$(git config --global user.name 2>/dev/null || true)"
    git_email="$(git config --global user.email 2>/dev/null || true)"
    if [ -n "$git_name" ]; then
        ARGS+=(
            -e GIT_AUTHOR_NAME="$git_name"
            -e GIT_COMMITTER_NAME="$git_name"
            -e GIT_AUTHOR_EMAIL="$git_email"
            -e GIT_COMMITTER_EMAIL="$git_email"
        )
    fi

    # .git/hooks is NOT bound read-only here: $PWD is the view, and a bind over a subpath
    # of it would shadow the very layer doing the enforcing. The guard covers it — and covers
    # what the bind never could: nested repos, submodules, and repos created mid-session.

    # This project's transcripts, shared host<->box so --resume lists the same sessions on
    # both sides. Would nest inside the session mount, hence the link. The view is bound at the
    # project's host path, so Claude — which keys by its RESOLVED cwd — uses the same $SLUG
    # canonical does, and source and link agree.
    #
    # Drop OUR links first, exactly as the shared-asset farm does. $SESSION_BASE outlives the
    # container, so a link keyed by a name we no longer use is never reaped, and it reads to an
    # auditor as another project's transcripts. Only links INTO $TRANSCRIPTS_CPATH are ours; a
    # real dir is Claude's.
    for _t in "$SESSION_BASE"/projects/*; do
        [ -L "$_t" ] || continue
        [ "$(readlink "$_t" 2>/dev/null)" = "$TRANSCRIPTS_CPATH" ] || continue
        rm -f "$_t" 2>/dev/null || true
    done
    unset _t

    # A REAL directory here is a previous in-box session's transcripts that nothing ever tied to
    # canonical — an ephemeral session persists nothing, so it never gets the link below.
    # bind_via_link `rm -rf`s a non-symlink, so fold it out first or the relink destroys every
    # prior in-box session and `--resume` stops listing them.
    _bt_ok=1
    _bt="$SESSION_BASE/projects/$SLUG"
    if [ -d "$_bt" ] && [ ! -L "$_bt" ]; then
        _bt_this=0
        if [ "$EPHEMERAL" != 1 ] && mkdir -p "$CLAUDE_HOME/projects/$SLUG" 2>/dev/null; then
            for _f in "$_bt"/* "$_bt"/.[!.]*; do
                [ -e "$_f" ] || continue
                # -n: canonical wins a name clash. It is the copy both sides already share, and
                # a transcript is append-only, so the older duplicate is never the fuller one.
                mv -n "$_f" "$CLAUDE_HOME/projects/$SLUG/" 2>/dev/null || true
            done
            # Only an EMPTY dir may go: anything left means a move failed, and keeping the
            # data unlinked beats relinking over it.
            rmdir "$_bt" 2>/dev/null && _bt_this=1
        fi
        if [ "$_bt_this" != 1 ]; then
            _bt_ok=0 # it still blocks the link below
            # Not a failure for an ephemeral session: it persists nothing to canonical BY
            # DESIGN, so the fold is skipped rather than attempted.
            [ "$EPHEMERAL" = 1 ] || warn "could not fold this box's old transcripts at $_bt" \
                "into $CLAUDE_HOME/projects/$SLUG — leaving them in place, so --resume will" \
                "not show them on the host. Nothing was deleted."
        fi
    fi

    # Skipped for an ephemeral session — it must persist nothing to canonical. A link left
    # DANGLING would be worse than none: Claude cannot create its transcript dir over one,
    # which is why the sweep above drops ours whenever canonical has lost the directory.
    if [ "$_bt_ok" = 1 ] && [ "$EPHEMERAL" != 1 ] && [ -d "$TRANSCRIPTS_SRC" ]; then
        bind_via_link "$TRANSCRIPTS_SRC" "$TRANSCRIPTS_CPATH" \
            "$SESSION_BASE/projects/$SLUG"
    fi
    unset _bt _bt_ok _bt_this _f

    # settings.json / keybindings.json are deliberately NOT bound: stage_shared_settings puts
    # writable COPIES in $SHARED_BASE (already served by the dir mount above) and vets them
    # before they re-enter canonical. Binding canonical rw here — as this once did — let a
    # sandboxed session write the settings.json a HOST `claude` loads.

    bind_shared_assets

    # The one host→container route: -p 127.0.0.1:N:N per `kib --publish N`. Nothing by default,
    # and fixed here at creation — verify_publish_attach guards the attach path. (host/net.sh)
    add_publish_args

    # Broker wiring: -e ANTHROPIC_BASE_URL + the placeholder credential that SHADOWS the real
    # .credentials.json (copied into the shared-assembly dir, not mounted). Must follow
    # stage_credential, which clears that path. No-op unless the broker came up.
    add_broker_env_args
    # Tells the box (and security-test.sh) why there is no placeholder: `kib --rc`.
    if rc_mode; then ARGS+=(-e KIB_REMOTE_CONTROL=1); fi

    # The container just idles; the real work runs in `docker exec` sessions, so it survives
    # any one terminal closing. Created, networked, then started: gVisor wires NICs at start.
    docker create "${ARGS[@]}" "$IMAGE_NAME" sleep infinity >/dev/null \
        || die "could not create the project container."
    connect_broker_network
    if ! docker start "$CNAME" >/dev/null; then
        # A published port already bound on the host is the one failure here a user can act on,
        # and docker's own message is swallowed above.
        [ -n "${PUBLISH_LIST:-}" ] && die "failed to start the project container." \
            "It publishes $(printf '%s' "$PUBLISH_LIST" | tr ' ' ',') — if one of those is" \
            "already in use on the host, free it, or pick another:" \
            "    kib --publish=none,<port>        kib --publish=none"
        die "failed to start the project container."
    fi
}

# ── Session preparation ──────────────────────────────────────────
# Config dirs, the project lock, and the shared-config banner. Their CONTENTS are assembled
# fresh from canonical on the cold-start path only, never while a container is attached.
kib_prepare_session() {
    mkdir -p "$LOCK_DIR" && chmod 700 "$LOCK_DIR"
    mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"
    # Must exist before the container is created: docker would otherwise make the mountpoint
    # itself, ROOT-owned, and the hook (running as the host uid) could never write a marker.
    mkdir -p "$SLEEP_STATE" "$POWER_STATE" && chmod 700 "$SLEEP_STATE" "$POWER_STATE"
    # Fresh before SessionStart reads it: the guard's first publish comes after the box is up.
    host_power && printf '%s\n' "$HOST_POWER" >"$POWER_STATE/state"
    validate_shared_settings
    report_shared_asset_writes
    warn_host_claude

    if [ "$EPHEMERAL" = 1 ]; then
        # Reap it even if we bail out below (e.g. the broker fails): the real cleanup() trap
        # is not installed until just before the container starts.
        trap 'rm -rf "$EPH_ROOT"' EXIT
        echo "⚠️  KIB_FORCE_NEW_SESSION=1 — ephemeral session; no history, discarded on exit." >&2
    else
        # SHARED lock held for this terminal's lifetime — a reference count on the container,
        # not a mutex. It blocks only while a departing session holds it EXCLUSIVELY to tear
        # the container down, so we can never attach to a dying one. Never unlinked.
        exec 200>"$LOCK_FILE"
        lock_fd -w 60 -s 200 || die "timed out waiting for the project lock ($LOCK_FILE)."
    fi
    mkdir -p "$SESSION_BASE" && chmod 700 "$SESSION_BASE"
    mkdir -p "$SHARED_BASE" && chmod 700 "$SHARED_BASE" # holds the real credential when the broker is off
}

# ── Create or attach ─────────────────────────────────────────────
# The boot lock serialises this section: two terminals launched at the same instant must not
# both try to `docker run` the same container name.
kib_bring_up() {
    exec 201>"$BOOT_LOCK"
    lock_fd -x 201
    if container_running; then
        # Redaction rules are read once at creation and the container outlives any terminal,
        # so a second terminal must never silently run under stale — or absent — rules.
        verify_redaction_attach
        # Same hazard: never attach as if the token were brokered when it is not.
        verify_broker_attach
        verify_rc_attach # nor under the other credential mode (`kib --rc`)
        # Same again for the sandbox policy, which is also fixed at creation (warn-only).
        verify_policy_attach
        # And for published ports: a session attached without them looks exactly like a dev
        # server that failed to start, so refuse rather than let the user debug the wrong thing.
        verify_publish_attach
        # No shared-asset check here: every tree mounts writable, so there is no creation-time
        # mode an attaching session could silently disagree with.
        wait_for_container_ready # in case its creator died mid-startup
        # Re-pin the live session file (a concurrent session may have rewritten it wholesale).
        # Do NOT re-assemble — the running container is bound to these files.
        pin_global_config "$SESSION_BASE/.claude.json"
        echo "🔗 kib: attaching to this project's running container ($CNAME)." >&2
    else
        teardown_container # clear anything a crashed session left behind
        # Cold start only: refuse to launch into a repo whose git config the host would
        # execute. Nothing is running yet, so exiting here strands nothing.
        kib_audit_gate launch
        confirm_rules_since_last_session
        [ "$EPHEMERAL" = 1 ] || rescue_unsaved_session
        # Rebuild this project's config from canonical ~/.claude, then pin. Only here — never
        # while a container is attached to these bind-mounted files.
        assemble_session_dir
        mark_box_open
        pin_global_config "$SESSION_BASE/.claude.json"
        start_container
        wait_for_container_ready
    fi
    lock_fd -u 201
    exec 201>&-
}

# ── Exit path ────────────────────────────────────────────────────
kib_cleanup() {
    # Uninterruptible from here. A tty ^C signals the whole foreground process group, so mashing
    # it to quit Claude lands the later presses on kib itself, once `docker exec` has restored
    # cooked mode: bash enters this trap on the first and a second one kills it mid-`docker stop`,
    # stranding the main container, the redaction view and the broker. Ignore rather than trap —
    # SIG_IGN survives fork+exec, so every `docker` child below is covered too, and a handler that
    # `exit`s would abort this trap exactly like the default did. (container-lifecycle.md)
    trap '' INT HUP TERM
    local notes="${_KIB_NOTES:-}" last="" # the launch's notes, not teardown's own
    # A killed TUI leaves mouse reporting on and the cursor hidden; every mouse move types codes.
    [ ! -t 1 ] || printf '\033[?1000l\033[?1002l\033[?1003l\033[?1006l\033[?25h'

    kill "$SLEEP_GUARD_PID" "${SLEEP_PAUSE_PID:-}" 2>/dev/null || true

    if [ "$EPHEMERAL" = 1 ]; then
        teardown_container
        drop_local_volumes "" # its name dies with it, so no later launch would find them
        [ -n "${EPH_ROOT:-}" ] && rm -rf "$EPH_ROOT"
    else
        # Last terminal out? Drop the shared lock, then try to take it exclusively — which
        # only succeeds if no other kib holds it. While we do, a starting kib blocks on its
        # shared acquire, so it cannot attach to a container we are about to stop.
        exec 200>&-
        exec 202>"$LOCK_FILE"
        if lock_fd -n -x 202; then
            teardown_container # stop the container first: the session files go quiescent
            merge_out_session  # then fold this project's changes back to canonical
            mark_box_saved
            # …and say so if the repo grew something the host would run. `|| true` because
            # report mode returns the finding class, and this is the EXIT trap: a non-zero
            # here would overwrite the session's own exit status.
            kib_audit_gate teardown || true
            # Same question for the trees that load in every OTHER project: a skill, hook or
            # plugin this session wrote reaches them — and the host claude, unsandboxed — before
            # the next kib launch. Scoped to what changed since this launch's stamp.
            validate_shared_assets
            lock_fd -u 202
            last=1
        fi
        exec 202>&-
        # Unlocked, so a relaunch never waits on it; before vm_down, so the VM stays up.
        [ -z "$last" ] || disk_cleanup
    fi
    vm_down # after the containers are gone: the last kib out stops the VM

    # NO `tput reset` here or before the exec below: it wipes the terminal AND its scrollback,
    # erasing a short command's output the instant it exits. Claude's TUI manages its own
    # screen, as it does on the host, so kib leaves the terminal alone. Regression-guarded.
    [ -z "$notes" ] || printf '\n🛡️  kib: said before the session:\n%s' "$notes" >&2
}

# ── Run this terminal's session inside the project container ─────
# Re-entering through the entrypoint (rather than calling claude directly) reuses its
# "already the target user" branch, which sets HOME and PATH correctly.
kib_run_session() {
    # Stamps this terminal's processes so the sleep guard reads only the state that is ours —
    # without it, one working session makes every terminal's guard inhibit. The in-box hook
    # inherits this from the session's environ and names its marker dir after it.
    SESSION_TAG="kib-$$-$(date +%s)"

    # A `kill -9` fires neither Stop nor SessionEnd, so a previous run can leave markers behind.
    # The tag embeds pid+epoch and so never repeats, but clear ours anyway: a guard that starts
    # by trusting a directory it did not write is one stale `turn` away from pinning the machine
    # awake all night.
    # ${var:?} on BOTH halves: this is an `rm -rf`, and an unset SLEEP_STATE with an unset tag
    # expands to `/`. Fail the launch instead — there is nothing to clean if either is missing.
    rm -rf "${SLEEP_STATE:?}/${SESSION_TAG:?}" 2>/dev/null || true

    # 200>&- / 201>&-: the guard must not inherit our lock fds. A guard outliving kib would
    # keep holding the project's shared lock and stop the container from ever being torn down.
    "$KIB_ROOT/host/sleep-guard.sh" "$CNAME" "$SESSION_TAG" "$SLEEP_STATE" "$POWER_STATE" "$VERB" \
        200>&- 201>&- 205>&- &
    SLEEP_GUARD_PID=$!
    # gVisor on the host clock freezes a box's timeouts after a sleep unless it slept paused.
    # The VM's kernel counts host sleep, so its boxes need nothing. (sleep-guard.md)
    SLEEP_PAUSE_PID=""
    if engine_native; then
        if command -v gdbus >/dev/null 2>&1; then
            "$KIB_ROOT/host/sleep-pause.sh" "$CNAME" 200>&- 201>&- 205>&- &
            SLEEP_PAUSE_PID=$!
        else
            echo "⚠️  kib: no gdbus, so this box may freeze after the laptop sleeps." \
                "Install it (Debian/Ubuntu: libglib2.0-bin)." >&2
        fi
    fi

    trap kib_cleanup EXIT
    # Bash dies on SIGHUP (window closed) and SIGTERM *without* running the EXIT trap, which
    # orphans the sleep guard still holding an inhibitor and strands the container if this was
    # the last terminal. Route both through a normal exit so cleanup runs.
    # No INT here on purpose: a tty ^C already reaches the EXIT trap (it kills the foreground
    # child, and bash propagates), so an `exit 130` handler adds nothing — and while it is still
    # armed a second ^C fires it *inside* the trap and aborts teardown. kib_cleanup's `trap ''`
    # is what makes ^C-mashing safe. (container-lifecycle.md)
    trap 'exit 129' HUP
    trap 'exit 143' TERM

    # No `setpriv` here. The container never had SYS_ADMIN or SETPCAP to drop — the view is
    # served from the host — so `docker exec` handing a session the container's full cap set is
    # harmless: that set is the entrypoint's own add-backs (0xcb:
    # CHOWN/DAC_OVERRIDE/FOWNER/SETGID/SETUID), inert under no-new-privileges at a non-root uid.
    # security-test.sh asserts CapEff=0 and that SYS_ADMIN is absent from the bounding set.
    # No gosu under rootless: it would setuid to the root it already is, which needs CAP_SETUID.
    # Absolute, as root's exec must not resolve through PATH.
    local -a incmd=(/usr/local/bin/docker-entrypoint.sh "$@")
    engine_rootless || incmd=(/usr/sbin/gosu "$(box_uid):$(box_gid)" "${incmd[@]}")

    # Set on the *exec*, not the container, so the tag is per-terminal and works against a
    # container created before this existed. Claude's tools and subagents inherit it.
    echo >&2 # blank line separating kib's startup diagnostics from the app's own output
    docker exec -it \
        --workdir "$PWD" \
        -e COLUMNS="$(tput cols 2>/dev/null || echo 120)" \
        -e LINES="$(tput lines 2>/dev/null || echo 40)" \
        -e TERM="${TERM:-xterm-256color}" \
        -e KIB_SESSION_TAG="$SESSION_TAG" \
        "$CNAME" "${incmd[@]}"
}
