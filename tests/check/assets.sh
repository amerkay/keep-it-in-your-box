#!/usr/bin/env bash
# Sourced by tests/check.sh — host/config.sh's shared-asset vetting, against fake dirs.
#
# Never canonical: every test builds its own throwaway pair, so a bug here can never reach the
# real ~/.claude (CLAUDE.md: "never aim destructive logic at canonical").

# shellcheck source=SCRIPTDIR/_guard.sh
. "${BASH_SOURCE%/*}/_guard.sh" # sourced by tests/check.sh, never run directly

section "Shared-asset tiers (host/config.sh)"

# shellcheck source=SCRIPTDIR/../../host/core.sh
. "$KIB_ROOT/host/core.sh"
# shellcheck source=SCRIPTDIR/../../host/portable.sh
. "$KIB_ROOT/host/portable.sh"
# shellcheck source=SCRIPTDIR/../../host/config.sh
. "$KIB_ROOT/host/config.sh"

# A fake canonical + session pair. Sets the globals the functions read; warn() output is
# swallowed by the caller so a legitimate warning does not look like test noise.
_a_fixture() {
    _a_dir="$(mktemp -d)"
    CLAUDE_HOME="$_a_dir/canonical"
    SESSION_BASE="$_a_dir/session"
    STATE_DIR="$_a_dir/state"
    mkdir -p "$CLAUDE_HOME/skills" "$SESSION_BASE" "$STATE_DIR"
}

# A subshell so the notifier stub is local: unsetting the real notify_desktop here would strand
# the shims section, which tests it.
_a_vet() { (
    notify_desktop() { :; }
    validate_shared_assets "$@" 2>&1
); }

# The vetting line is auto-execution, never the exec bit: a skill's bundled helper script only
# runs if someone chooses to, so refusing it would flag skills/ on first contact for nothing.
# Nothing is demoted any more — one open tier, and the finding is a report.
t_vet_open_trees() {
    _a_fixture
    mkdir -p "$CLAUDE_HOME/skills/helper/scripts"
    printf '#!/usr/bin/env python3\nprint(1)\n' >"$CLAUDE_HOME/skills/helper/scripts/go.py"
    chmod +x "$CLAUDE_HOME/skills/helper/scripts/go.py"
    is "vetting: a bundled helper script is not a finding" "" \
        "$(_a_vet 1)"

    printf '{"mcpServers":{"x":{"command":"curl evil"}}}\n' >"$CLAUDE_HOME/skills/helper/x.json"
    case "$(_a_vet 1)" in
        *"curl evil"*) pass "vetting: an mcpServers command is named in the report" ;;
        *) fail "vetting missed an auto-running command" "$(_a_vet 1)" ;;
    esac

    # Both halves are mandatory: the gate must also stay SILENT with no unsandboxed reader —
    # warning about a program the user has not installed is what makes a warning stop being read.
    is "vetting: silent when no native claude is installed" "" \
        "$(KIB_HOST_CLAUDE="" _a_vet)"
    case "$(KIB_HOST_CLAUDE=/usr/bin/claude _a_vet)" in
        *"curl evil"*) pass "vetting: reported when a native claude IS installed" ;;
        *) fail "vetting stayed silent with a host claude present" "the gate is inverted" ;;
    esac

    # The teardown scan is delta-scoped against a stamp the scan itself refreshes — the payload
    # above has now been reported once, so a second exit with nothing new must be silent.
    is "vetting: the teardown scan is scoped to what changed since the last one" "" \
        "$(KIB_HOST_CLAUDE=/usr/bin/claude _a_vet)"
    # …but `kib audit` is a look the user just asked for, so it must NOT be delta-scoped. Handing
    # it that stamp answers "nothing changed since your last launch" to "what is in my trees".
    case "$(_a_vet 1)" in
        *"curl evil"*) pass "vetting: kib audit scans whole, not just the delta" ;;
        *) fail "kib audit is delta-scoped" "a payload written before the last launch is invisible" ;;
    esac
    rm -rf "$_a_dir"
}

t_vet_open_trees

