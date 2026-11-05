#!/bin/bash
# Docker's HEALTHCHECK runs this with no terminal and no guarantee that TERM is
# set, so it sources nothing: _info and tput need working terminfo data.
#
# The two defaults repeat scripts/_env.sh, which this cannot source. Keep them in
# sync by hand: drift here reports a healthy container as unhealthy.
STATE="${IBCP_HEALTH_FILE:-/tmp/ibcpa.state}"
MAX_AGE="${IBCP_HEALTH_MAX_AGE:-180}"

if [ ! -r "$STATE" ]; then
    printf 'no state file at %s\n' "$STATE"
    exit 1
fi

status=$(sed -n 's/^status=//p' "$STATE" | head -1)
updated=$(sed -n 's/^updated=//p' "$STATE" | head -1)
case "$updated" in
    '' | *[!0-9]*) updated=0 ;;
esac

# A loop that stopped taking polls is not a healthy container, whatever the last
# cycle wrote down, so freshness is checked before the state itself.
age=$(( $(date +%s) - updated ))
if [ "$age" -gt "$MAX_AGE" ]; then
    printf 'stale: last check %ss ago (state %s)\n' "$age" "${status:-unknown}"
    exit 1
fi

if [ "$status" != AUTHENTICATED ]; then
    printf 'not ready: %s\n' "${status:-unknown}"
    exit 1
fi

printf 'ready: %s\n' "$status"
exit 0
