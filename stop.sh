#!/bin/bash
# Nuclear shutdown for the Brave app — kills every process this app spawned.
# Safe to run stand-alone or from the control sidecar.
#
# Strategy (belt-and-suspenders, in order):
#   1. Walk the process tree from /run/brave.pid down — catches every child
#      that start.sh spawned (including anything that reparented to init).
#   2. fuser -k on our ports — catches anything holding 9611/5901/9612 that
#      somehow escaped the tree (daemons that called setpgrp/setsid).
#   3. pkill -9 by short name — final paranoia net for Xtigervnc/openbox/brave.
#   4. Remove the stale X1 lock so the next start doesn't trip on it.

set +e

# stop.sh is typically launched by control.py which is itself a descendant of
# the target tree — so the recursive walk will hit our own PID (and that of
# pgrep, which is our child while it runs). Skip both.
SELF_PID=$$
kill_tree() {
    local pid=$1
    [ -z "$pid" ] && return
    [ "$pid" = "$SELF_PID" ] && return
    local children
    children=$(pgrep -P "$pid" 2>/dev/null)
    for c in $children; do
        [ "$c" = "$SELF_PID" ] && continue
        kill_tree "$c"
    done
    kill -KILL "$pid" 2>/dev/null
}

# 1. Walk the tree from the saved start.sh PID
if [ -f /run/brave.pid ]; then
    ROOT_PID=$(cat /run/brave.pid 2>/dev/null)
    kill_tree "$ROOT_PID"
    rm -f /run/brave.pid
fi

# 2. Nuke anything still holding our ports
fuser -k 9611/tcp 5901/tcp 9612/tcp 2>/dev/null

# 3. Short-name sweep for stragglers
pkill -9 Xtigervnc 2>/dev/null
pkill -9 openbox   2>/dev/null
pkill -9 brave     2>/dev/null

# 4. Clean stale X lock
rm -f /tmp/.X1-lock

exit 0