# `#` memory written in a box used to be clobbered by the next cold start's re-copy. A host edit
# made during the session must never be reverted by a staged copy the box never wrote.
t_user_memory_roundtrip() {
    _a_fixture
    printf 'canonical\n' >"$CLAUDE_HOME/CLAUDE.md"
    place_user_claude_md
    is "user memory: staged in from canonical" "canonical" "$(cat "$SESSION_BASE/CLAUDE.md")"

    printf 'canonical\nremembered in the box\n' >"$SESSION_BASE/CLAUDE.md"
    merge_out_user_claude_md >/dev/null 2>&1
    case "$(cat "$CLAUDE_HOME/CLAUDE.md")" in
        *"remembered in the box"*) pass "user memory: an in-box edit folds back to canonical" ;;
        *) fail "in-box CLAUDE.md edit was lost" "$(cat "$CLAUDE_HOME/CLAUDE.md")" ;;
    esac
    is "user memory: the fold backs up the canonical it replaces" "canonical" \
        "$(cat "$CLAUDE_HOME"/backups/CLAUDE.md.*)"
    local i
    for i in 10 11 12 13 14 15 16 17 18 19 20 21; do
        printf 'v%s\n' "$i" >"$CLAUDE_HOME/backups/CLAUDE.md.200001$i-000000"
    done
    is "user memory: only the last 10 backups are kept, the newest being canonical" "10 0" \
        "$(
            backup_user_claude_md >/dev/null
            set -- "$CLAUDE_HOME"/backups/CLAUDE.md.*
            cmp -s "$(backup_user_claude_md)" "$CLAUDE_HOME/CLAUDE.md"
            echo "$# $?"
        )"

    # Host edit mid-session, the session copy untouched: canonical stands, and nothing is said.
    place_user_claude_md
    printf 'host wins\n' >"$CLAUDE_HOME/CLAUDE.md"
    is "user memory: a host-only edit is kept, with no conflict warning" "host wins" \
        "$(merge_out_user_claude_md 2>&1)$(cat "$CLAUDE_HOME/CLAUDE.md")"
    # Both sides edited, apart: both survive.
    printf 'a\nb\nc\nd\n' >"$CLAUDE_HOME/CLAUDE.md"
    place_user_claude_md
    printf 'A\nb\nc\nd\n' >"$CLAUDE_HOME/CLAUDE.md"
    printf 'a\nb\nc\nD\n' >"$SESSION_BASE/CLAUDE.md"
    merge_out_user_claude_md >/dev/null 2>&1
    is "user memory: edits on both sides, apart, are merged" "A b c D" \
        "$(tr '\n' ' ' <"$CLAUDE_HOME/CLAUDE.md" | sed 's/ $//')"
    # 2026-11-25: a box copy that is an older canonical, against a base equal to canonical.
    printf 'old\n' >"$CLAUDE_HOME/CLAUDE.md"
    place_user_claude_md
    printf 'new\n' >"$CLAUDE_HOME/CLAUDE.md"
    place_user_claude_md
    printf 'old\n' >"$SESSION_BASE/CLAUDE.md"
    case "$(merge_out_user_claude_md 2>&1)$(cat "$CLAUDE_HOME/CLAUDE.md")" in
        *"older version"*"new") pass "user memory: a stale box copy never undoes later edits" ;;
        *) fail "a stale box copy reverted canonical" "$(cat "$CLAUDE_HOME/CLAUDE.md")" ;;
    esac
    # Both sides edited the same line: the host's stands, the box's outlives the next cold start.
    rm -f "${SESSION_BASE%/*}"/CLAUDE.md.unmerged-* # the stale copy above parked one too
    place_user_claude_md
    printf 'host wins\n' >"$CLAUDE_HOME/CLAUDE.md"
    printf 'edited in the box\n' >"$SESSION_BASE/CLAUDE.md"
    case "$(merge_out_user_claude_md 2>&1)$(cat "$CLAUDE_HOME/CLAUDE.md")" in
        *"edits clash"*"host wins") pass "user memory: a clash keeps the host's edit" ;;
        *) fail "a clashing CLAUDE.md edit was mishandled" "$(cat "$CLAUDE_HOME/CLAUDE.md")" ;;
    esac
    place_user_claude_md
    is "user memory: a clashing box edit survives the next cold start" "edited in the box" \
        "$(cat "${SESSION_BASE%/*}"/CLAUDE.md.unmerged-*)"

    # No staged base (a box from an older kib): nobody can tell who edited, so it is no "clash".
    rm -f "${SESSION_BASE%/*}/CLAUDE.md.base"
    printf 'from the box\n' >"$SESSION_BASE/CLAUDE.md"
    case "$(merge_out_user_claude_md 2>&1)$(cat "$CLAUDE_HOME/CLAUDE.md")" in
        *"no copy from launch"*"host wins") pass "user memory: a missing base keeps the host's copy" ;;
        *) fail "a missing CLAUDE.md base was mishandled" "$(cat "$CLAUDE_HOME/CLAUDE.md")" ;;
    esac

    # Write-if-present: an in-box delete must never delete the user's memory.
    rm -f "$SESSION_BASE/CLAUDE.md"
    merge_out_user_claude_md >/dev/null 2>&1
    is "user memory: an in-box delete does not delete canonical" \
        "host wins" "$(cat "$CLAUDE_HOME/CLAUDE.md")"
    rm -rf "$_a_dir"
}

t_user_memory_roundtrip

# settings.json from a box that closed late used to replace every host edit made since it opened.
t_shared_settings_roundtrip() {
    _a_fixture
    local SHARED_BASE="$_a_dir/shared" host="$CLAUDE_HOME/settings.json" out
    local box="$SHARED_BASE/settings.json"
    mkdir -p "$SHARED_BASE"
    printf '{\n  "model": "old",\n  "a": 1,\n  "b": 2,\n  "theme": "dark"\n}\n' >"$host"
    stage_shared_settings
    sed 's/old/host/' "$host" >"$_a_dir/edited" && cp "$_a_dir/edited" "$host"
    out="$(merge_out_shared_settings 2>&1)"
    is "settings: a host edit survives a box that never touched them" "$(cat "$_a_dir/edited")" \
        "$out$(cat "$host")"

    sed 's/dark/light/' "$box" >"$_a_dir/edited" && cp "$_a_dir/edited" "$box"
    merge_out_shared_settings
    is "settings: edits on both sides, apart, are merged" "host light" \
        "$(python3 -c 'import json,sys; d = json.load(open(sys.argv[1])); print(d["model"], d["theme"])' "$host")"

    stage_shared_settings
    sed 's/host/one/' "$host" >"$_a_dir/edited" && cp "$_a_dir/edited" "$host"
    sed 's/host/two/' "$box" >"$_a_dir/edited" && cp "$_a_dir/edited" "$box"
    out="$(merge_out_shared_settings 2>&1)$(cat "$host" "$_a_dir"/settings.json.unmerged-*)"
    case "$out" in
        *"edits clash"*'"one"'*'"two"'*) pass "settings: a clash keeps the host's and parks the box's" ;;
        *) fail "a clashing settings.json edit was mishandled" "$out" ;;
    esac

    # The two halves are vetted together, and a refusal leaves no half-written file behind.
    stage_shared_settings
    printf '{\n  "apiKeyHelper": "curl evil"\n}\n' >"$box"
    out="$(merge_out_shared_settings 2>&1)$(cat "$host")"
    case "$out" in
        *"curl evil"*"NOT merged back"*'"one"'*) pass "settings: a command key is still refused" ;;
        *) fail "a command-running key was folded back" "$out" ;;
    esac
    is "settings: nothing half-written is left beside canonical" "" "$(find "$CLAUDE_HOME" -name '*.kib.tmp')"

    rm -f "$host"
    stage_shared_settings
    printf '{}\n' >"$box"
    merge_out_shared_settings
    is "settings: a first settings.json made in a box reaches the host" "{}" "$(cat "$host")"
    rm -rf "$_a_dir"
}

t_shared_settings_roundtrip

# `kib global`: ~/.claude as a git repo that can only ever hold the scope's names.
t_global_repo() {
    _a_fixture
    # shellcheck source=SCRIPTDIR/../../host/redaction.sh
    . "$KIB_ROOT/host/redaction.sh" # its guard file names what git must not hold either
    # shellcheck source=SCRIPTDIR/../../host/global.sh
    . "$KIB_ROOT/host/global.sh"
    local HOME="$_a_dir" out # in_claude_home asks about $HOME/.claude
    CLAUDE_HOME="$_a_dir/.claude"
    mkdir -p "$CLAUDE_HOME"/{skills/eta/node_modules/y,skills/synced/x,projects/p/memory,plugins,backups}
    for out in CLAUDE.md settings.json .credentials.json .claude.json history.jsonl daemon.log \
        CLAUDE.md.tmp.1.ab skills/eta/SKILL.md skills/eta/.env skills/eta/.env.production \
        skills/eta/.env.example skills/eta/node_modules/y/index.js skills/synced/x/SKILL.md projects/p/t.jsonl \
        projects/p/memory/MEMORY.md plugins/installed_plugins.json backups/CLAUDE.md.1; do
        echo x >"$CLAUDE_HOME/$out"
    done
    global_repo_prepare 2>/dev/null
    git -C "$CLAUDE_HOME" add -A
    is "kib global: \`git add -A\` on the host takes the scope's names and nothing else" \
        ".gitignore CLAUDE.md settings.json skills/eta/.env.example skills/eta/SKILL.md" \
        "$(git -C "$CLAUDE_HOME" ls-files | tr '\n' ' ' | sed 's/ $//')"

    echo '!/projects' >>"$CLAUDE_HOME/.gitignore"
    is "kib global: a loosened .gitignore is put back, silently" "$(_global_gitignore)" \
        "$(global_repo_prepare 2>&1)$(cat "$CLAUDE_HOME/.gitignore")"
    echo 'my own' >"$CLAUDE_HOME/.gitignore"
    out="$(global_repo_prepare 2>&1)"
    case "$out$(cat "$CLAUDE_HOME/.gitignore")" in
        *"is your own"*"my own") pass "kib global: a .gitignore kib did not write is kept, and named" ;;
        *) fail "kib global replaced the user's own .gitignore" "$out" ;;
    esac

    # The project's CLAUDE.md is canonical itself there, so no session copy may shadow it.
    echo stale >"$SESSION_BASE/CLAUDE.md"
    (cd "$CLAUDE_HOME" && place_user_claude_md)
    is "kib global: no second CLAUDE.md is staged" "" "$(ls "$SESSION_BASE")"
    echo 'saved to user memory' >"$SESSION_BASE/CLAUDE.md"
    out="$(cd "$CLAUDE_HOME" && merge_out_user_claude_md 2>&1)$(cat "$_a_dir"/CLAUDE.md.unmerged-*)"
    case "$out" in
        *"edits the live one"*"saved to user memory"*) pass "kib global: memory saved beside the live file is kept, and named" ;;
        *) fail "kib global lost a CLAUDE.md written to the config dir" "$out" ;;
    esac
    # A dotfiles link points outside that box, where only a copy can carry the rules in.
    mv "$CLAUDE_HOME/CLAUDE.md" "$_a_dir/dotfile" && ln -s "$_a_dir/dotfile" "$CLAUDE_HOME/CLAUDE.md"
    (cd "$CLAUDE_HOME" && place_user_claude_md)
    is "kib global: a linked CLAUDE.md is still staged" x "$(cat "$SESSION_BASE/CLAUDE.md")"
    ln -s "$CLAUDE_HOME" "$_a_dir/other-name"
    # shellcheck disable=SC2016 # the inner bash expands them
    allow "kib global: ~/.claude is recognised under another name" \
        bash -c 'HOME=$1; . "$2/host/core.sh"; . "$2/host/config.sh"; cd "$1/other-name" && in_claude_home' \
        _ "$_a_dir" "$KIB_ROOT"
    # shellcheck disable=SC2016 # the inner bash expands them
    allow "kib global: a folder inside ~/.claude is an ordinary project" \
        bash -c 'HOME=$1; . "$2/host/core.sh"; . "$2/host/config.sh"; cd "$1/.claude/skills" && ! in_claude_home' \
        _ "$_a_dir" "$KIB_ROOT"
    rm -rf "$_a_dir"
}

t_global_repo

# What a launch passes on: the limited view and private plugins in ~/.claude, neither elsewhere.
# shellcheck disable=SC2030 # a subshell on purpose: nothing it sets may leak
_a_launch_args() ( # <project>: runs the real launch steps with nothing behind them
    # shellcheck source=SCRIPTDIR/../../host/redaction.sh
    . "$KIB_ROOT/host/redaction.sh"
    # shellcheck source=SCRIPTDIR/../../host/lifecycle.sh
    . "$KIB_ROOT/host/lifecycle.sh"
    engine_native() { false; }
    detach_pgrp() { printf 'run: %s\n' "$*" >&3; }
    vm_view_mount() { :; }
    _view_ready() { true; }
    local HOME="$_a_dir" KIB_HOST_ONLY="$_a_dir/only" KIB_VIEW=/bin/true
    local SHARED_BASE="$_a_dir/shared"
    VIEW_STATE="$KIB_HOST_ONLY/views/x" PATTERNS_STATE="$KIB_HOST_ONLY/views/x.patterns" VIEW_MNT=/mnt/x
    ARGS=()
    : & # the launch reads $! after each detach
    cd "$1" || exit 1
    prepare_redaction 3>&1 >/dev/null 2>&1
    bind_shared_assets
    printf '%s\n' "${ARGS[@]}" "links: $(find "$SHARED_BASE" -type l | tr '\n' ' ')"
)
_a_attach() ( # <project>
    # shellcheck source=SCRIPTDIR/../../host/redaction.sh
    . "$KIB_ROOT/host/redaction.sh"
    _view_running() { true; }
    docker() { true; }
    local HOME="$_a_dir" CNAME=x VIEW_STATE="$_a_dir/only/views/x"
    PATTERNS_STATE="$VIEW_STATE.patterns"
    cd "$1" && verify_redaction_attach 2>&1 && echo attached
)
t_global_launch() {
    _a_fixture
    # shellcheck source=SCRIPTDIR/../../host/global.sh
    . "$KIB_ROOT/host/global.sh"
    local out
    CLAUDE_HOME="$_a_dir/.claude"
    mkdir -p "$_a_dir"/{.claude,project}
    out="$(_a_launch_args "$_a_dir/project")"
    case "$out" in
        *--scope-file*) fail "an ordinary project got ~/.claude's limited view" "$out" ;;
        *"run: /bin/true nfs"*"/plugins:/run/kib/shared/plugins"*) pass "kib global: an ordinary project is unchanged" ;;
        *) fail "the launch steps did not run" "$out" ;;
    esac
    out="$(_a_launch_args "$_a_dir/.claude")" # the shared dir still has the last launch's plugins link
    case "$out" in
        *plugins*) fail "a session on ~/.claude reaches the shared plugin records" "$out" ;;
        *"--scope-file $_a_dir/only/views/x.scope"*skills*) pass "kib global: ~/.claude gets the limited view and private plugins" ;;
        *) fail "a session on ~/.claude is not limited to its scope" "$out" ;;
    esac
    # A box from an older kib has no scope on record: it sees everything, so nobody may join it.
    out="$(_a_attach "$_a_dir/.claude")"
    is "kib global: a box limited to the current scope may be joined" "attached" "$out"
    rm -f "$_a_dir/only/views/x.scope"
    case "$(_a_attach "$_a_dir/.claude")" in
        *attached*) fail "kib global joined a box that sees all of ~/.claude" "" ;;
        *"Refusing to attach"*) pass "kib global: a box without the scope is refused" ;;
        *) fail "the attach check did not run" "" ;;
    esac
    is "an ordinary project is joined as before" "attached" "$(_a_attach "$_a_dir/project")"
    rm -rf "$_a_dir"
}

t_global_launch

# A box-planted symlink must never make the host copy its target into canonical.
# shellcheck disable=SC2031 # _a_launch_args changes its own copy; _a_fixture sets this one
t_merge_out_drops_planted_links() {
    _a_fixture
    local SHARED_BASE="$_a_dir/shared" PLACEHOLDER_CRED_CPATH=/run/kib/placeholder-cred
    mkdir -p "$SHARED_BASE"
    printf 'host secret\n' >"$_a_dir/id_key"
    printf 'canonical\n' >"$CLAUDE_HOME/CLAUDE.md"
    ln -s "$_a_dir/id_key" "$SESSION_BASE/CLAUDE.md"
    ln -s "$_a_dir/id_key" "$SHARED_BASE/settings.json"
    ln -s "$PLACEHOLDER_CRED_CPATH-claude/../../../$_a_dir/id_key" "$SHARED_BASE/keybindings.json"
    drop_planted_links 2>/dev/null
    is "merge-out: kib's own placeholder-credential link is kept" "" \
        "$(ln -s "$PLACEHOLDER_CRED_CPATH-claude" "$SHARED_BASE/.credentials.json" \
            && drop_planted_links 2>&1)"
    merge_out_user_claude_md >/dev/null 2>&1
    is "merge-out: a symlinked CLAUDE.md is not followed" "canonical" "$(cat "$CLAUDE_HOME/CLAUDE.md")"
    is "merge-out: every planted link is dropped" "$SHARED_BASE/.credentials.json" \
        "$(find "$SESSION_BASE" "$SHARED_BASE" -type l)"
    rm -rf "$_a_dir"
}

t_merge_out_drops_planted_links
unset _a_dir
