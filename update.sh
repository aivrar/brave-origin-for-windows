#!/bin/bash
# Upgrade brave-origin-nightly from the configured Brave nightly apt repo,
# with a GitHub-direct fallback if apt has nothing newer. Called from the
# control sidecar in response to POST /api/update. All output is captured
# to /root/.vnc/update.log by the sidecar.

set +e
export DEBIAN_FRONTEND=noninteractive

installed_before=$(brave-origin-nightly --version 2>/dev/null || echo unknown)
echo "[update] installed before: $installed_before"

echo "[update] apt-get update..."
apt-get update -qq 2>&1

candidate=$(apt-cache policy brave-origin-nightly 2>/dev/null | awk '/Candidate:/ {print $2}')
echo "[update] apt candidate: ${candidate:-none}"

echo "[update] apt-get install --only-upgrade brave-origin-nightly..."
apt-get install -y --only-upgrade brave-origin-nightly 2>&1
apt_rc=$?
echo "[update] apt-get exit: $apt_rc"

installed_after=$(brave-origin-nightly --version 2>/dev/null || echo unknown)
echo "[update] installed after: $installed_after"

# Only fall back to a direct GitHub download if apt itself errored — don't
# re-download 120 MB when apt's answer was simply "already the newest version".
if [ $apt_rc -ne 0 ]; then
    echo "[update] apt exited with code $apt_rc; trying GitHub fallback..."
    BRAVE_URL=$(curl -fsSL "https://api.github.com/repos/brave/brave-browser/releases?per_page=30" \
        | grep -oE 'https://[^"]+brave-origin-nightly_[0-9.]+_amd64\.deb' \
        | head -1)
    if [ -n "$BRAVE_URL" ]; then
        echo "[update] downloading $BRAVE_URL"
        if curl -fL --progress-bar -o /tmp/brave-upgrade.deb "$BRAVE_URL" 2>&1; then
            apt-get install -y /tmp/brave-upgrade.deb 2>&1
            apt_rc=$?
            rm -f /tmp/brave-upgrade.deb
            installed_after=$(brave-origin-nightly --version 2>/dev/null || echo unknown)
            echo "[update] installed after fallback: $installed_after"
        else
            echo "[update] download failed"
        fi
    else
        echo "[update] could not locate a .deb on GitHub"
    fi
fi

if [ "$installed_before" = "$installed_after" ]; then
    echo "[update] no newer version available"
    exit 0
fi

echo "[update] upgraded: $installed_before  ->  $installed_after"
echo "[update] NOTE: the running Brave is still the old version — shut down"
echo "[update]       the app and relaunch Brave.exe to pick up the new one."
exit 0
