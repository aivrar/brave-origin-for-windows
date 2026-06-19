#!/bin/bash
# Brave Origin Nightly start — launches Xtigervnc, openbox, Brave, the control
# sidecar, and websockify (which bridges HTTP+WebSocket on 9611 → RFB on 5901).
# Every service's output is redirected to its own file in /root/.vnc/ so the
# app's Logs tab (served by control.py) can show everything that's happening.

mkdir -p /root/.vnc /opt/brave-ui /run

# Start-script output itself goes to start.log so the Logs tab sees boot steps.
exec > >(tee -a /root/.vnc/start.log) 2>&1
echo
echo "[brave/start] === $(date -Iseconds) ==="

# Belt-and-suspenders cleanup of anything left behind from a previous run.
pkill -9 Xtigervnc 2>/dev/null || true
pkill -9 openbox   2>/dev/null || true
pkill -9 brave     2>/dev/null || true
fuser -k 9611/tcp 5901/tcp 9612/tcp 2>/dev/null || true
sleep 1

# Recursive-mirror guard: block loopback traffic to the UI ports. The Windows
# webview reaches us through the WSL VM's external NIC (172.30.x.x), so it's
# unaffected — but anything *inside* the distro (Brave's address bar, curl,
# random process) trying http://localhost:9611 gets connection-refused and
# can't trigger the "camera-pointed-at-a-TV" feedback loop where Brave renders
# a view of its own display. iptables stderr is captured so an iptables-legacy
# vs iptables-nft mismatch shows up in start.log instead of silently disabling
# the guard.
if command -v iptables >/dev/null 2>&1; then
    iptables -D INPUT -i lo -p tcp --dport 9611 -j REJECT 2>/dev/null || true
    iptables -D INPUT -i lo -p tcp --dport 9612 -j REJECT 2>/dev/null || true
    ipt_err=$( { iptables -I INPUT -i lo -p tcp --dport 9611 -j REJECT && \
                 iptables -I INPUT -i lo -p tcp --dport 9612 -j REJECT; } 2>&1 )
    ipt_rc=$?
    if [ $ipt_rc -eq 0 ]; then
        echo "[brave/start] blocked lo -> 9611/9612 (mirror guard active)"
    else
        echo "[brave/start] WARNING: iptables rule install failed (exit $ipt_rc) — mirror guard INACTIVE"
        [ -n "$ipt_err" ] && echo "[brave/start]   iptables said: $ipt_err"
    fi
else
    echo "[brave/start] WARNING: iptables not installed — mirror guard inactive"
fi

