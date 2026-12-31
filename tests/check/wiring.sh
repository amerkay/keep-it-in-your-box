#!/usr/bin/env bash
# Sourced by tests/check.sh — the SHELL glue around the broker.
#
# The Python side is covered by pytest; these guard the bash that only ever ran manually:
# the host-config contract the launch path evals, the login exit-status truth table, and the
# sensitive-directory guard's exemption for host-global verbs.

# shellcheck source=SCRIPTDIR/_guard.sh
. "${BASH_SOURCE%/*}/_guard.sh" # sourced by tests/check.sh, never run directly

section "Broker bash wiring (bin/kib, host/broker.sh)"

# host-config is the single source of truth add_broker_env_args reads. If any key it needs
# disappears (a rename, a dropped line), the launch aborts — so assert all five are present.
hc="$(PYTHONPATH="$KIB_ROOT" python3 -m kib.broker.cli host-config claude 2>/dev/null)"
missing=""
for k in KIB_BROKER_BASE_URL_ENV KIB_BROKER_TOKEN_ENV KIB_BROKER_PLACEHOLDER_TOKEN \
    KIB_BROKER_LISTEN_PORT KIB_BROKER_PLACEHOLDER_CONTAINER_PATH; do
    printf '%s\n' "$hc" | grep -q "^$k=." || missing="$missing $k"
done
if [ -z "$missing" ]; then
    pass "host-config claude emits every key add_broker_env_args needs"
else
    fail "host-config claude is missing keys:$missing" "add_broker_env_args would abort the launch"
fi

# host-config is EVAL'd by _broker_host_config, so exercise that for real rather than
# eyeballing the quoting: run the eval in a subshell and assert the variables actually land.
# (The shell-quoting of a multiword value is asserted directly in tests/broker/test_broker.py.)
if (
    KIB_BROKER_LISTEN_PORT=""
    KIB_BROKER_BASE_URL_ENV=""
    eval "$hc"
    [ "$KIB_BROKER_LISTEN_PORT" = 8080 ] && [ "$KIB_BROKER_BASE_URL_ENV" = ANTHROPIC_BASE_URL ]
) 2>/dev/null; then
    pass "host-config output evals cleanly into the caller's scope"
else
    fail "host-config output does not eval into the expected variables" \
        "add_broker_env_args reads these; the launch would abort"
fi

# The injected placeholder token must be a fake_value_ sentinel — never a real credential
# shape leaking through host-config into the agent's auth env var.
case "$(printf '%s\n' "$hc" | sed -n "s/^KIB_BROKER_PLACEHOLDER_TOKEN=//p")" in
    *fake_value_*) pass "host-config placeholder token is a fake_value_ sentinel" ;;
    *) fail "host-config placeholder token is not a sentinel" "may inject a real token shape" ;;
esac

# The DEFAULT, guarded because it is what drifted: the docs claimed the broker was on while
# `KIB_CFG_BROKER=off` said otherwise, and the two disagreed across several passes over both.
# Assert the whole truth table against the real units, sourced the way bin/kib sources them.
_brk_tmp="$(mktemp -d)"
_broker_wanted_says() { # $1 = config body ("" = no config file), $2 = KIB_BROKER ("" = unset)
    local cfg="$_brk_tmp/config"
    if [ -n "$1" ]; then printf '%s\n' "$1" >"$cfg"; else rm -f "$cfg"; fi
    (
        set +u
        export KIB_CONFIG="$cfg"
        if [ -n "$2" ]; then export KIB_BROKER="$2"; else unset KIB_BROKER; fi
        # shellcheck source=SCRIPTDIR/../../host/core.sh
        . "$KIB_ROOT/host/core.sh"
        # shellcheck source=SCRIPTDIR/../../host/portable.sh
        . "$KIB_ROOT/host/portable.sh"
        # shellcheck source=SCRIPTDIR/../../host/broker.sh
        . "$KIB_ROOT/host/broker.sh"
        broker_wanted && echo yes || echo no
    ) 2>/dev/null
}
# no config → ON. 'off'/'false' → off. A TYPO must fail CLOSED (brokered), not silently mount
# the real credential. KIB_BROKER=0/1 overrides the file either way.
_brk_got="$(_broker_wanted_says '' '')/$(_broker_wanted_says 'broker = off' '')"
_brk_got="$_brk_got/$(_broker_wanted_says 'broker = false' '')/$(_broker_wanted_says 'broker = of' '')"
_brk_got="$_brk_got/$(_broker_wanted_says '' 0)/$(_broker_wanted_says 'broker = off' 1)"
if [ "$_brk_got" = "yes/no/no/yes/no/yes" ]; then
    pass "broker_wanted: ON by default, off only on a recognised spelling, typo fails closed"
