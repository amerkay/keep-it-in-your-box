#!/usr/bin/env bash
# Credential broker: keep the real token OUT of the sandbox.
#
# Mounting ~/.claude/.credentials.json read-write into the agent would let a compromised
# session exfiltrate the account token under open egress (audit H3/H4, the widest hole).
# Instead a host-side sidecar holds it and the agent gets a base-URL env var pointing at the
# broker, a PLACEHOLDER token, and a synthetic .credentials.json shadowing the real one: it
# can *use* the API but never read the credential.
#
# THE LLM CREDENTIAL IS STATIC — a long-lived token from `kib broker login`, which runs
# `claude setup-token` in the IMAGE (never a host claude: there is never one, that is the point).
# Host-only at ~/.keep-it-in-your-box/claude-token, mounted READ-ONLY.
# Not .credentials.json; brokering that live file logged the account out. Never give the claude
# row a refresh path. (A USER route may declare `credential_kind: oauth`, which mints a
# short-lived access token inside the sidecar — that is a different credential and a different
# blast radius; the broker still never WRITES one. kib/broker/oauth.py.) The broker sits on its
# own bridge (the `kib-broker` alias) while the main container stays multi-homed, so host dev
# servers and the LAN stay reachable. (docs/design-notes/credential-broker.md)
#
# Reads:  KIB_ROOT KIB_CONFIG KIB_CFG_BROKER KIB_BROKER RC_FLAG (set by bin/kib)
#         CNAME BROKER_CNAME BROKER_NET BROKER_DIR BROKER_OUT BROKER_HASH IMAGE_NAME
#         SHARED_BASE SHARED_CDIR SESSION_BASE CLAUDE_HOME CRED_WITNESS
# Writes: KIB_DIR BROKER_TOKEN_FILE PROVIDERS_DIR BROKER_ENABLED ARGS
# shellcheck disable=SC2034  # BROKER_ENABLED is read across the boundary

# The broker's name in the box, a host entry (gVisor cannot reach Docker's DNS). Brokered
# base_url values embed it.
BROKER_ALIAS="kib-broker"

# Host-only token store, never bind-mounted into the agent — what governs the agent's
# credentials must live where the agent cannot read it. Derived from KIB_CONFIG, one
# definition of "the kib dir".
KIB_DIR="$(dirname "$KIB_CONFIG")"
BROKER_TOKEN_FILE="$KIB_DIR/claude-token"

# User-defined provider definitions (generic MCP brokering, no code change). Exported so every
# kib.broker invocation folds them onto the built-in presets. Host-only; also mounted :ro into
# the broker sidecar, which reads the same var.
PROVIDERS_DIR="$KIB_DIR/providers.d"
export KIB_PROVIDERS_DIR="$PROVIDERS_DIR"

# ON by default — keeping the real token out of the box is the point of the project, not
# something to have to find a config key for. Disable with `broker = off` or KIB_BROKER=0;
# then (or if there is no token and the login is declined) the real .credentials.json is
# exposed to the box instead — see start_broker's fallback.
broker_wanted() {
    case "${KIB_BROKER:-}" in 1) return 0 ;; 0) return 1 ;; esac
    # Enumerating the off spellings rather than testing `!= on` makes a deliberate
    # `broker = false` work while a typo (`broker = of`) fails closed onto the default.
    case "$KIB_CFG_BROKER" in off | 0 | no | false) return 1 ;; esac
    return 0
}

# -s, not -f: an empty file is not a token. The single "is the broker usable" predicate.
broker_has_token() { [ -s "$BROKER_TOKEN_FILE" ]; }

# ── Remote Control — `kib --rc` ──────────────────────────────────
# Remote Control refuses any ANTHROPIC_BASE_URL and any setup-token, so under --rc the claude row
# is not brokered: the box does its own /login. A separate login is a separate refresh chain, so
# it can never log the host out; it folds back to $RC_CRED, never to canonical. User routes stay
# brokered. Per project, remembered like --publish. (credential-broker.md)
KIB_RC_CONF="${KIB_RC_CONF:-${KIB_CONFIG%/*}/remote-control}"

# READ ONLY — rc_confirm pins, once the container is up: a refused attach must not flip the pin.
rc_resolve() {
    case "${RC_FLAG:-}" in
        '') RC_MODE="$(sticky_get "$KIB_RC_CONF" "$PWD")" ;;
        on | off) RC_MODE="$RC_FLAG" ;;
        *) die "--rc takes on or off, not '$RC_FLAG'." "e.g. kib --rc        kib --rc=off" ;;
    esac
}

rc_confirm() {
    if [ -n "${RC_FLAG:-}" ]; then sticky_set "$KIB_RC_CONF" "$PWD" "$RC_FLAG"; fi
    rc_mode || return 0
    echo "🔴 kib: Remote Control mode — this box holds its OWN claude.ai login, not brokered." >&2
    echo "   First time: /login in the session, then /rc. Revoke it at claude.ai → Settings →" >&2
    echo "   Account → \"Where you're logged in\". Back to the broker: kib --rc=off" >&2
}

rc_mode() { [ "${RC_MODE:-}" = on ]; }

# The ONE "does the broker serve this route" test, shared by both registry walks below.
_route_served() { # <id> <token basename>
    [ -s "$KIB_DIR/$2" ] && ! { [ "$1" = claude ] && rc_mode; }
}

# `id|delivery|credential_kind|token_basename` per line, from kib/broker/registry.py — the
# single source of truth, so a new provider is a row in Python and nothing here.
_broker_list_providers() {
    have_python || return 1
    kib_py broker.cli list-providers 2>/dev/null
}

