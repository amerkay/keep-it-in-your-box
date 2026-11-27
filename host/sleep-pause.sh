#!/usr/bin/env bash
# Pauses the box while the host sleeps (LINUX, no-VM engines), so gVisor's clock updater is parked
# when the host suspends: a parked updater recalibrates before its first read after wake, instead
# of serving a stale "now + the whole sleep" that freezes every timeout in the box. (sleep-guard.md)
#
# Usage: sleep-pause.sh <container-name>
#   SLEEP_PAUSE_PARK=3   seconds paused before the suspend may proceed; the updater parks after
#                        one clock-quiet interval of 1 s. Stay under logind's InhibitDelayMaxSec (5).
CONTAINER="${1:?Usage: sleep-pause.sh <container-name>}"
PARK="${SLEEP_PAUSE_PARK:-3}"
HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/portable.sh
. "$HOST_DIR/portable.sh" || exit 1 # notify_desktop

LOCK="" MON="" EV="$(mktemp -d)"
mkfifo "$EV/fifo" || exit 1

# A delay lock makes logind wait for us before it suspends. WHO is never `claude-code`: the sleep
# guard reads any lock with that token as another kib session working.
hold() {
    systemd-inhibit --what=sleep --mode=delay --who=kib-pause \
        --why="pausing $CONTAINER while asleep" sleep infinity &
    LOCK=$!
}

# Another terminal on this box runs its own copy, so judge by the state, not the exit code.
set_paused() { # <true|false>
    for _ in 1 2 3; do
        [ "$(docker inspect -f '{{.State.Paused}}' "$CONTAINER" 2>/dev/null)" = "$1" ] && return 0
        if [ "$1" = true ]; then docker pause "$CONTAINER"; else docker unpause "$CONTAINER"; fi \
            >/dev/null 2>&1
    done
    [ "$(docker inspect -f '{{.State.Paused}}' "$CONTAINER" 2>/dev/null)" = "$1" ]
}

cleanup() {
    kill "$LOCK" "$MON" 2>/dev/null
    set_paused false || true
    rm -rf "$EV"
    exit 0
}
trap cleanup EXIT HUP TERM INT

gdbus monitor --system --dest org.freedesktop.login1 --object-path /org/freedesktop/login1 \
    >"$EV/fifo" 2>/dev/null &
MON=$!
hold
while read -r line; do
    case "$line" in
        *'PrepareForSleep (true'*)
            if set_paused true; then
                sleep "$PARK"
            else
                notify_desktop normal "kib: could not pause $CONTAINER" \
                    "It may freeze after this sleep (gVisor clock bug)."
            fi
            kill "$LOCK" 2>/dev/null
            ;;
        *'PrepareForSleep (false'*)
            # Lock first: a lid that bounces shut right after wake must wait for the next pause.
            hold
            set_paused false || notify_desktop critical "kib: $CONTAINER is still paused" \
                "Unpause it: docker unpause $CONTAINER"
            ;;
    esac
done <"$EV/fifo"