else
    fail "broker_wanted truth table wrong" \
        "default/off/false/typo/env0/env1 = $_brk_got (want yes/no/no/yes/no/yes)"
fi
rm -rf "$_brk_tmp"

# The login exit-status contract (regression: an inconclusive probe must NOT fail a
# successful store). Eval the real one-line helper out of host/broker.sh and assert its
# truth table directly.
eval "$(sed -n '/^_login_ok_after_probe()/p' "$KIB_ROOT/host/broker.sh")"
if declare -f _login_ok_after_probe >/dev/null; then
    _login_ok_after_probe 0 && a=0 || a=1 # accepted     → login ok
    _login_ok_after_probe 2 && b=0 || b=1 # inconclusive → login ok
    _login_ok_after_probe 1 && c=0 || c=1 # rejected     → login FAILS
    if [ "$a" = 0 ] && [ "$b" = 0 ] && [ "$c" = 1 ]; then
        pass "broker login: store succeeds unless the probe definitively rejects (0/2 ok, 1 fails)"
    else
        fail "broker login exit-status contract wrong" "accepted=$a inconclusive=$b rejected=$c (want 0 0 1)"
    fi
else
    fail "_login_ok_after_probe not found in host/broker.sh" "the helper was removed or renamed"
fi

# The paste guards. A credential that stores fine and only fails hours later (a rotating
# accessToken, a pasted path) is the worst outcome there is — the box just shows a login prompt
# and nothing says why — so each refusal has to land at the prompt. Driven straight, with `die`
# stubbed: provider_login itself needs a tty.
_vet_tmp="$(mktemp -d)"
printf 'sk-ant-oat01-inafile\n' >"$_vet_tmp/tok"
_vet_says() { # <pasted string> → ok|refused
    (
        # shellcheck disable=SC2317  # called by the eval'd function below, not from here
        die() { exit 9; }
        eval "$(sed -n '/^_vet_pasted_secret()/,/^}/p' "$KIB_ROOT/host/broker.sh")"
        _vet_pasted_secret claude "$1" 2>/dev/null
    ) </dev/null && echo ok || echo refused
}
_vet_got="$(_vet_says 'sk-ant-oat01-good')/$(_vet_says '{"claudeAiOauth":{"accessToken":"x"}}')"
_vet_got="$_vet_got/$(_vet_says '{')/$(_vet_says "$_vet_tmp/tok")/$(_vet_says "$_vet_tmp/nope")"
_vet_got="$_vet_got/$(_vet_says 'sk_Ab_9~')/$(_vet_says $'\e[200~sk_x')"
if [ "$_vet_got" = "ok/refused/refused/refused/ok/ok/refused" ]; then
    pass "broker login: refuses .credentials.json, a file PATH and escapes, at the prompt"
else
    fail "the pasted-credential guards are wrong" \
        "token/credsjson/brace/realpath/deadpath/plain/escape = $_vet_got" \
        "want ok/refused/refused/refused/ok/ok/refused"
fi
# A range (` -~`) collates by locale on macOS bash 3.2 and refused plain keys; classes don't.
if sed -n '/^_vet_pasted_secret()/,/^}/p' "$KIB_ROOT/host/broker.sh" | grep -q '\[!\\ -~\]'; then
    fail "_vet_pasted_secret uses a character range" "use [![:print:]]: ranges are locale-collated"
else
    pass "broker login's control-character check is locale-free"
fi
rm -rf "$_vet_tmp"
unset _vet_tmp _vet_got

