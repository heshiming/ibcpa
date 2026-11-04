#!/bin/bash

if [ ! -z "$IB_TIMEZONE" ]; then
    sudo ln -fs /usr/share/zoneinfo/${IB_TIMEZONE// /_} /etc/localtime
    sudo dpkg-reconfigure -f noninteractive tzdata >/dev/null 2>&1
fi

source $(dirname "$BASH_SOURCE")/_env.sh
source $(dirname "$BASH_SOURCE")/_utils.sh
source $(dirname "$BASH_SOURCE")/_session.sh
source $(dirname "$BASH_SOURCE")/_run_socat.sh
source $(dirname "$BASH_SOURCE")/_install_ibcp.sh
source $(dirname "$BASH_SOURCE")/_run_ibcp.sh

MSG="------------------------------------------------
 Manager Startup / $(date)
------------------------------------------------
"
_info "$MSG"

_run_socat

INSTALLED=''

# Try installation 10 times
trial=0
while [ $trial -lt 10 ] ; do
    trial=$[$trial+1]
    _install_ibcp "$trial"
    install_status=$?
    if [ $install_status -eq 0 ]; then
        INSTALLED=true
        break
    fi
    _info "• manager will retry installation in 60s ($[$trial+1] of 10) ...\n"
    _sleep 60
done

if [ "$INSTALLED" = true ] ; then
    _run_ibcp
else
    _info "• manager is shutting down due to installation failure.\n"
fi