# Why the registry refused a providers.d file, one `warn` per reason. Runs HOST-side, before
# anything starts: without it these diagnostics reach only the sidecar's stderr — a different
# container, whose log you have to already suspect to go looking at.
_broker_check_providers() {
    have_python || return 0
    local line
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        warn "broker: $line"
    done <<EOF
$(kib_py broker.cli check-providers 2>/dev/null)
EOF
}

# The agent-facing URL for one MCP route, from the registry. Empty for an LLM row (reached by
# env var) and for an unknown id. Never hardcode the port here — registry.py owns it.
_broker_route_url() {
    have_python || return 0
    kib_py broker.cli route-url "$1" "$BROKER_ALIAS" 2>/dev/null || true
}

# Every route the broker serves: the ids whose host credential file is non-empty, in registry
# order. The claude row is required for the broker to launch (see start_broker); user routes are
# additive and never block a launch.
broker_enabled_providers() {
    local id delivery kind basename ids=""
    while IFS='|' read -r id delivery kind basename; do
        [ -n "$id" ] || continue
        _route_served "$id" "$basename" && ids="${ids:+$ids }$id"
    done <<EOF
$(_broker_list_providers)
EOF
    printf '%s' "$ids"
}

# Fixed at container creation, like the redaction rules: a second terminal must never attach
# under a broker config that changed since the container started.
#
# The fingerprint (id|path|upstream per route) is what makes EDITING a def count too: hashing
# ids alone let a changed upstream leave the running sidecar serving the old one while a
# second terminal attached happily. More attach refusals after an edit — that is the point.
broker_config_hash() {
    local fp=""
    have_python && fp="$(kib_py broker.cli route-fingerprint 2>/dev/null)"
    hash8 "$(broker_enabled_providers)|$fp"
}

# Host-facing facts for one provider, from the registry. Sets KIB_BROKER_* in the CALLER's
# scope; non-zero if python3 is missing or the table cannot be read.
_broker_host_config() {
    have_python || return 1
    local out
    out="$(kib_py broker.cli host-config "${1:-claude}" 2>/dev/null)" || return 1
    [ -n "$out" ] || return 1
    eval "$out"
}

# config.json the broker reads: enabled providers + each token's in-broker path. Host-only,
# never mounted into the AGENT.
_write_broker_config() {
    mkdir -p "$BROKER_DIR" "$BROKER_OUT" && chmod 700 "$BROKER_DIR" "$BROKER_OUT"
    # Same source as broker_config_hash, so the config and the attach-hash cannot disagree.
    local id enabled_json="" token_json="" sep=""
    for id in $(broker_enabled_providers); do
        enabled_json="${enabled_json}${sep}\"$id\""
        token_json="${token_json}${sep}\"$id\": \"/run/broker/token/$id\""
        sep=", "
    done
    printf '{"enabled": [%s], "out_dir": "/run/broker/out", "token_paths": {%s}}\n' \
        "$enabled_json" "$token_json" >"$BROKER_DIR/config.json"
    chmod 600 "$BROKER_DIR/config.json"
}

# Fail-HARD, before the TUI clears the screen, rather than surface a confusing auth error deep
# in the session — the placeholder is shadowed unconditionally, so a dead broker leaks nothing
# but cannot authenticate either. Tears down anything already started.
_broker_abort() {
    teardown_container # stops main (if up) + all sidecars incl. stop_broker
    die "$1" \
        "" \
        "This is a broker STARTUP failure, not an auth problem. The sandbox will not run" \
        "without brokering the credential — the real token must never enter the container." \
        "Fix the cause above and relaunch, or set KIB_BROKER=0 to launch WITHOUT the broker" \
        "(the pre-broker behaviour: the token is mounted into the container)."
}

# Mid-session broker problems are NOT paged (removed 2026-09-06). The desktop alert could not
# say more than "something failed, run kib broker status", fired on transients the proxy already
# retries, and arrived while the session it described was still working. `BROKER-ERR` /
# `BROKER-FATAL` stay in the sidecar's log — `docker logs $BROKER_CNAME` — where they carry the
# route and the reason. Startup failures still abort the launch loudly (`_broker_abort`).

# Placeholder minted and port bound — or died trying, in which case the caller dumps the log.
_broker_ready_or_dead() { [ -f "$BROKER_OUT/ready" ] || ! broker_running; }

