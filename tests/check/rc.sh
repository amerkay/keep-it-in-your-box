#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2317  # set and called inside _rc's subshell, for host/_load.sh
# Sourced by tests/check.sh — `kib --rc`, host side: the flag, the pin, which routes the broker
# serves, and where the box's own login folds back to. The one invariant that matters most: an
# --rc login never reaches canonical ~/.claude/.credentials.json, and canonical never reaches it.

# shellcheck source=SCRIPTDIR/_guard.sh
. "${BASH_SOURCE%/*}/_guard.sh" # sourced by tests/check.sh, never run directly

section "Remote Control mode (bin/kib, host/broker.sh)"

case "$(KIB_CONFIG="$(mktemp -u)" bash "$KIB_ROOT/bin/kib" --rc badverb 2>&1)" in
    *"unknown verb badverb"*) pass "--rc is stripped before verb dispatch" ;;
    *) fail "--rc badverb did not report badverb" "the flag would be taken for the verb" ;;
esac

_rc_tmp="$(mktemp -d)"
_rc() { # <pwd> <RC_FLAG> <command…>  — host/_load.sh against a throwaway kib dir and ~/.claude
    (
        export KIB_CONFIG="$_rc_tmp/kib/config"
        # shellcheck source=SCRIPTDIR/../../host/_load.sh
        . "$KIB_ROOT/host/_load.sh"
        PWD="$1" RC_FLAG="$2"
        shift 2
        CLAUDE_HOME="$_rc_tmp/home/.claude" SHARED_BASE="$_rc_tmp/shared"
        CRED_WITNESS="$_rc_tmp/witness" RC_CRED="$_rc_tmp/rc-cred.json" BROKER_ENABLED=0
        mkdir -p "$KIB_DIR" "$CLAUDE_HOME" "$SHARED_BASE"
        "$@"
    ) 2>&1
}
_rc_then() { rc_resolve 2>/dev/null && "$@"; }
_rc_on() { rc_resolve 2>/dev/null && { rc_mode && echo yes || echo no; }; }

is "a project that never asked is not in RC mode" "no" "$(_rc /p/a "" _rc_on)"
_rc /p/a on rc_resolve >/dev/null
is "--rc pins nothing until the container is up" "no" "$(_rc /p/a "" _rc_on)"
_rc /p/a on _rc_then rc_confirm >/dev/null
is "--rc is remembered for the project" "yes" "$(_rc /p/a "" _rc_on)"
is "and only for that project" "no" "$(_rc /p/b "" _rc_on)"
_rc /p/a off _rc_then rc_confirm >/dev/null
is "--rc=off clears the pin" "no" "$(_rc /p/a "" _rc_on)"
case "$(_rc /p/a maybe rc_resolve)" in
    *"takes on or off"*) pass "a bad --rc value is refused" ;;
    *) fail "--rc=maybe was accepted" "a typo would silently pick a credential mode" ;;
esac

case "$(KIB_CONFIG="$(mktemp -u)" bash "$KIB_ROOT/bin/kib" --rc= 2>&1)" in
    *"needs a value"*) pass "an empty --rc= is refused, not read as the old pin" ;;
    *) fail "--rc= was accepted" "a script's unset \$MODE would silently reuse the pin" ;;
esac

# The claude row must drop out of BOTH walks (they share _route_served): Remote Control refuses
# any ANTHROPIC_BASE_URL, and a token mounted for a route nobody serves is a credential for nothing.
mkdir -p "$_rc_tmp/kib"
printf x >"$_rc_tmp/kib/claude-token"
is "brokered: the claude row is served" "claude" "$(_rc /p/c off _rc_then broker_enabled_providers)"
is "--rc: the claude row is not served" "" "$(_rc /p/c on _rc_then broker_enabled_providers)"

# Credential direction. Canonical holds the HOST login; --rc must never copy it in nor fold back.
_rc_canon="$_rc_tmp/home/.claude/.credentials.json"
mkdir -p "${_rc_canon%/*}" && printf host >"$_rc_canon"
_rc /p/c on _rc_then stage_credential >/dev/null
if [ -e "$_rc_tmp/shared/.credentials.json" ]; then
    fail "--rc staged the host's login into the box" "host and box would share one refresh chain"
else
    pass "--rc never stages the host's login (first launch: /login in the box)"
fi
printf box-login >"$_rc_tmp/shared/.credentials.json" # the box's own /login
_rc /p/c on _rc_then merge_out_credential >/dev/null
is "--rc folds the box's login back to its own store" "box-login" \
    "$(cat "$_rc_tmp/rc-cred.json" 2>/dev/null)"