# There is never a host `claude` — that is the premise of the project — so the one launch that
# needs a token must not ask for one. The mint runs the IMAGE's copy; anything that reintroduces
# a host-side install or a bare `command -v claude` here puts a new user back at a dead end.
_mint_src="$(sed -n '/^_mint_claude_token()/,/^}/p' "$KIB_ROOT/host/broker.sh")"
# shellcheck disable=SC2016  # $IMAGE_NAME is the literal being matched in the source, not ours
if printf '%s' "$_mint_src" | grep -q 'docker run .*\$IMAGE_NAME.*claude setup-token' \
    && ! printf '%s' "$_mint_src" | grep -qE 'install\.sh|command -v claude|host_claude_path'; then
    pass "broker login mints the token in the image, needing no host claude"
else
    fail "the claude login no longer mints in the image" \
        "_mint_claude_token must docker-run \$IMAGE_NAME, and must not reach for a host claude"
fi
unset _mint_src

# The sensitive-dir guard must NOT reject the host-global verbs, so they work from $HOME (the
# natural place to manage a host-global credential). Run one from a blocked dir with a
# throwaway KIB_CONFIG (no token → prints status, exits 1, touches no docker) and assert it
# reached broker status rather than the launch refusal.
# The verb table is what an agent in another workspace is told to hand the user. If `add`
# stops being listed, the discoverable path back to "how do I broker this MCP?" is gone.
help_out="$(KIB_CONFIG="$(mktemp -u)" bash "$KIB_ROOT/bin/kib" broker help 2>&1)"
if printf '%s' "$help_out" | grep -q "kib broker add" \
    && printf '%s' "$help_out" | grep -q "share one listener"; then
    pass "kib broker help lists add, and says routes need no port"
else
    fail "kib broker help does not document add" "$(printf '%s' "$help_out" | head -3)"
fi

# An unknown verb must print the table and exit 2, never silently do nothing.
KIB_CONFIG="$(mktemp -u)" bash "$KIB_ROOT/bin/kib" broker nosuchverb >/dev/null 2>&1
is "an unknown broker verb exits 2 with the table" 2 "$?"

guard_out="$(cd "$HOME" 2>/dev/null && KIB_CONFIG="$(mktemp -u)" bash "$KIB_ROOT/bin/kib" broker status 2>&1)"
case "$guard_out" in
    *"refuses to launch"*) fail "kib broker status blocked from \$HOME by the dir guard" ;;
    *"credential broker"*) pass "host-global verbs bypass the sensitive-dir guard (run from \$HOME)" ;;
    *) fail "kib broker status from \$HOME produced unexpected output" "$(printf '%s' "$guard_out" | head -1)" ;;
esac

# A session on ~/.claude through the real bin/kib and the real start_container, up to `docker
# create`, which only notes its arguments. A copy of kib whose last unit fakes what needs an engine:
# no real docker is ever called.
_g="$(cd "$(mktemp -d)" && pwd -P)"
mkdir -p "$_g/kib" "$_g/home/.claude/projects"
cp -R "$KIB_ROOT/bin" "$KIB_ROOT/host" "$KIB_ROOT/guest" "$KIB_ROOT/kib" "$_g/kib/"
echo rules >"$_g/home/.claude/CLAUDE.md"
echo '{}' >"$_g/home/.claude/package.json" # implies a node_modules, which this view cannot hold
cat >>"$_g/kib/host/engine.sh" <<'FAKES'
vm_use() { ENGINE=rootless; }
engine_native() { false; }
docker() { [ "$1" != create ] || { printf '%s\n' "$@" >"$HOME/created" && exit 0; }; }
for _f in build_image_if_missing check_for_updates retire_node_cache start_broker stage_credential \
    start_clipboard_bridge teardown_container vm_resolv vm_view_mount broker_config_hash; do
    eval "$_f() { :; }"
done
container_running() { false; }
vm_view_has() { shift && printf '%s\n' "${@#./}"; }
detach_pgrp() { echo "$*" >>"$HOME/started" && echo "1 secret"; } # the view prints its address
_view_ready() { true; }
KIB_VIEW=/bin/true
: & # the launch reads $! after each detach
FAKES
_g_out="$(cd "$_g/home/.claude" && HOME="$_g/home" KIB_CONFIG="$_g/config" XDG_STATE_HOME="$_g/s" \
    XDG_DATA_HOME="$_g/d" KIB_HOST_CLAUDE='' bash "$_g/kib/bin/kib" 2>&1 </dev/null)"