# Fresh per-run service logs (but keep setup.log + update.log, which accumulate
# across runs — the user wants historical context for installs/updates).
rm -f /root/.vnc/Xtigervnc.log /root/.vnc/openbox.log /root/.vnc/brave.log \
      /root/.vnc/websockify.log /root/.vnc/control.log \
      /root/.vnc/*.pid /tmp/.X1-lock

# Configure browser audio through WSLg's PulseAudio bridge when available.
ensure_audio_support() {
    if [ ! -S /mnt/wslg/PulseServer ]; then
        echo "[brave/start] audio: WSLg PulseAudio socket not found; browser sound unavailable"
        return
    fi

    export PULSE_SERVER=unix:/mnt/wslg/PulseServer
    export XDG_RUNTIME_DIR=/mnt/wslg/runtime-dir
    echo "[brave/start] audio: using $PULSE_SERVER"

    missing_audio_pkgs=""
    for pkg in libpulse0 pulseaudio-utils libasound2-plugins; do
        if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed"; then
            missing_audio_pkgs="$missing_audio_pkgs $pkg"
        fi
    done

    if [ -n "$missing_audio_pkgs" ]; then
        echo "[brave/start] audio: installing missing packages:$missing_audio_pkgs"
        apt-get update -qq
        if ! apt-get install -y -qq --no-install-recommends $missing_audio_pkgs; then
            echo "[brave/start] WARNING: audio package install failed; browser sound may not work"
            return
        fi
    fi

    mkdir -p /etc/pulse/client.conf.d
    cat > /etc/pulse/client.conf.d/99-wslg.conf <<'EOF'
default-server = unix:/mnt/wslg/PulseServer
autospawn = no
EOF

    cat > /etc/asound.conf <<'EOF'
pcm.!default {
    type pulse
}

ctl.!default {
    type pulse
}
EOF

    if command -v pactl >/dev/null 2>&1; then
        if pactl info >/tmp/brave-pactl-info 2>&1; then
            pulse_server_name=$(awk -F': ' '/Server Name/ {print $2}' /tmp/brave-pactl-info | head -1)
            default_sink=$(pactl get-default-sink 2>/dev/null || true)
            echo "[brave/start] audio: PulseAudio reachable (${pulse_server_name:-unknown}, sink ${default_sink:-unknown})"
        else
            echo "[brave/start] WARNING: PulseAudio socket exists but pactl cannot connect"
            sed 's/^/[brave/start]   pactl: /' /tmp/brave-pactl-info 2>/dev/null || true
        fi
        rm -f /tmp/brave-pactl-info
    fi
}

ensure_audio_support

# Save our PID so stop.sh can walk the process tree from here.
echo $$ > /run/brave.pid
echo "[brave/start] pid=$$"

# Pull the fresh UI wrapper (iframe + tabs + banner) from the app folder so
# the author can edit index.html on disk and see changes on next start without
# re-running setup.sh. Stamp a per-launch API token into the staged copy so
# random localhost webpages cannot call the control sidecar.
API_TOKEN=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
if [ -z "$API_TOKEN" ]; then
    API_TOKEN="$(date +%s%N)"
fi
printf '%s' "$API_TOKEN" > /run/brave-api-token
chmod 600 /run/brave-api-token
sed "s|__BRAVE_API_TOKEN__|$API_TOKEN|g" /opt/app/index.html > /opt/brave-ui/index.html
echo "[brave/start] UI wrapper staged at /opt/brave-ui/index.html"

# WSLg bind-mounts /tmp/.X11-unix read-only, so Xtigervnc's default unix socket
# creation fails ("Mode of /tmp/.X11-unix should be set to 1777"). -nolisten
# unix skips socket creation entirely; the server listens only on TCP :5901.
echo "[brave/start] launching Xtigervnc :1"
Xtigervnc :1 \
    -geometry 1100x750 \
    -depth 24 \
    -SecurityTypes None \
    -localhost yes \
    -desktop Brave \
    -nolisten unix \
    > /root/.vnc/Xtigervnc.log 2>&1 &
sleep 2

# Hard-fail if Xtigervnc didn't come up — otherwise openbox/brave/websockify
# would all cheerfully launch against a dead display and we'd print
# "ALL SERVICES UP" while the user sees a blank noVNC disconnect screen.
if ! pgrep -x Xtigervnc >/dev/null 2>&1; then
    echo "[brave/start] FATAL: Xtigervnc did not start"
    echo "[brave/start] --- last 20 lines of /root/.vnc/Xtigervnc.log ---"
    tail -20 /root/.vnc/Xtigervnc.log 2>/dev/null || echo "[brave/start] (log missing)"
    exit 1
fi

echo "[brave/start] launching openbox"
DISPLAY=:1 openbox > /root/.vnc/openbox.log 2>&1 &
sleep 1

# Scrub Brave's session + cache state so it can't mirror itself.
#
# Three separate things have to be cleared:
#
#   1. Session files (Current/Last Session/Tabs + Sessions/) — these hold the
#      URL list the last tab had open. Deleting them kills the "Restore pages?"
#      bubble and prevents the crashed-session restore path.
#
#   2. Preferences.session.restore_on_startup — this is what Chrome actually
#      reads to decide whether to reopen last-session URLs on startup,
#      independently of the Session files. Set to 5 = "open New Tab page".
#      Without this, even a cleared Session will still try to load whatever
#      URL the user last visited via Chrome's "Continue where you left off"
#      feature.
#
#   3. Cache + Code Cache + GPUCache — Chrome's disk cache will serve a
#      stale copy of http://localhost:9611/ even after iptables starts
#      rejecting connections, which is exactly how the recursive mirror came
#      back: the HTML loads from cache, the JS iframe tries a brand-new
#      WebSocket (uncacheable) which hits the firewall, and we end up with
#      two layers of UI stacked on top of each other. Wipe the cache and the
#      cached mirror content is gone.
BRAVE_PROFILE=/root/brave-data/Default
if [ -d "$BRAVE_PROFILE" ]; then
    rm -f  "$BRAVE_PROFILE"/Current\ Session "$BRAVE_PROFILE"/Current\ Tabs \
           "$BRAVE_PROFILE"/Last\ Session    "$BRAVE_PROFILE"/Last\ Tabs
    rm -rf "$BRAVE_PROFILE/Sessions" \
           "$BRAVE_PROFILE/Cache" \
           "$BRAVE_PROFILE/Code Cache" \
           "$BRAVE_PROFILE/GPUCache"

    if [ -f "$BRAVE_PROFILE/Preferences" ]; then
        python3 - "$BRAVE_PROFILE/Preferences" <<'PYEOF' 2>/dev/null || true
import json, sys
p = sys.argv[1]
with open(p) as f: d = json.load(f)
d.setdefault("profile", {})["exit_type"]       = "Normal"
d["profile"]["exited_cleanly"]                 = True
d.setdefault("session", {})["restore_on_startup"] = 5   # 5 = always open NTP
d["session"]["startup_urls"]                   = []
d["session"]["urls_to_restore_on_startup"]     = []
with open(p, "w") as f: json.dump(d, f)
PYEOF
    fi
    echo "[brave/start] scrubbed Brave session + cache state"
fi

# Brave flags:
#   --no-sandbox:             user-namespace sandbox needs CAP_SYS_ADMIN (not in WSL2)
#   --disable-gpu:            no hw GL inside Xvnc
#   --disable-dev-shm-usage:  WSL2's /dev/shm is small — can crash renderers
#   --test-type:              suppresses the yellow "unsupported command-line flag" infobar
#   --disable-session-crashed-bubble: extra belt for the "Restore pages?" prompt
#   --no-default-browser-check / --no-first-run: skip onboarding noise
echo "[brave/start] launching brave-origin-nightly"
DISPLAY=:1 brave-origin-nightly \
    --no-sandbox \
    --test-type \
    --no-first-run \
    --no-default-browser-check \
    --disable-session-crashed-bubble \
    --disable-gpu \
    --disable-dev-shm-usage \
    --disable-features=UseOzonePlatform \
    --start-maximized \
    --user-data-dir=/root/brave-data \
    > /root/.vnc/brave.log 2>&1 &
sleep 2

# Control sidecar — /api/shutdown, /api/update, /api/logs, /api/settings.
# Binds 0.0.0.0:9612 so Windows-side WebView2 can reach it via WSL localhost
# forwarding (see control.py header).
echo "[brave/start] launching control sidecar on 9612"
python3 /opt/app/control.py 9612 > /root/.vnc/control.log 2>&1 &
sleep 1

echo "[brave/start] ========================================"
echo "[brave/start] ALL SERVICES UP — BRAVE IS LIVE"
echo "[brave/start]   Xtigervnc            (display :1, RFB 5901)"
echo "[brave/start]   openbox              (window manager)"
echo "[brave/start]   brave-origin-nightly (on display :1)"
echo "[brave/start]   control.py           (app API on 9612)"
echo "[brave/start]   websockify           (UI + VNC WebSocket on 9611)"
echo "[brave/start] ----"
echo "[brave/start] start.log ends here because bash is about to exec into"
echo "[brave/start] websockify, which is the foreground process from now on."
echo "[brave/start] For ongoing output switch the Source dropdown to one of:"
echo "[brave/start]   websockify  — HTTP + WebSocket access log"
echo "[brave/start]   brave       — Chromium stdout/stderr"
echo "[brave/start]   control     — sidecar API access log"
echo "[brave/start] Or open the Brave tab above to use the browser."
echo "[brave/start] ========================================"
# websockify is the foreground process. When it dies (or is killed by stop.sh),
# start.sh exits and the parent bash session terminates — which is the natural
# signal that the app is down.
exec websockify --web=/opt/brave-ui 0.0.0.0:9611 localhost:5901 \
    > /root/.vnc/websockify.log 2>&1