is "--rc never touches canonical .credentials.json" "host" "$(cat "$_rc_canon")"
_rc /p/c on _rc_then stage_credential >/dev/null
is "the next --rc container gets the stored login back" "box-login" \
    "$(cat "$_rc_tmp/shared/.credentials.json" 2>/dev/null)"

# Regression: the broker-off fallback still round-trips the HOST credential, and an empty witness
# written before --rc existed still means canonical.
rm -f "$_rc_tmp/kib/claude-token"
_rc /p/d off _rc_then stage_credential >/dev/null
printf refreshed >"$_rc_tmp/shared/.credentials.json"
_rc /p/d off _rc_then merge_out_credential >/dev/null
is "fallback: a refreshed host credential still folds back to canonical" "refreshed" \
    "$(cat "$_rc_canon")"
: >"$_rc_tmp/witness" && printf legacy >"$_rc_tmp/shared/.credentials.json"
_rc /p/d off _rc_then merge_out_credential >/dev/null
is "an empty (pre---rc) witness still means canonical" "legacy" "$(cat "$_rc_canon")"

# Create path: the box must be told why there is no placeholder.
_rc_create="$(sed -n '/^start_container()/,/^}/p' "$KIB_ROOT/host/lifecycle.sh")"
if printf '%s\n' "$_rc_create" | grep -q 'KIB_REMOTE_CONTROL=1'; then
    pass "an --rc container is marked KIB_REMOTE_CONTROL=1"
else
    fail "start_container does not mark an --rc box" "security-test.sh would expect a placeholder"
fi

# Attach: a terminal under the other mode is refused, and the pin follows bring-up.
if sed -n '/^kib_bring_up()/,/^}/p' "$KIB_ROOT/host/lifecycle.sh" | grep -q 'verify_rc_attach'; then
    pass "the attach path refuses a terminal under the other --rc mode"
else
    fail "kib_bring_up does not call verify_rc_attach" "kib --rc would attach to a brokered box"
fi
# <env line docker reports first | fail> — docker keeps writing after the match, as a slow one may.
_rc_attach() {
    local first="$1"
    docker() {
        [ "$first" != fail ] || return 1
        printf '%s\n' "$first" && sleep 0.1 && printf 'PATH=/bin\nTERM=x\n'
    }
    CNAME=box
    (verify_rc_attach) && echo attached
}
is "attach: rc on meets an rc box" "attached" \
    "$(_rc /p/a on _rc_then _rc_attach KIB_REMOTE_CONTROL=1)"
case "$(_rc /p/a on _rc_then _rc_attach HOME=/x)" in
    *"runs with Remote Control off"*) pass "attach: rc on is refused by a brokered box" ;;
    *) fail "attach: rc on was not refused by a brokered box" "it would run under the wrong login" ;;
esac
case "$(_rc /p/a on _rc_then _rc_attach fail)" in
    *"could not read"*) pass "attach: a failed docker inspect is reported as one" ;;
    *) fail "attach: a failed docker inspect reads as rc off" "the user would close good sessions" ;;
esac
_rc_up_ln="$(grep -n '^kib_bring_up' "$KIB_ROOT/bin/kib" | head -1 | cut -d: -f1)"
_rc_cf_ln="$(grep -n '^rc_confirm' "$KIB_ROOT/bin/kib" | head -1 | cut -d: -f1)"
if [ -n "$_rc_up_ln" ] && [ -n "$_rc_cf_ln" ] && [ "$_rc_cf_ln" -gt "$_rc_up_ln" ]; then
    pass "--rc is pinned only after the container is up"
else
    fail "rc_confirm does not follow kib_bring_up" "a refused attach would still flip the pin"
fi

# MCP injection must run under --rc too: "user routes stay brokered" means their entries exist.
_rc_sb="$(sed -n '/BROKER_ENABLED=1/,/inject_brokered_mcps/p' "$KIB_ROOT/host/broker.sh")"
if printf '%s\n' "$_rc_sb" | grep -q 'inject_brokered_mcps' \
    && ! printf '%s\n' "$_rc_sb" | grep -q 'return'; then
    pass "start_broker reaches inject_brokered_mcps under --rc"
else
    fail "start_broker returns before inject_brokered_mcps" "--rc boxes lose their brokered MCPs"
fi

rm -rf "$_rc_tmp"
unset -f _rc _rc_then _rc_on _rc_attach
unset _rc_tmp _rc_canon _rc_create _rc_up_ln _rc_cf_ln _rc_sb