_g_dests="$(grep -oE '^[^:]+:/[^:]+' "$_g/home/created" | sed 's/.*://')"
case "$_g_dests" in
    *"$_g/home/.claude"*) pass "on ~/.claude: the box's project folder is ~/.claude" ;;
    *) fail "kib in ~/.claude did not get as far as creating a box" "$(printf '%s' "$_g_out" | tail -4)" ;;
esac
is "on ~/.claude: no two mounts share a path (docker refuses the box)" "" \
    "$(printf '%s\n' "$_g_dests" | sort | uniq -d)"
is "on ~/.claude: nothing is mounted inside the view of ~/.claude" "" \
    "$(printf '%s\n' "$_g_dests" | grep "^$_g/home/.claude/." || true)"
case "$(cat "$_g/home/started" 2>/dev/null)" in
    *"--src $_g/home/.claude "*"--scope-file "*) pass "on ~/.claude: the view is limited to the scope" ;;
    *) fail "kib in ~/.claude started an unlimited view" "$(cat "$_g/home/started")" ;;
esac
_g_shared="$(find "$_g/s" -type d -name shared | head -1)"
is "a cold start marks its box open" yes "$([ -e "${_g_shared%/*}/open" ] && echo yes || echo no)"
if [ -d "$_g_shared/plugins" ] && [ ! -L "$_g_shared/plugins" ]; then
    pass "on ~/.claude: plugins/ is a real folder of that box's own"
else
    fail "on ~/.claude: plugins/ is missing or shared" "$(ls -l "$_g_shared")"
fi
rm -rf "$_g"
unset _g _g_dests _g_shared _g_out

# The collision rule: an unknown first token must NEVER launch anything. `kib bash` used to
# exec bash; it is now an error that names the replacement.
verb_out="$(cd "$KIB_ROOT" && bash "$KIB_ROOT/bin/kib" bash 2>&1)" && verb_rc=0 || verb_rc=$?
if [ "$verb_rc" = 2 ] && printf '%s' "$verb_out" | grep -q 'kib exec bash'; then
    pass "unknown verb is refused (exit 2) and points at 'kib exec'"
else
    fail "unknown verb handling wrong" "rc=$verb_rc: $(printf '%s' "$verb_out" | head -2 | tr '\n' ' ')"
fi

# ── Host key vs box key ──────────────────────────────────────────
# Claude keys projects/, .claude.json and ↑ history by its RESOLVED cwd. The sidecar binds the
# redacted view at the project's HOST path, so the container's $HOME-shaped parent is a real
# directory, $HOST_HOME is never symlinked to the container home, and the box key equals the
# host key. config_scope is therefore called with no `box` argument at all — assert that,
# because passing a differing one would split a project's history in two.
# `cli.dispatch` checks arity EXACTLY, so a call one argument short aborts the whole verb and
# the launch falls back to an empty config — losing this project's MCP servers, approved tools
# and ↑ history for the session, with only a warning. That shipped: dropping the now-redundant
# box key looked safe because the Python parameter defaults, but the dispatcher never gets there.
# Every _scope call is checked against the table rather than eyeballed.
arity_bad="$(
    python3 - "$KIB_ROOT" <<'PY'
import pathlib, re, sys
root = pathlib.Path(sys.argv[1])
table = dict(
    (m[1], int(m[2]))
    for m in re.finditer(r'"([a-z-]+)": \([a-z_]+, (\d+)\)',
                         (root / "kib/host/config_scope.py").read_text())
)
# Join backslash continuations so a wrapped call counts as one.
src = (root / "host/config.sh").read_text().replace("\\\n", " ")
for line in src.splitlines():
    m = re.search(r'\b_scope\s+([a-z-]+)((?:\s+"[^"]*")+)', line)
    if not m:
        continue
    verb, want = m[1], table.get(m[1])
    got = len(re.findall(r'"[^"]*"', m[2]))
    if want is None:
        print(f"{verb}: not in the dispatch table")
    elif got != want:
        print(f"{verb}: passes {got} argument(s), the table wants {want}")
PY
)" || arity_bad="the arity scan itself failed"
if [ -n "$arity_bad" ]; then
    fail "a host/config.sh _scope call does not match config_scope's dispatch table" \
        "$(printf '%s' "$arity_bad" | head -4)"
else
    pass "every _scope call passes the argument count cli.dispatch demands"
fi

# …and there is exactly ONE project key. The sidecar binds the project at its host path, so
# canonical and the session agree; a second, re-keying argument would be a translation layer
# growing back. Asserted on the dispatch table, which is what actually decides.
# All FOUR verbs, counted: a `grep -q` as well would pass on any one of them.
if [ "$(grep -cE '"(scope-in-json|seed-history|merge-out-json|merge-history)": \([a-z_]+, 3\),' \
    "$KIB_ROOT/kib/host/config_scope.py")" = 4 ]; then
    pass "canonical and the session share one project key (no box-key translation)"
else
    fail "config_scope took back a second project key" \
        "the sidecar binds the project at its host path; the two keys are one"
fi

# $SESSION_BASE outlives the container, so a transcripts link keyed by a name kib no longer uses
# is never reaped — renaming it $SLUG → $BOX_SLUG stranded the old one, and a stray dir in
# projects/ reads to an auditor as ANOTHER project's transcripts (security-test.sh checks
# exactly this). start_container must sweep its own links before relinking. Only links into
# $TRANSCRIPTS_CPATH are ours; a real dir is Claude's and must survive.
tl_tmp="$(mktemp -d)"
mkdir -p "$tl_tmp/projects/-a-real-transcript-dir"
ln -s /run/kib/transcripts "$tl_tmp/projects/-Users-veronica-proj" # stale: the old slug
ln -s /run/kib/transcripts "$tl_tmp/projects/-home-hostuser-proj"  # current
ln -s /somewhere/else "$tl_tmp/projects/-not-ours"                 # not ours: leave it
(
    SESSION_BASE="$tl_tmp" TRANSCRIPTS_CPATH=/run/kib/transcripts
    for _t in "$SESSION_BASE"/projects/*; do
        [ -L "$_t" ] || continue
        [ "$(readlink "$_t" 2>/dev/null)" = "$TRANSCRIPTS_CPATH" ] || continue
        rm -f "$_t" 2>/dev/null || true
    done
)
# LC_ALL=C on every sort below: a UTF-8 collation ignores leading punctuation, so `.b.jsonl`
# sorts after `a.jsonl` on a normal desktop and before it in a C-locale container. The expected
# string cannot be right for both — pin the order rather than pick a side.
is "the transcripts sweep drops every link of ours, whatever its slug" "" \
    "$(find "$tl_tmp/projects" -lname /run/kib/transcripts -exec basename {} \; | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
is "the sweep keeps a real dir and a link that is not ours" "-a-real-transcript-dir -not-ours" \
    "$(find "$tl_tmp/projects" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' ' \
        | sed 's/ $//')"

# The sweep must be the one start_container actually runs, not a copy that drifted from it.
# shellcheck disable=SC2016  # matching lifecycle.sh's own source text: $_t must stay literal
if grep -q 'readlink "\$_t"' "$KIB_ROOT/host/lifecycle.sh"; then
    pass "start_container sweeps its own transcripts links before relinking"
else
    fail "start_container no longer sweeps stale transcripts links" \
        "a slug rename will strand one in \$SESSION_BASE and it reads as a cross-project dir"
fi
rm -rf "$tl_tmp"
unset tl_tmp

# A REAL directory at $SESSION_BASE/projects/$SLUG is a previous in-box session's transcripts,
# which nothing ever tied to canonical (an ephemeral session never gets the link). bind_via_link
# `rm -rf`s a non-symlink, so relinking without folding first destroys every prior in-box
# session — silently. The relink must NOT proceed if the fold failed.
#
# Extracted from lifecycle.sh rather than retyped: an inline copy drifts, and the whole point of
# the block is that it matches what start_container runs.
tm_tmp="$(mktemp -d)"
mkdir -p "$tm_tmp/session/projects/-host-slug" "$tm_tmp/canonical/projects/-host-slug"
printf 'old\n' >"$tm_tmp/session/projects/-host-slug/a.jsonl"
printf 'hidden\n' >"$tm_tmp/session/projects/-host-slug/.b.jsonl"
awk '/^    _bt_ok=1$/{f=1} f{print} /^    fi$/{if(f) exit}' \
    "$KIB_ROOT/host/lifecycle.sh" >"$tm_tmp/block.sh"
(
    # shellcheck disable=SC2034  # consumed by the extracted block
    EPHEMERAL=0 CLAUDE_HOME="$tm_tmp/canonical" SLUG=-host-slug
    SESSION_BASE="$tm_tmp/session"
    # Both codes: the host's shellcheck and the image's report an indirect call differently.
    # shellcheck disable=SC2317,SC2329  # called by the sourced block
    warn() { :; } # the block warns on a failed fold; the assertions below are the signal
    # shellcheck source=/dev/null
    . "$tm_tmp/block.sh"
    printf '%s' "${_bt_ok:-unset}" # the sourced block sets it; :- keeps shellcheck honest
) >"$tm_tmp/ok"
is "the in-box transcripts dir is folded into canonical, not deleted" ".b.jsonl a.jsonl" \
    "$(find "$tm_tmp/canonical/projects/-host-slug" -mindepth 1 -exec basename {} \; \
        | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
is "the fold reports success, so the relink may proceed" "1" "$(cat "$tm_tmp/ok")"
is "nothing is left behind in the session dir" "" \
    "$(find "$tm_tmp/session/projects" -mindepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' ' \
        | sed 's/ $//')"
rm -rf "$tm_tmp"
unset tm_tmp

# The migration must sit BEFORE the relink, or bind_via_link destroys the dir first.
if awk '/_bt_ok=1/{m=NR} /bind_via_link "\$TRANSCRIPTS_SRC"/{b=NR} END{exit !(m && b && m < b)}' \
    "$KIB_ROOT/host/lifecycle.sh"; then
    pass "start_container migrates old in-box transcripts before relinking over them"
else
    fail "the transcripts migration is missing or runs after the relink" \
        "bind_via_link rm -rf's a non-symlink — every prior in-box session would be lost"
fi

# A repo script that is EXEC'd (not sourced) must carry the exec bit IN GIT — the worktree bit
# is the developer's, the index mode is what every other checkout gets. clipboard-bridge.sh
# shipped 100644, so `detach_pgrp` (perl `exec` on darwin, setsid on linux) hit EACCES and the
# macOS clipboard bridge died at every launch, silently: image paste never worked, and text
# paste kept working because a terminal pastes over the pty without ever calling a reader.
# Discovered, not listed, so a new exec'd script is covered the day it is added.
xb_bad=""
# shellcheck disable=SC2016  # both are literal patterns matching the source's own "$KIB_ROOT/…"
xb_found="$(grep -rhoE '(detach_pgrp|exec) "\$KIB_ROOT/[a-zA-Z0-9_./-]+\.sh"' \
    "$KIB_ROOT/bin" "$KIB_ROOT/host" | sed 's#.*\$KIB_ROOT/##; s/"$//' | sort -u)"
while IFS= read -r xb_f; do
    if [ -z "$xb_f" ] || [ ! -f "$KIB_ROOT/$xb_f" ]; then continue; fi
    case "$(git -C "$KIB_ROOT" ls-files -s -- "$xb_f" 2>/dev/null | awk '{print $1}')" in
        100755 | '') ;; # 755 is right; empty means untracked, which git mode cannot speak to
        *) xb_bad="$xb_bad $xb_f" ;;
    esac
done <<EOF
$xb_found
EOF
if [ -z "$xb_bad" ]; then
    pass "every exec'd host script is executable in git (not just in this worktree)"
else
    fail "an exec'd host script is not 100755 in git:$xb_bad" \
        "detach_pgrp/exec will hit EACCES and the feature dies silently on a fresh clone"
fi
unset xb_bad xb_f xb_found

# `kib sleep-monitor` is a host-global verb, so it execs BEFORE preflight_platform could refuse
# it — and every source it samples (systemd-inhibit, KDE qdbus, /proc) is Linux-only. Without
# its own guard it ran to completion on macOS and wrote an EMPTY log, which reads as "nothing is
# holding the machine awake" rather than "this tool does not apply here". Proven by stubbing
# uname, which is what portable.sh branches on.
sm_stub="$(mktemp -d)"
# shellcheck disable=SC2016  # the stub's own source text: $1/$@ must reach it unexpanded
printf '#!/bin/sh\n[ "$1" = -s ] && { echo Darwin; exit 0; }\nexec /usr/bin/uname "$@"\n' >"$sm_stub/uname"
chmod +x "$sm_stub/uname"
sm_out="$(PATH="$sm_stub:$PATH" bash "$KIB_ROOT/host/sleep-monitor.sh" 2>&1)" && sm_rc=0 || sm_rc=$?
if [ "$sm_rc" = 2 ] && printf '%s' "$sm_out" | grep -q 'Linux-only'; then
    pass "kib sleep-monitor refuses on macOS instead of writing an empty log"
else
    fail "sleep-monitor has no darwin guard" \
        "rc=$sm_rc: $(printf '%s' "$sm_out" | head -1)"
fi
rm -rf "$sm_stub"
unset sm_stub sm_out sm_rc

# Build folders go on volumes (host/lifecycle.sh). local_dirs finds them in the raw project, then
# asks the VM's mount of the view; here a fake vm_root runs that check on a scratch "view" tree
# that hides one dir.
ld_t="$(mktemp -d)"
mkdir -p "$ld_t/src/a/node_modules/x/node_modules" "$ld_t/src/.git/node_modules" \
    "$ld_t/src/b/c/.venv" "$ld_t/src/hidden/node_modules" "$ld_t/view/a" "$ld_t/view/b/c"
: >"$ld_t/src/package.json"
ld_got="$(
    # shellcheck disable=SC2317 # called by vm_view_has
    vm_root() { "$@" </dev/null; } # as the real one: limactl shell reads no stdin
    KIB_STATE_ROOT="$ld_t" KIB_HOST_ONLY="$ld_t"
    # shellcheck source=/dev/null
    . "$KIB_ROOT/host/core.sh" && . "$KIB_ROOT/host/redaction.sh" && . "$KIB_ROOT/host/vm.sh"
    # shellcheck disable=SC2034 # read by local_dirs
    VIEW_MNT="$ld_t/view"
    cd "$ld_t/src" && local_dirs | sort | tr '\n' ' '
)"
if [ "$ld_got" = "a/node_modules b/c/.venv node_modules " ]; then
    pass "build folders are found at any depth, never in .git, a match, or a redacted folder"
else
    fail "local_dirs found the wrong build folders" "got: $ld_got"
fi
rm -rf "$ld_t"
unset ld_t ld_got

# A .kibignore rule deleted from inside the box must not vanish at the next cold start. The matcher
# is Go and may not be built here, so `_rules` is faked: looser = an old line gone, or a new `!`.
cr_t="$(mktemp -d)"
mkdir -p "$cr_t/proj" "$cr_t/views"
_cr() { # <ephemeral 0|1> <function>: run it as kib would, with no terminal to ask at
    (
        # shellcheck source=/dev/null
        . "$KIB_ROOT/host/core.sh" && . "$KIB_ROOT/host/redaction.sh"
        # shellcheck disable=SC2317,SC2329 # called by confirm_rules_since_last_session
        _rules() {
            local new=.kibignore
            [ -f "$new" ] || new=/dev/null
            ! grep -vxFf "$new" "$2" && ! grep -vxFf "$2" "$new" | grep '^!'
        }
        # shellcheck disable=SC2317,SC2329 # called by teardown_redaction
        kill_pgrp() { :; }
        # shellcheck disable=SC2317,SC2329 # called by teardown_redaction
        vm_view_unmount() { :; }
        # shellcheck disable=SC2034 # read by the function under test
        EPHEMERAL="$1" PROJECT_RULES="$cr_t/views/p" VIEW_MNT=/nonexistent
        VIEW_STATE="$PROJECT_RULES"
        [ "$1" = 0 ] || VIEW_STATE="$PROJECT_RULES.eph.1"
        # shellcheck disable=SC2034 # read by teardown_redaction
        PATTERNS_STATE="$VIEW_STATE.patterns"
        cd "$cr_t/proj" && "$2"
    ) </dev/null >"$cr_t/out" 2>&1 && echo ok && return
    # Any other failure prints itself, so it can never pass for a refusal.
    if grep -q 'nobody confirmed it' "$cr_t/out"; then echo refused; else cat "$cr_t/out"; fi
}
_cr_check() { _cr "${1:-0}" confirm_rules_since_last_session; }
printf 'secrets\n*.pem\n' >"$cr_t/proj/.kibignore"
is "cold start: with no earlier session there is nothing to confirm" ok "$(_cr_check)"
cp "$cr_t/proj/.kibignore" "$cr_t/views/p.patterns"
_cr 0 teardown_redaction >/dev/null
is "teardown keeps the rules that were in force" "secrets *.pem gone" \
    "$(tr '\n' ' ' <"$cr_t/views/p.accepted")$([ -e "$cr_t/views/p.patterns" ] || echo gone)"
is "cold start: unchanged rules launch" ok "$(_cr_check)"
printf 'secrets\n*.pem\n*.key\n' >"$cr_t/proj/.kibignore"
is "cold start: an added rule launches" ok "$(_cr_check)"
printf 'secrets\n' >"$cr_t/proj/.kibignore"
is "cold start: a deleted rule is refused with nobody to ask" refused "$(_cr_check)"
is "cold start: the refusal shows which rule went" "-*.pem" \
    "$(diff -uN "$cr_t/views/p.accepted" "$cr_t/proj/.kibignore" | grep '^-\*')"
is "cold start: a clean-slate session is held to the project's rules" refused "$(_cr_check 1)"
printf 'junk\n' >"$cr_t/views/p.eph.1.patterns"
_cr 1 teardown_redaction >/dev/null
is "a clean-slate session never replaces the project's kept rules" "secrets *.pem " \
    "$(tr '\n' ' ' <"$cr_t/views/p.accepted")"
printf 'secrets\n*.pem\n!.env\n' >"$cr_t/proj/.kibignore"
is "cold start: a new ! is refused with nobody to ask" refused "$(_cr_check)"
rm "$cr_t/proj/.kibignore"
is "cold start: a deleted .kibignore is refused with nobody to ask" refused "$(_cr_check)"
# A crashed box's edits are saved before fresh copies land on them, and a saved box is marked so.
is "cold start: rescue, then assemble, then mark open" \
    "rescue_unsaved_session assemble_session_dir mark_box_open " \
    "$(sed -n '/^kib_bring_up()/,/^}/p' "$KIB_ROOT/host/lifecycle.sh" \
        | grep -oE '(rescue_unsaved_session|assemble_session_dir|mark_box_open)$' | tr '\n' ' ')"
is "teardown: save, then mark saved" "merge_out_session mark_box_saved " \
    "$(sed -n '/^kib_cleanup()/,/^}/p' "$KIB_ROOT/host/lifecycle.sh" \
        | grep -oE '^ +(merge_out_session|mark_box_saved)' | tr -s ' \n' ' ' | sed 's/^ //')"

# Before start_container, which stages the new rules and serves them.
is "the cold-start check runs before the container starts" \
    "confirm_rules_since_last_session start_container " \
    "$(sed -n '/^kib_bring_up()/,/^}/p' host/lifecycle.sh \
        | grep -oE '^ +(confirm_rules_since_last_session|start_container)$' | tr -s ' \n' ' ' | sed 's/^ //')"
rm -rf "$cr_t"
unset -f _cr _cr_check
unset cr_t

# A file the policy page never names is one no agent opens; a name with no file is a dead end.
is "the policy page names exactly the files in guest/policy/kib" \
    "$(cd guest/policy/kib && ls)" \
    "$(grep -o '/etc/claude-code/kib/[a-z-]*\.md' guest/policy/etc-CLAUDE.md \
        | sed 's|.*/||' | sort -u)"

# power-hook.sh: announces at session start, then only when battery ⇄ plugged in flips.
_ph="$(mktemp -d)"
_ph_run() { KIB_POWER_FILE="$_ph/state" KIB_SESSION_TAG="t$$" sh guest/policy/power-hook.sh "$@"; }
rm -f "/tmp/kib-power-seen.t$$"
is "power hook: silent with no state file" "" "$(_ph_run start)"
echo "on battery, 63%" >"$_ph/state"
is "power hook: announces at session start" \
    "Laptop power: on battery, 63% (live: cat $_ph/state)." "$(_ph_run start)"
echo "on battery, 61%" >"$_ph/state"
is "power hook: silent when only the percentage moved" "" "$(_ph_run)"
echo "plugged in, 61%" >"$_ph/state"
is "power hook: announces a switch to AC" \
    "Laptop power: plugged in, 61% (live: cat $_ph/state)." "$(_ph_run)"
rm -rf "$_ph" "/tmp/kib-power-seen.t$$"
unset -f _ph_run
unset _ph
