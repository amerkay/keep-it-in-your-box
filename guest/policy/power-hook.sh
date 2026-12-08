#!/bin/sh
# Tells Claude the laptop's power state: at every SessionStart (arg `start`), then only when it
# switches between battery and plugged in. Written by the host's sleep guard; silent without it.
file="${KIB_POWER_FILE:-/run/kib/power/state}"
state="$(cat "$file" 2>/dev/null)" && [ -n "$state" ] || exit 0
seen="/tmp/kib-power-seen.${KIB_SESSION_TAG:-none}"
source="${state%%,*}" # the percentage alone changes every few minutes; not worth a line
[ "${1:-}" = start ] || [ "$source" != "$(cat "$seen" 2>/dev/null)" ] || exit 0
printf '%s\n' "$source" >"$seen" 2>/dev/null
echo "Laptop power: $state (live: cat $file)."