# Bring the sidecar up on its own bridge and wait for it to be ready. CREATE path only, under
# the boot lock, before the main container's docker run. No-op when the broker is not wanted.
start_broker() {
    broker_wanted || return 0
    _broker_check_providers # say what the registry refused, before it matters
    if rc_mode; then
        [ -n "$(broker_enabled_providers)" ] || return 0 # no user route: no sidecar to run
    elif ! broker_has_token; then
        # A first launch with no token is normal, not an error: run the one-time login here.
        # The subshell isolates provider_login's `exit` on empty input, so a declined login
        # falls through to the fallback instead of killing the launch.
        if [ -t 0 ]; then
            echo "🔐 credential broker is on, but no token is stored yet." >&2
            echo "   Starting a one-time login so the real token never enters the sandbox…" >&2
            echo >&2
            (provider_login claude) || true
            echo >&2
        fi
        if ! broker_has_token; then
            # Headless, or the login was declined: fall back to the pre-broker path. Because
            # BROKER_ENABLED stays 0, stage_credential exposes the real credential to the
            # box. The STATIC broker token still never enters the sandbox.
            warn "credential broker: no token — this session uses the real credential instead." \
                "Mint a broker token any time so the real one stays host-only: kib broker login"
            return 0
        fi
    fi
    _write_broker_config # creates $BROKER_OUT / $BROKER_DIR (chmod 700)
    rm -f "$BROKER_OUT/ready" 2>/dev/null || true

    if ! docker network inspect "$BROKER_NET" >/dev/null 2>&1; then
        docker network create "$BROKER_NET" >/dev/null 2>&1 \
            || _broker_abort "could not create the broker network ($BROKER_NET)."
    fi

    # One read-only credential mount per route, at /run/broker/token/<id> (the path
    # _write_broker_config puts in token_paths).
    #
    # This re-walks the registry rather than consuming broker_enabled_providers' output, because
    # only the walk carries `basename` — the host filename. Left deliberately: collapsing it
    # means widening that function to `id|basename`, and its output is also broker_config_hash's
    # input, so the attach-refusal hash would shift for a six-line saving on the credential path.
    # The drift it invites is closed by a test instead — tests/check/mcp.sh, "both walks agree".
    local id delivery kind basename
    local -a tok_mounts=()
    while IFS='|' read -r id delivery kind basename; do
        [ -n "$id" ] || continue
        _route_served "$id" "$basename" || continue
        # A copy: under Lima the VM then sees this container's tokens, never $KIB_DIR.
        cp "$KIB_DIR/$basename" "$BROKER_DIR/$id.token"
        tok_mounts+=(-v "$BROKER_DIR/$id.token:/run/broker/token/$id:ro")
    done <<EOF
$(_broker_list_providers)
EOF

    # cap-drop=ALL, no devices. Tokens are mounted here only and READ-ONLY, so the broker has
    # no write path to any credential by construction rather than by discipline.
    local -a prov_mount=()
    [ -d "$PROVIDERS_DIR" ] && cp -R "$PROVIDERS_DIR" "$BROKER_DIR/providers.d" && prov_mount=(
        -v "$BROKER_DIR/providers.d:/run/broker/providers.d:ro"
        -e KIB_PROVIDERS_DIR=/run/broker/providers.d)

    local -a broker_run=(
        docker run -d --name "$BROKER_CNAME"
        --cap-drop=ALL --security-opt no-new-privileges
        --user "$(box_uid):$(box_gid)" --userns=host
        --network "$BROKER_NET" --network-alias "$BROKER_ALIAS"
        ${tok_mounts[@]+"${tok_mounts[@]}"}
        ${prov_mount[@]+"${prov_mount[@]}"}
        -v "$BROKER_OUT:/run/broker/out"
        -v "$BROKER_DIR/config.json:/run/broker/config.json:ro"
        -v /etc/passwd:/etc/passwd:ro
        -v /etc/group:/etc/group:ro
        -v "$KIB_ROOT/kib:/usr/local/lib/kib:ro"
        --entrypoint /usr/local/bin/broker
        "$IMAGE_NAME"
        serve /run/broker/config.json
    )
    if ! "${broker_run[@]}" >/dev/null 2>&1; then
        _broker_abort "could not start the credential broker sidecar."
    fi

    wait_until 100 0.05 _broker_ready_or_dead # ≤5s to mint the placeholder + bind
    if [ ! -f "$BROKER_OUT/ready" ]; then
        echo "❌ broker: sidecar never became ready; logs:" >&2
        docker logs "$BROKER_CNAME" 2>&1 | tail -10 | sed 's/^/   /' >&2 || true
        # Only the claude route can get here: a user MCP that cannot come up is skipped by
        # name (see the `broken` file below), never fatal.
        _broker_abort "the credential broker could not serve the Claude route."
    fi

    # Routes that were skipped. The sidecar writes this BEFORE `ready`, so by now it is
    # complete — warn per route and carry on, which is the whole fail-soft split.
    if [ -s "$BROKER_OUT/broken" ]; then
        local bid breason
        while read -r bid breason; do
            [ -n "$bid" ] || continue
            warn "broker route '$bid' did not come up: $breason." \
                "The session continues without it; every other route is up."
        done <"$BROKER_OUT/broken"
    fi

    broker_config_hash >"$BROKER_HASH"
    BROKER_ENABLED=1
    if rc_mode; then
        echo "🔐 credential broker: user routes only (sidecar: $BROKER_CNAME)." >&2
    else
        echo "🔐 credential broker: active — the real token is NOT in the sandbox" \
            "(sidecar: $BROKER_CNAME)." >&2
    fi

    # Both fail-SOFT — a broken MCP must never block the session the way a broker startup
    # failure does.
    inject_brokered_mcps
    seed_brokered_config
}

# Claude Code's first-run onboarding IS its login flow, and a brokered box must never run that:
# the credential is host-side on purpose. Gated on the broker actually serving one — with no
# token the box falls back to the real credential, and then an in-box login is the right offer.
# (kib/host/pins.py)
seed_brokered_config() {
    [ "$BROKER_ENABLED" = 1 ] && ! rc_mode || return 0
    have_python || return 0
    kib_py host.pins seed-brokered "$SESSION_BASE/.claude.json" \
        || warn "could not seed .claude.json for the brokered credential."
}

# The registry walk, the URL construction and the marker-aware rewrite all live in
# kib.host.mcp — bash only says where the files are.
inject_brokered_mcps() {
    [ "$BROKER_ENABLED" = 1 ] || return 0
    have_python || return 0
    kib_py host.mcp inject \
        --config "$SESSION_BASE/.claude.json" \
        --kib-dir "$KIB_DIR" \
        --broker-host "$BROKER_ALIAS" \
        || warn "could not inject brokered MCP entries into .claude.json"
}

