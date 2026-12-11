#!/usr/bin/env bash
# Probe: is kded6's inotify module (a /proc/*/fd walk every 10 min) what pins kded6?
# Host-side, Linux, read-only. Step 4 asks kded6 to run one refresh and times it.
set -u
step() { printf '\n[%s/4] %s\n' "$1" "$2"; }

# Reads every fd link under the given /proc/<pid> dirs, like the module does; prints a summary.
walk() {
    local label=$1 start=$SECONDS
    shift
    printf '%s\n' "$@" | sed 's|$|/fd|' | xargs sh -c 'find "$@" -maxdepth 1 -type l -printf "%l\n" 2>/dev/null' _ \
        | awk -v label="$label" -v start="$start" '
			NR % 200000 == 0 { printf "\r  %s: %d fds read…", label, NR > "/dev/stderr"; fflush("/dev/stderr") }
			$0 == "anon_inode:inotify" { inotify++ }
			END { printf "\r  %-10s %9d fds, %5d inotify\n", label ":", NR, inotify }'
    echo "  took $((SECONDS - start)) s"
}

step 1 "Is the inotify module loaded in kded6?"
busctl --user --timeout=5 call org.kde.kded6 /kded org.kde.kded6 loadedModules | grep -qw '"inotify"' && echo "  loaded" || echo "  NOT loaded"

step 2 "Processes the walk visits"
stub_pids=$(pgrep -x gvisor_sentry | sed 's|^|/proc/|')
mapfile -t all_dirs < <(printf "%s\n" /proc/[0-9]*)
other_dirs=$(printf '%s\n' "${all_dirs[@]}" | grep -vxFf <(printf "%s\n" "$stub_pids"))
echo "  ${#all_dirs[@]} processes, $(grep -c . <<<"$stub_pids") of them gVisor stubs"

step 3 "Cost of one walk: everything vs without the stubs"
walk "all" "${all_dirs[@]}"
# shellcheck disable=SC2086 # one dir per word is intended
walk "no-stubs" $other_dirs

step 4 "Ask kded6 to run one inotify refresh, timed (gives up at 25 s)"
# Calling /modules/inotify loads the module on demand, so never call it when it is not loaded.
start=$SECONDS
if ! busctl --user --timeout=5 call org.kde.kded6 /kded org.kde.kded6 loadedModules | grep -qw '"inotify"'; then
    echo "  inotify module not loaded (or kded6 did not answer) — skipping the refresh"
elif busctl --user --timeout=25 call org.kde.kded6 /modules/inotify org.kde.inotify refresh; then
    echo "  refresh took $((SECONDS - start)) s"
else
    echo "  no reply after $((SECONDS - start)) s: kded6 is still walking."
    echo "  Recover with: systemctl --user restart plasma-kded6"
fi
top -b -n1 | grep -w kded6
