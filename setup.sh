#!/bin/bash
# Brave Origin Nightly setup — runs once inside linbox-Brave after provisioning.
# Idempotent: re-running short-circuits if already installed.
#
# All output is tee'd to /root/.vnc/setup.log so the Logs tab in the app UI
# can show the full install transcript.
#
# Ordering is deliberate:
#   1. preflight (connectivity + disk)
#   2. apt-get update + install ALL packages (including curl)
#   3. THEN use curl to grab the Brave keyring and .deb
#
# Earlier versions did the keyring download first and only worked by accident
# because the Ubuntu base rootfs happens to ship with curl — that's not a
# guarantee. The current order works on a truly minimal rootfs too.
set -e

mkdir -p /root/.vnc
exec > >(tee -a /root/.vnc/setup.log) 2>&1
echo "[brave/setup] === $(date -Iseconds) ==="

# --- fast short-circuit if already installed --------------------------------
if [ -f /opt/.brave-installed ] && command -v brave-origin-nightly >/dev/null 2>&1; then
    echo "[brave/setup] already installed: $(brave-origin-nightly --version)"
    exit 0
fi

# --- preflight: connectivity ------------------------------------------------
# This app needs GitHub on first launch to fetch the Brave Origin Nightly .deb.
# Use curl if available; otherwise fall back to a raw TCP connect via bash's
# /dev/tcp pseudo-device, so an extremely minimal rootfs (no curl yet) still
# gives a clear error instead of failing cryptically deep inside apt.
echo "[brave/setup] preflight: checking connectivity to api.github.com ..."
if command -v curl >/dev/null 2>&1; then
    if ! curl -fsS --max-time 5 https://api.github.com/zen >/dev/null 2>&1; then
        echo "[brave/setup] ERROR: api.github.com is unreachable."
        echo "[brave/setup]        This app needs GitHub access on first launch"
        echo "[brave/setup]        to download Brave Origin Nightly (~120 MB)."
        echo "[brave/setup]        Reconnect and try again."
        exit 2
    fi
else
    if ! (exec 3<>/dev/tcp/api.github.com/443) 2>/dev/null; then
        echo "[brave/setup] ERROR: cannot reach api.github.com on 443."
        echo "[brave/setup]        This app needs GitHub access on first launch"
        echo "[brave/setup]        to download Brave Origin Nightly (~120 MB)."
        echo "[brave/setup]        Reconnect and try again."
        exit 2
    fi
    exec 3>&- 3<&-
fi
echo "[brave/setup] preflight: connectivity OK"

# --- preflight: disk space --------------------------------------------------
# Brave + Chromium runtime, TigerVNC, noVNC and Python deps together need
# roughly 1.5 GB. Warn at 2 GB to leave breathing room.
avail_kb=$(df --output=avail / 2>/dev/null | tail -1 | tr -d ' ')
if [ -n "$avail_kb" ] && [ "$avail_kb" -lt 2000000 ]; then
    avail_mb=$((avail_kb / 1024))
    echo "[brave/setup] ERROR: less than 2 GB free on / (only ${avail_mb} MB)."
    echo "[brave/setup]        Brave + deps need ~1.5 GB. Free some space and retry."
    exit 2
fi
echo "[brave/setup] preflight: disk space OK"

export DEBIAN_FRONTEND=noninteractive

# --- apt-get: packages first, so curl is guaranteed --------------------------
echo "[brave/setup] installing display server + window manager + noVNC + iptables"
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
    tigervnc-standalone-server tigervnc-common \
    novnc websockify \
    openbox xterm dbus-x11 \
    curl ca-certificates xauth \
    libpulse0 pulseaudio-utils libasound2-plugins \
    x11-utils \
    iptables psmisc

# --- Brave nightly apt repo + keyring ---------------------------------------
# brave-keyring is a tiny package that installs Brave's gpg key. It's only
# published in Brave's own apt repo, not Ubuntu's. We need it as a dependency
# of the brave-origin-nightly .deb we install from GitHub below, so we add the
# repo and pull *only* the keyring package from it.
echo "[brave/setup] adding Brave nightly apt repo (for brave-keyring dependency)"
curl -fsSL https://brave-browser-apt-nightly.s3.brave.com/brave-browser-nightly-archive-keyring.gpg \
    -o /usr/share/keyrings/brave-browser-nightly-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/brave-browser-nightly-archive-keyring.gpg arch=amd64] https://brave-browser-apt-nightly.s3.brave.com/ stable main" \
    > /etc/apt/sources.list.d/brave-browser-nightly.list
apt-get update -qq
apt-get install -y -qq brave-keyring

# --- Brave Origin Nightly .deb from GitHub Releases -------------------------
echo "[brave/setup] fetching latest brave-origin-nightly amd64 .deb from GitHub"
BRAVE_URL=$(curl -fsSL "https://api.github.com/repos/brave/brave-browser/releases?per_page=30" \
    | grep -oE 'https://[^"]+brave-origin-nightly_[0-9.]+_amd64\.deb' \
    | head -1)
if [ -z "$BRAVE_URL" ]; then
    echo "[brave/setup] ERROR: could not locate brave-origin-nightly .deb on GitHub." >&2
    echo "[brave/setup]        Either GitHub's API rate-limited this IP or Brave moved the release." >&2
    exit 1
fi
echo "[brave/setup] downloading $BRAVE_URL"
curl -fL --progress-bar -o /tmp/brave.deb "$BRAVE_URL"
apt-get install -y /tmp/brave.deb
rm -f /tmp/brave.deb

# --- stage noVNC web root (index.html is overwritten by start.sh each run) --
echo "[brave/setup] staging noVNC web root"
mkdir -p /opt/brave-ui
cp -r /usr/share/novnc/. /opt/brave-ui/

touch /opt/.brave-installed
echo "[brave/setup] done: $(brave-origin-nightly --version)"
