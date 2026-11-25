# shellcheck shell=bash
# nvm for every bash: /etc/bash.bashrc, $BASH_ENV and the ~/.bashrc the entrypoint seeds.
# Lazy: nvm.sh defines 118 functions and Claude Code replays every captured one on EVERY Bash
# call (claude-code#31437). Lazy also keeps root's shells from reading the box-written $NVM_DIR.
_kib_nvm_link() { # <link> <node dir>: repoint the PATH link, or drop it when that is no Node
    if [ -x "$2/bin/node" ]; then mkdir -p "${1%/*}" && ln -sfn "$2" "$1"; else rm -f "$1"; fi
}
nvm() {
    if ! declare -F _kib_nvm_real >/dev/null; then # nvm.sh replaces this function: keep ours
        local wrapper
        wrapper="$(declare -f nvm)"
        # shellcheck source=/dev/null
        . /opt/nvm/nvm.sh --no-use || return
        eval "_kib_nvm_real() $(declare -f nvm | sed 1d)"
        eval "$wrapper"
    fi
    _kib_nvm_real "$@" || return
    # The last install is this project's default; $NVM_DIR/project/default is on every PATH.
    case "${1:-}" in
        install) _kib_nvm_real alias default "$(_kib_nvm_real current)" >/dev/null ;;
    esac
    case "${1:-}" in
        install | uninstall | alias | unalias)
            local default
            default="$(nvm_version_path "$(_kib_nvm_real version default)")"
            _kib_nvm_link "$NVM_DIR/project/default" "$default"
            ;;
    esac
    # This terminal's switch outlives the command: the snapshot's PATH string is frozen.
    [ -n "${KIB_NODE_CURRENT:-}" ] || return 0
    case "${1:-}" in
        install | use) _kib_nvm_link "$KIB_NODE_CURRENT" "${NVM_BIN%/bin}" ;;
    esac
}