# Agent-facing wiring appended to the main container's ARGS. All three parts are needed:
#   1. the base URL, so the SDK talks to the broker instead of api.anthropic.com;
#   2. a PLACEHOLDER token, which takes precedence over the credentials file;
#   3. a synthetic .credentials.json shadowing the real one — (2) alone would leave a real file
#      readable in the shared-assembly dir, which is the whole exposure. Delivered as a flat
#      :ro bind via bind_via_link — see _stage_placeholder_credential for why the mount, and
#      not a mode bit, is what makes it read-only.
add_broker_env_args() {
    [ "$BROKER_ENABLED" = 1 ] || return 0
    local ip
    ip="$(docker inspect -f "{{(index .NetworkSettings.Networks \"$BROKER_NET\").IPAddress}}" \
        "$BROKER_CNAME" 2>/dev/null)" || ip=""
    [ -n "$ip" ] || _broker_abort "could not read the broker's address on $BROKER_NET."
    ARGS+=(--add-host "$BROKER_ALIAS:$ip")
    # reverse_proxy_mcp rows need nothing here — the agent reaches them via the .claude.json
    # URL, not an env var.
    local id
    for id in $(broker_enabled_providers); do
        local KIB_BROKER_BASE_URL_ENV="" KIB_BROKER_TOKEN_ENV="" KIB_BROKER_PLACEHOLDER_TOKEN="" \
            KIB_BROKER_LISTEN_PORT="" KIB_BROKER_PLACEHOLDER_CONTAINER_PATH="" KIB_BROKER_DELIVERY=""
        _broker_host_config "$id" \
            || _broker_abort "could not read the broker's host-config for '$id'."
        [ "$KIB_BROKER_DELIVERY" = base_url_env ] || continue
        if [ -z "$KIB_BROKER_BASE_URL_ENV" ] || [ -z "$KIB_BROKER_TOKEN_ENV" ] \
            || [ -z "$KIB_BROKER_PLACEHOLDER_TOKEN" ] || [ -z "$KIB_BROKER_LISTEN_PORT" ]; then
            _broker_abort "the broker's host-config for '$id' is incomplete."
        fi
        ARGS+=(
            -e "$KIB_BROKER_BASE_URL_ENV=http://$BROKER_ALIAS:$KIB_BROKER_LISTEN_PORT"
            -e "$KIB_BROKER_TOKEN_ENV=$KIB_BROKER_PLACEHOLDER_TOKEN"
        )
        # Only claude shadows a real credential file; codex/gemini have none to overlay.
        if [ -n "$KIB_BROKER_PLACEHOLDER_CONTAINER_PATH" ]; then
            _stage_placeholder_credential "$id" "$KIB_BROKER_PLACEHOLDER_CONTAINER_PATH"
        fi
    done
}

# The registry names where the placeholder lands in the container; the only such path kib can
# write to from here is the shared-assembly dir, which the container sees at $SHARED_CDIR.
#
# Read-only is a :ro MOUNT, not a mode bit. Docker Desktop backs every bind with `fakeowner`,
# which stores the mode faithfully but ignores it in access(2) — a 0400 file there is still
# writable, so the copy+chmod this used to do was a no-op on macOS and the placeholder shipped
# writable. Nothing refreshes it under the broker, so a single-file bind carries none of the
# rename risk the real rotating credential does. bind_via_link because the destination would
# otherwise nest inside the shared-dir bind, which aborts the whole `docker run`.
_stage_placeholder_credential() { # <provider id> <container path>
    case "$2" in
        "$SHARED_CDIR"/*) ;;
        *) _broker_abort "the broker's placeholder path for '$1' is not in the shared dir: $2" ;;
    esac
    local rel="${2#"$SHARED_CDIR"/}"
    local link="$SHARED_BASE/$rel" src="$BROKER_OUT/$1.cred.json"
    [ -f "$src" ] || _broker_abort "the broker staged no placeholder credential for '$1'."
    chmod 0400 "$src" 2>/dev/null || true # belt and braces on hosts where the mode does count
    bind_via_link "$src" "$PLACEHOLDER_CRED_CPATH-$1" "$link" :ro
}

# ── Real credential (--rc, broker off, or on-but-no-token) ───────
# Without a synthetic file to shadow, in-sandbox Claude needs a real .credentials.json. COPY it
# into the shared-assembly DIRECTORY, never a single-file bind: rename(2) onto one fails EBUSY,
# and a torn in-place write to a rotating OAuth credential logs the account out. $CRED_WITNESS
# holds where it folds back on exit, so ANY terminal can fold back, not just the one that staged:
# canonical for the fallback, $RC_CRED for --rc (its own login — never canonical).
stage_credential() {
    if rc_mode; then
        rm -f "$SHARED_BASE/.credentials.json" 2>/dev/null || true # never the host's login
        printf '%s' "$RC_CRED" >"$CRED_WITNESS"
        [ -f "$RC_CRED" ] || return 0 # first --rc launch: /login in the box
        (
            umask 077
            cp "$RC_CRED" "$SHARED_BASE/.credentials.json"
        ) || warn "could not stage this project's Remote Control login (/login again in-box)."
        return 0
    fi
    if [ "$BROKER_ENABLED" = 1 ]; then
        # Drop any real credential a previous broker-off session left in this scratch dir.
        rm -f "$SHARED_BASE/.credentials.json" "$CRED_WITNESS" 2>/dev/null || true
        return 0
    fi
    # Mark BEFORE the copy: with nothing to copy (never logged in), an in-box login still
    # writes a credential here that has to be folded back out on exit.
    printf '%s' "$CLAUDE_HOME/.credentials.json" >"$CRED_WITNESS" 2>/dev/null || true
    [ -f "$CLAUDE_HOME/.credentials.json" ] || return 0 # never logged in — nothing to copy
    # Unlink first: the broker-on path leaves a 0400 synthetic file here (and an older kib left
    # a root-owned Docker mountpoint), so switching the broker off would hit a cp that cannot
    # overwrite — the symptom is an unexplained login prompt.
    rm -f "$SHARED_BASE/.credentials.json" 2>/dev/null || true
    (
        umask 077
        cp "$CLAUDE_HOME/.credentials.json" "$SHARED_BASE/.credentials.json"
    ) \
        || warn "could not stage the real credential into the session (login may be needed in-box)."
}

# Fold a staged credential back to where $CRED_WITNESS names, if an in-box refresh or /login
# rewrote it. Under the caller's flock on ~/.claude.json.lock. No-op unless staged/changed.
merge_out_credential() {
    [ -f "${CRED_WITNESS:-}" ] || return 0
    local src="$SHARED_BASE/.credentials.json" dst
    dst="$(cat "$CRED_WITNESS")"
    [ -n "$dst" ] || dst="$CLAUDE_HOME/.credentials.json" # an empty witness predates --rc
    [ -f "$src" ] || return 0
    cmp -s "$src" "$dst" 2>/dev/null && return 0 # unchanged — do not touch canonical
    if ! (
        umask 077
        cp "$src" "$dst.kib.tmp"
    ) || ! mv -f "$dst.kib.tmp" "$dst"; then
        rm -f "$dst.kib.tmp" 2>/dev/null || true
        warn "could not fold the refreshed credential back to $dst."
    fi
}

# ── Container-level broker wiring ────────────────────────────────
# Dual-home the main container onto the broker net between create and start (gVisor wires its
# NICs at start): a single --network would REPLACE the default bridge, connecting keeps both.
# Fail-hard — no route means no auth.
connect_broker_network() {
    [ "$BROKER_ENABLED" = 1 ] || return 0
    docker network connect "$BROKER_NET" "$CNAME" >/dev/null 2>&1 \
        || _broker_abort "could not attach the container to the broker network ($BROKER_NET)."
}

# Attach-path refusal: a second terminal must not attach to a container running WITHOUT the
# broker (its real token would be mounted) or under a since-changed broker config.
verify_broker_attach() {
    broker_wanted || return 0
    if rc_mode; then
        [ -n "$(broker_enabled_providers)" ] || return 0
    else
        broker_has_token || return 0
    fi
    if ! broker_running; then
        die "the credential broker is requested, but this project's container is running" \
            "WITHOUT it — so the real token is mounted, defeating the broker. Refusing to" \
            "attach. Close all kib sessions for this project and relaunch. (A container" \
            "created before the broker existed, or with KIB_BROKER=0, always lands here.)"
    fi
    if [ "$(cat "$BROKER_HASH" 2>/dev/null || true)" != "$(broker_config_hash)" ]; then
        die "the credential-broker configuration changed since this project's container" \
            "started. Refusing to attach under stale broker settings — close all kib" \
            "sessions for this project and relaunch."
    fi
}

# Attach path: --rc is fixed at creation, so a terminal asking for the other mode is refused —
# read off the RUNNING container, since neither mode needs a broker to tell them apart.
verify_rc_attach() {
    local want=off running=off env
    rc_mode && want=on
    # No `| grep -q` (pipefail turns a match into a miss), and a failed read is not "off".
    env="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$CNAME")" \
        || die "could not read this project's container settings from Docker (error above)." \
            "Your open sessions are unaffected; run the same command again."
    case $'\n'"$env"$'\n' in *$'\nKIB_REMOTE_CONTROL=1\n'*) running=on ;; esac
    [ "$want" = "$running" ] && return 0
    die "this project's container runs with Remote Control $running; this launch asks for $want." \
        "The mode is fixed when the container is created, and one container serves every" \
        "terminal on this project. Close all kib sessions for this project, then relaunch:" \
        "    kib --rc=$want"
}

stop_broker() {
    docker rm -f "$BROKER_CNAME" >/dev/null 2>&1 || true
    # The main container must be gone first (teardown_container stops it before calling this),
    # or the network still has an endpoint and rm fails — harmless, it is retried next time.
    docker network rm "$BROKER_NET" >/dev/null 2>&1 || true
    rm -rf "$BROKER_DIR" "$BROKER_OUT" 2>/dev/null || true
}

# ── Credential lifecycle: kib broker login|logout|status|probe ───
# All run HOST-SIDE and exit before any container work, so they work while the sandbox is
# broken or unbuilt. None ever prints a credential. Registry-driven: a new provider row in
# Python makes `kib broker login <that-id>` work with no change here.

# Resolve one provider from the registry. Sets _P_DELIVERY/_P_KIND/_P_BASENAME/_P_FILE in the
# caller's scope; returns 1 for an unknown id.
_provider_lookup() {
    local id delivery kind basename
    _P_DELIVERY=""
    _P_KIND=""
    _P_BASENAME=""
    _P_FILE=""
    while IFS='|' read -r id delivery kind basename; do
        [ "$id" = "$1" ] || continue
        _P_DELIVERY="$delivery"
        _P_KIND="$kind"
        _P_BASENAME="$basename"
        _P_FILE="$KIB_DIR/$basename"
        return 0
    done <<EOF
$(_broker_list_providers)
EOF
    return 1
}

_provider_ids_csv() {
    local id rest out=""
    while IFS='|' read -r id rest; do out="${out:+$out, }$id"; done <<EOF
$(_broker_list_providers)
EOF
    printf '%s' "$out"
}

# Atomic mode-600 write of a secret (never briefly world-readable). The bash copy exists for
# secrets that are shell variables; kib.broker.helpers.store_secret covers the Python paths.
_store_secret_file() {
    local tmp="$1.tmp.$$"
    (
        umask 077
        printf '%s\n' "$2" >"$tmp"
    ) || die "could not write $1"
    if ! chmod 600 "$tmp" || ! mv -f "$tmp" "$1"; then
        rm -f "$tmp"
        die "could not install $1"
    fi
}

# Mint the token with NO host `claude` — there is never one, and that is the whole point of the
# project: Claude Code lives in the box. So the login runs the image's own copy in a throwaway
# container. It is not the sandbox — no project bind, no session dir, no broker network, no agent,
# `--rm` — and `--entrypoint=""` skips kib's entrypoint, which expects mounts this run does not
# have (the same shape as check_for_updates' version probe). No browser can open in there, so it
# prints a URL to open on the host. (docs/design-notes/credential-broker.md)
_mint_claude_token() {
    if ! docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
        # Only reachable from a bare `kib broker login`: every launch path builds first.
        echo "   No image to mint with yet — build it once, then re-run this:"
        echo "     kib build && kib broker login claude"
        return 1
    fi
    echo "   Minting in a throwaway container from kib's image — the same Claude Code the"
    echo "   sandbox runs, so there is nothing to install on the host."
    echo "   No browser in there: open the URL it prints, authorize, paste the code back,"
    echo "   then paste the token it prints (starts sk-ant-oat01-) below."
    echo
    docker run --rm -it --entrypoint="" "$IMAGE_NAME" claude setup-token
}

# Per-provider "how to obtain it" guidance (human hints, not machine facts — kept here rather
# than in the registry so the table stays word-splittable).
_provider_login_hint() {
    case "$1" in
        claude)
            _mint_claude_token \
                || echo "   ⚠️  minting did not complete — paste a token anyway, or Ctrl-C." >&2
            ;;
        # Everything else is a user-defined route (providers.d/); service-specific guidance
        # lives with its provider def (e.g. examples/providers/*.json), not in this table.
        *) if [ "$_P_KIND" = oauth ]; then
            echo "   Provide the path to the OAuth 2.0 config for '$1' — a Google ADC file"
            echo "   (\`gcloud auth application-default login --scopes=…\`), a service-account"
            echo "   key, or a {\"type\":\"client_credentials\", …} JSON."
        else
            echo "   Paste the credential for '$1'."
        fi ;;
    esac
    echo
}

# Refuse the pastes that store fine and then fail somewhere far away — the reason has to arrive
# here, at the prompt, not as a 401 hours later. Dies on refusal; separate from provider_login
# so the check suite can drive it without a tty.
_vet_pasted_secret() { # <provider-id> <pasted-string>
    local id="$1" secret="$2"
    case "$secret" in
        "") die "nothing entered — nothing was written." ;;
        # A class, not the range ` -~`: bash 3.2 resolves ranges by locale collation, so on
        # macOS ordinary key characters fell "outside" it.
        *[![:print:]]*) die "that contains control characters — not stored." ;;
        # A path is stored verbatim otherwise, and only the probe (a network round trip) ever
        # says why. `if`, not `&&`: a false test ending the branch would exit under `set -e`.
        /* | ./* | ~/*)
            if [ -f "${secret/#\~\//$HOME/}" ]; then
                die "that is a file path, not a credential — nothing was written." \
                    "Paste the token itself (the file's contents), not where it lives."
            fi
            ;;
    esac
    [ "$id" = claude ] || return 0
    case "$secret" in
        # .credentials.json, whole or (since `read` takes one line) its first line. That
        # accessToken is the ROTATING one: it works today and 401s tomorrow, by which time the
        # box just shows a login prompt with no hint of why. The broker takes static tokens only.
        '{'* | *claudeAiOauth* | *accessToken*) die \
            "that looks like ~/.claude/.credentials.json — nothing was written." \
            "That credential rotates, so brokering it breaks within hours and can log the" \
            "account out. kib needs a static token — re-run: kib broker login claude" ;;
        # Shape is advisory only; the probe decides.
        sk-ant-oat01-* | sk-ant-api*) ;;
        *) echo "   ⚠️  that doesn't start with sk-ant-oat01-/sk-ant-api — storing anyway; the probe decides." >&2 ;;
    esac
}

# Add (or replace) a provider credential, stored HOST-ONLY. paste_token → hidden paste;
# oauth → copy the config file the user names. Then probe (advisory).
provider_login() {
    local id="${1:-claude}"
    need_python
    _provider_lookup "$id" || die "unknown provider: $id" "known: $(_provider_ids_csv)"
    mkdir -p "$KIB_DIR" && chmod 700 "$KIB_DIR"

    echo "🔐 kib broker login $id — add a credential the broker injects for you."
    echo "   Stored HOST-ONLY at: $_P_FILE"
    echo "   (mounted read-only into the broker; it never enters the sandbox)."
    echo
    # Piped (`pbpaste | kib broker login <id>`): no hint, and so no interactive mint.
    [ ! -t 0 ] || _provider_login_hint "$id"

    if [ "$_P_KIND" = oauth ]; then
        local path=""
        printf '   Path to the credential file: '
        read -r path || true
        # shellcheck disable=SC2088  # expanding a tilde the USER typed, on purpose
        case "$path" in "~/"*) path="$HOME/${path#\~/}" ;; esac
        [ -n "$path" ] || die "no path entered — nothing was written."
        [ -f "$path" ] || die "no such file: $path"
        (
            umask 077
            cp "$path" "$_P_FILE.tmp.$$"
        ) || die "could not read $path"
        if ! chmod 600 "$_P_FILE.tmp.$$" || ! mv -f "$_P_FILE.tmp.$$" "$_P_FILE"; then
            rm -f "$_P_FILE.tmp.$$"
            die "could not install $_P_FILE"
        fi
        echo "   ✅ copied to $_P_FILE (mode 600)."
    else
        local secret=""
        printf '   Paste the credential (input hidden), then Enter: '
        read -rs secret || true
        echo
        _vet_pasted_secret "$id" "$secret"
        _store_secret_file "$_P_FILE" "$secret"
        unset secret
        echo "   ✅ stored (mode 600)."
    fi
    echo
    provider_probe "$id" || _login_ok_after_probe "$?"
}

# Map a probe exit status to login's: a successful store is a successful login UNLESS the
# probe definitively rejected the credential (1). 0 (accepted) and 2 (inconclusive) both keep
# login successful. Factored out so the check suite can assert the truth table directly.
_login_ok_after_probe() { [ "$1" != 1 ]; }

# Remove a provider credential. The sandbox's own credential is untouched.
provider_logout() {
    local id="${1:-claude}"
    _provider_lookup "$id" || die "unknown provider: $id" "known: $(_provider_ids_csv)"
    if [ ! -e "$_P_FILE" ]; then
        echo "🔐 no stored credential for '$id' at $_P_FILE — nothing to remove."
        return 0
    fi
    rm -f "$_P_FILE" || die "could not remove $_P_FILE"
    echo "🔐 removed $_P_FILE"
    [ "$id" = claude ] && echo "   Revoke it at https://console.anthropic.com/settings/keys if it may have leaked."
    echo "   Re-add with: kib broker login $id"
    if [ "$id" = claude ] && broker_wanted; then
        echo "   The broker is ENABLED: until you do, the next launch offers the login and,"
        echo "   if you decline it, falls back to mounting the real credential."
    fi
}

# Ask the upstream whether a stored credential is accepted. Exit status mirrors
# `kib broker probe`: 0 accepted, 1 rejected, 2 inconclusive (incl. no probe defined).
provider_probe() {
    local id="${1:-claude}"
    need_python
    _provider_lookup "$id" || return 1
    [ -s "$_P_FILE" ] || {
        echo "🔐 no credential stored for '$id' ($_P_FILE)"
        return 1
    }
    echo "   checking the stored credential for '$id'…"
    kib_py broker.cli probe "$_P_FILE" "$id"
}

# One line of OAuth detail for a route: its scopes, plus live mint state when a project's
# broker dir happens to be resolved. `kib broker status` is host-global and dispatches before
# kib_resolve_paths, so BROKER_OUT is usually unset — scopes-only is the normal answer, and the
# python side treats an empty dir as "not known", not as an error.
_oauth_state_line() {
    have_python || return 0
    local line
    line="$(kib_py broker.cli oauth-state "$1" "${BROKER_OUT:-}" 2>/dev/null || true)"
    [ -n "$line" ] && printf '   %-11s   %s\n' "" "$line"
    return 0
}

# Status of EVERY registry provider (never prints contents — size/mode only), plus the defs
# the registry REFUSED — which otherwise have no row anywhere and are invisible until a launch.
provider_status() {
    echo "🔐 credential broker"
    echo "   enabled:  $(broker_wanted && echo yes || echo "no  (turned off by 'broker = off' in $KIB_CONFIG, or KIB_BROKER=0)")"
    local id delivery kind basename file mode size url
    while IFS='|' read -r id delivery kind basename; do
        file="$KIB_DIR/$basename"
        if [ -s "$file" ]; then
            # shellcheck disable=SC2012  # `stat` spells the mode differently on GNU vs BSD;
            # `ls -l` is the portable read, and $file is ours (no odd names).
            mode="$(ls -l "$file" 2>/dev/null | cut -c1-10)"
            size="$(wc -c <"$file" 2>/dev/null | tr -d ' ')"
            printf '   %-11s stored  (%s bytes, %s) [%s]\n' "$id" "$size" "$mode" "$delivery"
        else
            printf '   %-11s —       add: kib broker login %s   [%s]\n' "$id" "$id" "$delivery"
        fi
        # Proxy rows only: an LLM row is reached by env var, and asking would be a python
        # spawn per status to be told "no URL".
        case "$delivery" in
            base_url_env) ;;
            *)
                url="$(_broker_route_url "$id")"
                [ -n "$url" ] && printf '   %-11s   → %s\n' "" "$url"
                [ "$kind" = oauth ] && _oauth_state_line "$id"
                ;;
        esac
    done <<EOF
$(_broker_list_providers)
EOF
    echo
    _broker_check_providers
    if broker_has_token; then
        echo
        provider_probe claude # propagate its tri-state: 0 accepted / 1 rejected / 2 unknown
        return $?             # so `kib broker status` distinguishes a revoked token
    fi
    return 1 # no claude token stored → the required credential is absent
}

# ── kib broker add: one command from "I want this MCP" to a live route ──
# The ONLY way to declare a route. The `kib mcp add` verb it replaced was a strict subset — no
# name validation, no proof the def loads, no credential prompt, no printed URL — so it exited 0
# on defs the broker would then refuse. `kib.host.mcp`'s python `add` entry point lives on and is
# what provider_add calls. (docs/design-notes/credential-broker.md) Bash only ever
# detects "no args and a tty → ask the questions"; every flag goes to argparse, because a
# hand-rolled flag parser is a bug this repo has already paid for once (kib/shared/cli.py).

_ADD_ARGV=() # set by the wizard, consumed by provider_add

# Ask the four or five things a route needs. Never touches a credential: provider_login does
# that, with a hidden read, once the def is proven loadable.
_broker_add_wizard() {
    local kind="" name="" why="" url="" header="" mcpname="" scopes="" paths="" s=""
    echo "🔐 kib broker add — put a service behind the credential broker."
    echo "   The credential is stored HOST-ONLY; the sandbox gets a header-free URL and"
    echo "   never sees the secret. No port to pick — every route shares one, by name."
    echo

    while :; do
        printf '   Short name for the route (lowercase, e.g. directus): '
        read -r name || true
        [ -n "$name" ] || die "nothing entered — nothing was written."
        # One validator for bash and python: the name is a filename stem, a URL path segment
        # and a word-split field all at once.
        why="$(kib_py broker.cli check-name "$name" 2>/dev/null)" && break
        echo "   ⚠️  $why" >&2
    done

    printf '   The upstream URL (https://…): '
    read -r url || true
    [ -n "$url" ] || die "no URL entered — nothing was written."

    echo
    echo "   1) a static header — a token or key the service issued you"
    echo "   2) OAuth 2.0 — the broker exchanges a config file for short-lived tokens"
    printf '   How does it authenticate? [1] '
    read -r kind || true

    if [ "$kind" = 2 ]; then
        printf '   OAuth scopes, space-separated (blank for none): '
        read -r scopes || true
        _ADD_ARGV=("$name" --url "$url" --oauth)
        for s in $scopes; do _ADD_ARGV+=(--scope "$s"); done
    else
        printf '   Auth header the service wants [Authorization: Bearer]: '
        read -r header || true
        [ -n "$header" ] || header="Authorization: Bearer"
        _ADD_ARGV=("$name" --url "$url" --header "$header")
    fi

    # Asked for BOTH kinds. Left blank a route may reach every path on its upstream with the
    # credential attached — and for a user-consent OAuth route this is the only enforcement
    # the broker itself can apply, since the scopes were fixed at the consent screen.
    printf '   Path prefixes it may reach, space-separated (blank = all of %s): ' \
        "$(printf '%s' "$url" | sed -e 's#^[a-z]*://##' -e 's#/.*##')"
    read -r paths || true
    for s in $paths; do _ADD_ARGV+=(--allow-path "$s"); done

    # Opt-in, and asked last because it is the one thing a REST route must NOT get: an entry
    # in .claude.json makes Claude Code speak MCP to it and report a failed server.
    printf '   Is this an MCP server? Name to register it under (blank = REST only): '
    read -r mcpname || true
    [ -n "$mcpname" ] && _ADD_ARGV+=(--mcp-name "$mcpname")
    echo
}

# Prove the def we just wrote is a ROUTE, then chain the credential and say where it lands.
_broker_add_finish() {
    local id="$1" url=""
    # The end-to-end guarantee, and the reason `add` is not just `mcp add`: re-read the
    # registry. If the id is absent, the file was written but refused, and the user hears it
    # now rather than at a launch three days later.
    if ! _provider_lookup "$id"; then
        echo "❌ the definition was written, but the broker will not load it:" >&2
        _broker_check_providers
        die "'$id' is not a usable route — fix or remove $PROVIDERS_DIR/$id.json"
    fi
    if [ -t 0 ]; then
        echo "   Now its credential — stored host-only, mode 600, never in the sandbox."
        echo
        # A subshell: provider_login exits on empty input, which must not read as "add failed"
        # after the def landed successfully.
        (provider_login "$id") \
            || warn "no credential stored yet — add it with: kib broker login $id"
    fi # non-interactive: `mcp add` already printed the `kib broker login` line
    url="$(_broker_route_url "$id")"
    echo
    echo "🔐 route '$id' is defined."
    [ -n "$url" ] && echo "   The agent will reach it at $url — no header, no token in the box."
    if broker_wanted; then
        echo "   It appears in the NEXT container: close every kib session for the project,"
        echo "   then relaunch."
    else
        echo "   ⚠️  The broker is off, so this route is not active yet. Enable it:"
        echo "        echo 'broker = on' >> $KIB_CONFIG"
    fi
}

# `kib broker add <name> --url … [--header … | --oauth]`. Bare + a tty asks instead.
provider_add() {
    need_python
    mkdir -p "$PROVIDERS_DIR" && chmod 700 "$PROVIDERS_DIR"
    local -a argv=("$@")
    if [ $# -eq 0 ]; then
        [ -t 0 ] || die "kib broker add needs a terminal, or the flags:" \
            "kib broker add <name> --url <https-url> [--header \"Name: Scheme\"]" \
            "kib broker add <name> --url <https-url> --oauth [--scope <scope>]"
        _broker_add_wizard
        argv=(${_ADD_ARGV[@]+"${_ADD_ARGV[@]}"})
    fi
    # :- because an empty array under `set -u` aborts the launch silently, which is a failure
    # mode this repo has already been bitten by.
    case "${argv[0]:-}" in
        "" | -*) die "kib broker add: the route name comes first" \
            "e.g. kib broker add linear --url https://mcp.linear.app/sse" ;;
    esac
    kib_py host.mcp add --providers-dir "$PROVIDERS_DIR" "${argv[@]}" || return $?
    _broker_add_finish "${argv[0]}"
}

_broker_usage() {
    cat <<'USAGE'
kib broker — the credential broker's host-only credentials and routes.

  kib broker add [name …]      define a brokered route (bare = ask the questions)
  kib broker login [name]      store a credential, host-only, mode 600
  kib broker logout [name]     remove one
  kib broker status            every route: credential, URL, and any refused definition
  kib broker probe [name]      does the stored credential still work upstream?

  kib broker add linear --url https://mcp.linear.app/sse --header "Authorization: Bearer" \
      --mcp-name linear
  kib broker add gsc --url https://searchconsole.googleapis.com --oauth \
      --scope https://www.googleapis.com/auth/webmasters.readonly \
      --allow-path /webmasters/v3/ --allow-path /v1/urlInspection/

--oauth stores an OAuth 2.0 config instead of a secret and mints short-lived access tokens in
the broker. Without --mcp-name a route is REST only: curl it at its URL, no .claude.json entry.
--allow-path pins what the credential may reach on that host; with none, the route may reach
every path on it.
Routes need no port: they share one listener and are told apart by name. Every verb runs
host-side and never starts a container, so they work while the sandbox is broken or unbuilt.
USAGE
}

# `kib broker <verb> [provider]`. Every verb is registry-driven and defaults to claude.
broker_cli() {
    local verb="${1:-status}"
    shift 2>/dev/null || true
    case "$verb" in
        add) provider_add "$@" ;;
        login) provider_login "${1:-claude}" ;;
        logout) provider_logout "${1:-claude}" ;;
        probe) provider_probe "${1:-claude}" ;;
        status) provider_status ;;
        help | -h | --help) _broker_usage ;;
        *)
            printf '❌ kib: unknown broker verb %s\n\n' "$verb" >&2
            _broker_usage >&2
            exit 2
            ;;
    esac
}
