#!/usr/bin/env bash
# Sourced by tests/check.sh — per-project tools: the nvm wrapper, the session PATH, the npx shim.
# No docker here, so each piece is extracted from the image's files and run against fakes.

# shellcheck source=SCRIPTDIR/_guard.sh
. "${BASH_SOURCE%/*}/_guard.sh" # sourced by tests/check.sh, never run directly

section "Per-project tools (nvm wrapper, session PATH, npx shim)"

_t_dir="$(mktemp -d)"
_t_ep="$KIB_ROOT/guest/entrypoint/docker-entrypoint.sh"
_t_nvm="$KIB_ROOT/guest/entrypoint/kib-nvm.sh"

# A removed flag must still be stripped, or its value is reported as the verb.
for _t_flag in --node-version=18 "--node-version 18" --node-version; do
    # shellcheck disable=SC2086  # the space form is two words on purpose
    out="$(KIB_CONFIG="$(mktemp -u)" bash "$KIB_ROOT/bin/kib" $_t_flag badverb 2>&1)"
    case "$out" in
        *"is gone"*"unknown verb badverb"*) pass "$_t_flag is stripped with a notice" ;;
        *) fail "$_t_flag badverb did not warn and report badverb" "got: $(echo "$out" | head -2)" ;;
    esac
done

# Claude's tool calls replay a ~/.bashrc snapshot and ignore BASH_ENV: all three readers matter.
if grep -q '^ENV BASH_ENV=/etc/kib-nvm.sh' "$KIB_ROOT/Dockerfile" \
    && grep -q "'. /etc/kib-nvm.sh'" "$KIB_ROOT/Dockerfile" \
    && grep -q "'. /etc/kib-nvm.sh'.*bashrc" "$_t_ep"; then
    pass "terminals, BASH_ENV and the seeded ~/.bashrc all load /etc/kib-nvm.sh"
else
    fail "a reader of /etc/kib-nvm.sh is missing" "nvm would be absent from terminals or tool calls"
fi

# Lazy: root's shells load this via BASH_ENV, and nvm.sh would read the box-written $NVM_DIR.
# shellcheck disable=SC2016  # expanded by the inner shell
is "loading the nvm init defines two functions and reads nothing" "_kib_nvm_link nvm |$PATH" \
    "$(env -i PATH="$PATH" bash -c '. "$1"; declare -F | cut -d" " -f3 | tr "\n" " "; echo "|$PATH"' \
        _ "$_t_nvm")"

# The wrapper, run for real against a fake nvm.sh: install sets the project default, use does not.
cat >"$_t_dir/nvm.sh" <<'FAKE'
nvm() {
    case "$1" in
        install | use) NVM_BIN="$NVM_DIR/versions/node/v$2/bin" && mkdir -p "$NVM_BIN" \
            && printf '#!/bin/sh\n' >"$NVM_BIN/node" && chmod +x "$NVM_BIN/node" ;;
        current) basename "$(dirname "$NVM_BIN")" ;;
        alias) mkdir -p "$NVM_DIR/alias" && echo "$3" >"$NVM_DIR/alias/$2" ;;
        version) cat "$NVM_DIR/alias/$2" ;;
    esac
}
nvm_version_path() { echo "$NVM_DIR/versions/node/$1"; }
FAKE
sed "s#/opt/nvm/nvm.sh#$_t_dir/nvm.sh#" "$_t_nvm" >"$_t_dir/kib-nvm.sh"
_t_nvm_run() { # <nvm args…>: one fresh shell, like one Claude tool call
    BASH_ENV='' NVM_DIR="$_t_dir/cache/nvm" KIB_NODE_CURRENT="$_t_dir/current.t" \
        bash -c '. "$1"; shift; eval "nvm $*"' _ "$_t_dir/kib-nvm.sh" "$@" >/dev/null 2>&1
}
_t_link() { readlink "$1" | sed 's#.*/##'; }
_t_nvm_run install 20
is "nvm install points the project default at it" "v20" \
    "$(_t_link "$_t_dir/cache/nvm/project/default")"
