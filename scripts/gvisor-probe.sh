#!/usr/bin/env bash
# Linux host (x86_64), rootless Docker: probes for kib's gVisor build (microvm.md, /proc walkers).
# Builds the working tree's host/gvisor/*.patch exactly as kib does, as a probe runtime to compare
# against kib's registered one before bumping it. Every host process of a box shares its sentry's
# fd table, so a /proc walker (Portmaster, kded, lsof) reads (stub groups + helpers) × fds per box.
#   scripts/gvisor-probe.sh install     build the probe gVisor and register it
#   scripts/gvisor-probe.sh pool        same bursts in kib's runtime and the probe: groups, helpers, fds
#   scripts/gvisor-probe.sh live        kib's running boxes now: runtime, groups, helpers, fds
#   scripts/gvisor-probe.sh uninstall   unregister the probe and delete its build
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
eval "$(grep -E '^(GVISOR_VERSION|GVISOR_COMMIT|GOLANG_IMAGE|GVISOR_FLAGS|GVISOR_RUNTIME)=' "$ROOT/host/vm.sh")"
KIB="$GVISOR_RUNTIME"
PROBE=kib-gvisor-probe
DIR="${XDG_DATA_HOME:-$HOME/.local/share}/keep-it-in-your-box/gvisor/probe"
CFG="$HOME/.config/docker/daemon.json"
ROUNDS=3

reload_docker() { kill -HUP "$(pgrep -u "$(id -u)" -x dockerd)" && sleep 2; }
need() { # <runtime…>
    local rt
    for rt; do
        docker info --format '{{json .Runtimes}}' | grep -q "\"$rt\"" \
            || { echo "runtime $rt missing: run $0 install (or launch kib) first" >&2 && exit 1; }
    done
}
box() { # <name> <runtime>: a fresh idle box, removed on exit
    local name=$1 rt=$2
    docker rm -f "$name" >/dev/null 2>&1 || true
    BOXES+=("$name") # before the run, so a box that fails to start is removed too
    docker run -d --name "$name" --runtime "$rt" --network none --entrypoint sleep \
        keep-it-in-your-box infinity >/dev/null
}
BOXES=()
trap '[ ${#BOXES[@]} = 0 ] || docker rm -f "${BOXES[@]}" >/dev/null 2>&1' EXIT

install() {
    local sha
    [ "$(uname -m)" = x86_64 ] || { echo "x86_64 only (the pinned sha in host/vm.sh)" >&2 && exit 1; }
    sha="$(awk '/x86_64\)/ { print $3; exit }' "$ROOT/host/vm.sh")"
    echo "1/2 building the probe gVisor in $DIR with host/gvisor/*.patch"
    rm -rf "$DIR"
    bash "$ROOT/host/gvisor-install.sh" "$DIR" "$GVISOR_VERSION" "$sha" "$GVISOR_COMMIT" "$GOLANG_IMAGE"
    echo "2/2 registering $PROBE in $CFG, reloading Docker"
    # shellcheck disable=SC2086 # GVISOR_FLAGS is a word list
    "$DIR/runsc" install --config_file="$CFG" --runtime="$PROBE" -- $GVISOR_FLAGS --ignore-cgroups
    reload_docker
}

uninstall() {
    "$DIR/runsc" uninstall --config_file="$CFG" --runtime="$PROBE" || true
    reload_docker
    rm -rf "$DIR"
}

# <sentry pid> → "groups helpers zombies": stub groups are the sentry's children, helpers theirs.
stub_counts() {
    ps -e -o pid=,ppid=,stat=,comm= | awk -v root="$1" '
        { parent[$1] = $2; stat[$1] = $3; comm[$1] = $4 }
        END {
            for (pid in parent) {
                if (pid == root || comm[pid] != "gvisor_sentry") continue
                up = parent[pid]
                while (up in parent && up != root && up > 1) up = parent[up]
                if (up != root) continue
                if (parent[pid] == root) groups++; else helpers++
                if (stat[pid] ~ /^Z/) zombies++
            }
            print groups + 0, helpers + 0, zombies + 0
        }'
}

report() { # <label> <box>
    local pid c fds
    pid="$(docker inspect -f '{{.State.Pid}}' "$2")"
    read -r -a c <<<"$(stub_counts "$pid")"
    fds="$(find "/proc/$pid/fd" -mindepth 1 | wc -l)"
    printf '  %-9s groups %4s  helpers %4s  zombies %2s  fds %5s  walk %7s links  RSS %4s MiB\n' \
        "$1" "${c[0]}" "${c[1]}" "${c[2]}" "$fds" "$(((c[0] + c[1]) * fds))" \
        "$(($(ps -o rss= -p "$pid") / 1024))"
}

# Six processes at once, each hashing on 8 threads: hashlib drops the GIL, so all run at once.
THREADS_PY='import hashlib, threading
data = b"x" * (64 << 20)
ts = [threading.Thread(target=hashlib.sha256, args=(data,)) for _ in range(8)]
[t.start() for t in ts]
[t.join() for t in ts]'

pool() {
    need "$KIB" "$PROBE"
    box "pool-kib" "$KIB" && box "pool-probe" "$PROBE"
    echo "Idle boxes:"
    report kib pool-kib && report probe pool-probe
    for round in $(seq "$ROUNDS"); do
        echo "Round $round/$ROUNDS: 200 processes at once, 6×8 threaded hashers, a 50-way pipeline"
        for b in pool-kib pool-probe; do
            docker exec "$b" bash -c "for i in \$(seq 200); do sleep 2 & done; wait
                for i in 1 2 3 4 5 6; do python3 -c '$THREADS_PY' & done; wait
                seq 400 | xargs -P 50 -I{} sh -c 'echo {} | sha256sum >/dev/null'" \
                || echo "  ❌ workload failed in $b"
        done
        sleep 2 # let released stubs settle
        report kib pool-kib && report probe pool-probe
    done
    echo "Expect: no zombies; groups, helpers, fds and RSS flat across rounds."
}

live() {
    local b
    for b in $(docker ps --format '{{.Names}}' | grep -E '^kib-.*-[0-9a-f]{8}$'); do
        echo "$b on $(docker inspect -f '{{.HostConfig.Runtime}}' "$b")"
        report now "$b"
    done
}

case "${1:-}" in
    install | pool | live | uninstall) "$@" ;;
    *) sed -n '2,10s/^# \{0,1\}//p' "$0" >&2 && exit 2 ;;
esac
