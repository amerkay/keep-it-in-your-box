#!/usr/bin/env bash
# `kib global`: a session on ~/.claude itself, where git tracks your own rules, skills and
# settings. The files stay where Claude reads them, so there is no second copy to keep in step.
#
# What that session sees, and what git may commit, is one list: guest/policy/claude-home.scope.
# The view enforces it for any session opened there, `cd ~/.claude && kib` too (in_claude_home).
#
# Reads: KIB_ROOT CLAUDE_HOME KIB_GUARD_FILE_HOST

KIB_SCOPE_FILE="$KIB_ROOT/guest/policy/claude-home.scope"
KIB_IGNORE_MARK="# Written by kib from its claude-home.scope: edits here are overwritten."

# Everything ignored but the scope's names, so `git add -A` on the host, where nothing is hidden,
# cannot pick up a transcript or a login. Patterns are only ever temp files: never committed.
_global_gitignore() {
    printf '%s\n/*\n' "$KIB_IGNORE_MARK"
    sed -n -e 's/[[:space:]]*#.*//' -e '/^$/d' -e '/^\[/d' -e '/[*?]/d' -e '/^\.git$/d' \
        -e 's|^|!/|p' "$KIB_SCOPE_FILE"
    printf '%s\n' "# Claude's own: skills synced from claude.ai, and its bin." /skills/synced/ /skills/.trash/ \
        "# Never in git at any depth: installed packages, and what kib redacts." \
        node_modules/ .venv/ __pycache__/
    sed -n -e '1,/^\[redact\]/d' -e '/^#/d' -e '/^$/d' -e p "$KIB_GUARD_FILE_HOST"
}

# Makes ~/.claude a git repo the first time, and keeps kib's .gitignore current. Runs on the host:
# the session itself may not write that file.
global_repo_prepare() {
    local ignore="$CLAUDE_HOME/.gitignore" want
    if [ ! -e "$CLAUDE_HOME/.git" ]; then
        git -c init.defaultBranch=main init -q --template= "$CLAUDE_HOME" || die "could not make $CLAUDE_HOME a git repo."
        echo "🆕 kib: $CLAUDE_HOME is now a git repo. Nothing is committed yet." >&2
    fi
    want="$(_global_gitignore)"
    if [ -e "$ignore" ] && ! grep -qF "$KIB_IGNORE_MARK" "$ignore"; then
        warn "$ignore is your own, so kib left it alone. It must ignore everything but your own" \
            "files, or \`git add -A\` on the host commits transcripts. kib's version:" \
            "$(printf '%s\n' "$want" | sed 's/^/    /')"
        return 0
    fi
    [ "$want" = "$(cat "$ignore" 2>/dev/null)" ] && return 0
    if ! printf '%s\n' "$want" >"$ignore.kib.tmp" || ! mv -f "$ignore.kib.tmp" "$ignore"; then
        die "could not write $ignore, which keeps transcripts and logins out of git."
    fi
}