is "nvm install switches this terminal too" "v20" "$(_t_link "$_t_dir/current.t")"
_t_nvm_run install 18 && _t_nvm_run use 20
is "the last install is the default" "v18" "$(_t_link "$_t_dir/cache/nvm/project/default")"
is "nvm use switches only this terminal" "v20" "$(_t_link "$_t_dir/current.t")"
# nvm.sh replaces the nvm function it is loaded by: a second call in one shell must still relink.
_t_nvm_run install 16 \; nvm install 22
is "a second nvm in the same shell still sets the default" "v22" \
    "$(_t_link "$_t_dir/cache/nvm/project/default")"

# Session PATH: shim first (every nvm Node ships an npx), this terminal's Node before the default,
# both under $NVM_DIR: nvm calls any other node `system`, and the wrapper made that the default.
sed -n '/^session_tools_path()/,/^}/p' "$_t_ep" >"$_t_dir/stp.sh"
_t_node="/c/nvm/terminals/current.t/bin:/c/nvm/project/default/bin"
# shellcheck disable=SC2016  # expanded by the inner shell
is "the session PATH order" "/s:/h/.local/bin:$_t_node:/c/pixi/bin:/c/bin:/usr/bin" \
    "$(env -i PATH=/usr/bin KIB_SHIM_DIR=/s USER_HOME=/h XDG_CACHE_HOME=/c KIB_SESSION_TAG=t \
        sh -c '. "$1"; session_tools_path; printf %s "$PATH"' _ "$_t_dir/stp.sh")"

# The cache is box-writable and persistent: only the session branch may put it on PATH.
_t_exports="$(grep -n '^[[:space:]]*export PATH=' "$_t_ep" | cut -d: -f1 | tr '\n' ' ')"
_t_stp_end="$(awk '/^session_tools_path\(\)/{s=1} s&&/^}/{print NR; exit}' "$_t_ep")"
if [ "$(echo "$_t_exports" | wc -w)" = 1 ] && [ "${_t_exports% }" -lt "$_t_stp_end" ]; then
    pass "PATH is set only in session_tools_path, never for root"
else
    fail "a PATH export outside session_tools_path (lines $_t_exports)" \
        "root's passes could resolve a command from the box-writable ~/.cache"
fi
if sed 's/#.*$//' "$_t_ep" "$KIB_ROOT/host/lifecycle.sh" | grep -qE '(^|[ (])gosu '; then
    fail "gosu is called by name" "a planted gosu earlier on PATH would run as root"
else
    pass "gosu is called by absolute path"
fi

# npx shim: the newest per-project chrome-headless-shell, or no path when none is installed.
mkdir -p "$_t_dir/bin" "$_t_dir/shim"
printf '#!/bin/sh\necho "$@"\n' >"$_t_dir/bin/npx"
sed -n "/<<'NPXWRAPPER'$/,/^NPXWRAPPER$/p" "$_t_ep" | sed '1d;$d' >"$_t_dir/shim/npx"
chmod +x "$_t_dir/bin/npx" "$_t_dir/shim/npx"
_t_npx() { # the browser is found under XDG_CACHE_HOME, the volume, not under $HOME
    HOME=/nonexistent XDG_CACHE_HOME="$_t_dir/.cache" PATH="$_t_dir/bin:$PATH" \
        "$_t_dir/shim/npx" chrome-devtools-mcp@1
}
case "$(_t_npx)" in
    *--executable-path*) fail "the npx shim names a browser that is not installed" "$(_t_npx)" ;;
    *--no-sandbox*) pass "no chrome installed: the shim adds no path, still no sandbox" ;;
    *) fail "the npx shim did not fire for chrome-devtools-mcp" "$(_t_npx)" ;;
esac
for _t_v in 9.0.1 10.0.1; do
    _t_c="$_t_dir/.cache/chrome/chrome-headless-shell/linux-$_t_v/chrome-headless-shell-linux64"
    mkdir -p "$_t_c" && : >"$_t_c/chrome-headless-shell"
done
case "$(_t_npx)" in
    *"--executable-path=$_t_dir/.cache/chrome/chrome-headless-shell/linux-10.0.1/"*)
        pass "the shim picks the newest installed chrome-headless-shell"
        ;;
    *) fail "the shim did not pick linux-10.0.1" "$(_t_npx)" ;;
esac

rm -rf "$_t_dir"
unset _t_dir _t_ep _t_nvm _t_node _t_flag _t_exports _t_stp_end _t_v _t_c out
