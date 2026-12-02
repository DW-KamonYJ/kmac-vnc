#!/usr/bin/env bash
# Install KMacVNC as a system service, like RealVNC:
#   * com.hkai.kmacvnc.daemon   (LaunchDaemon, root) — owns the VNC port + viewer connections
#   * com.hkai.kmacvnc.prelogin (LaunchAgent, LoginWindow) — captures/injects at the login window
#   * com.hkai.kmacvnc.session  (LaunchAgent, Aqua) — opens the menu-bar app at login; it
#     captures/injects in your session
# Viewers connect to the daemon, so they stay connected across login/logout.
# Run as your normal user; it uses sudo for the system parts.
#
#   ./Scripts/install-prelogin.sh             install / update
#   ./Scripts/install-prelogin.sh --uninstall remove
#
# Prerequisites:
#   * KMacVNC.app installed at /Applications/KMacVNC.app (the path the agent runs).
#   * Screen Recording + Accessibility granted to that app. These grants live in the system-wide
#     TCC database and are tied to the app's code signature, so the same binary running as root
#     at the login window uses them too.
#   * A password set in KMacVNC ▸ Preferences (copied from your keychain into a root-only file).
#
# Note: with FileVault on, a cold boot stops at the FileVault unlock screen, before macOS (and its
# network services) are running. No VNC server can serve that screen; the pre-login agent covers
# the login window after logout, and boots that skip FileVault unlock (`sudo fdesetup authrestart`).
set -euo pipefail
cd "$(dirname "$0")/.."

LABEL=com.hkai.kmacvnc.prelogin
PLIST=/Library/LaunchAgents/$LABEL.plist
DLABEL=com.hkai.kmacvnc.daemon
DPLIST=/Library/LaunchDaemons/$DLABEL.plist
SLABEL=com.hkai.kmacvnc.session
SPLIST=/Library/LaunchAgents/$SLABEL.plist
SUPPORT="/Library/Application Support/KMacVNC"
APP=/Applications/KMacVNC.app

if [[ "${1:-}" == "--uninstall" ]]; then
    sudo launchctl bootout loginwindow/"$LABEL" 2>/dev/null || true
    sudo launchctl bootout system/"$DLABEL" 2>/dev/null || true
    launchctl bootout "gui/$(id -u)/$SLABEL" 2>/dev/null || true
    sudo rm -f "$PLIST" "$DPLIST" "$SPLIST"
    sudo rm -rf "$SUPPORT"
    echo "KMacVNC system service removed. Relaunch the menu-bar app to serve standalone again."
    exit 0
fi

[[ -x "$APP/Contents/MacOS/KMacVNC" ]] || { echo "ERROR: $APP not found. Build and copy it there first:"; echo "  ./Scripts/build-app.sh && cp -R build/KMacVNC.app /Applications/"; exit 1; }

# Settings/password under the current bundle id, falling back to the pre-rename one.
LEGACY=com.seaovers.kmacvnc
pref() { defaults read com.hkai.kmacvnc "$1" 2>/dev/null || defaults read "$LEGACY" "$1" 2>/dev/null || echo "$2"; }
PORT=$(pref port 5900)
EXTRA=""
[[ "$(pref viewOnly 0)" == "1" ]] && EXTRA+="        <string>--view-only</string>"$'\n'
[[ "$(pref localhostOnly 0)" == "1" ]] && EXTRA+="        <string>--localhost</string>"$'\n'

PW=$(security find-generic-password -s com.hkai.kmacvnc -a vnc-password -w 2>/dev/null \
     || security find-generic-password -s "$LEGACY" -a vnc-password -w 2>/dev/null || true)
if [[ -z "$PW" ]]; then
    read -r -s -p "VNC password for the login window (max 8 significant chars): " PW; echo
    [[ -n "$PW" ]] || { echo "ERROR: a password is required (the login window must not be served without auth)."; exit 1; }
fi

echo "==> writing root-only password file"
sudo mkdir -p "$SUPPORT"
sudo chmod 700 "$SUPPORT"
printf '%s\n' "$PW" | sudo tee "$SUPPORT/password" >/dev/null
sudo chmod 600 "$SUPPORT/password"
sudo chown -R root:wheel "$SUPPORT"

render() {   # render <template> <dest>
    local tmp; tmp=$(mktemp)
    python3 - "$PORT" "$EXTRA" "$1" "$tmp" <<'PY'
import sys
port, extra, src, dst = sys.argv[1:]
s = open(src).read().replace("__PORT__", port).replace("__EXTRA_ARGS__\n", extra).replace("__EXTRA_ARGS__", extra)
open(dst, "w").write(s)
PY
    plutil -lint "$tmp" >/dev/null
    sudo install -m 644 -o root -g wheel "$tmp" "$2"
    rm -f "$tmp"
}

# Remove services installed under the pre-rename labels.
for old in "system/$LEGACY.daemon:/Library/LaunchDaemons/$LEGACY.daemon.plist" \
           "loginwindow/$LEGACY.prelogin:/Library/LaunchAgents/$LEGACY.prelogin.plist"; do
    target=${old%%:*}; file=${old#*:}
    if [[ -f "$file" ]]; then
        echo "==> removing old service $target"
        sudo launchctl bootout "$target" 2>/dev/null || true
        sudo rm -f "$file"
    fi
done
sudo rm -f "/var/run/$LEGACY.sock"

echo "==> installing $DPLIST (port $PORT), $PLIST and $SPLIST"
render Resources/$DLABEL.plist "$DPLIST"
render Resources/$LABEL.plist "$PLIST"
render Resources/$SLABEL.plist "$SPLIST"

# The menu-bar app may be serving the port standalone right now: stop it, start the daemon, then
# relaunch the app through its session agent — it detects the daemon and becomes this session's agent.
launchctl bootout "gui/$(id -u)/$SLABEL" 2>/dev/null || true
pkill -x KMacVNC 2>/dev/null || true
sleep 1
sudo launchctl bootout system/"$DLABEL" 2>/dev/null || true
sudo launchctl bootstrap system "$DPLIST"
sleep 1
launchctl bootstrap "gui/$(id -u)" "$SPLIST" || open "$APP"

echo
echo "Installed. The daemon now owns port $PORT (log: /Library/Logs/KMacVNC-daemon.log)."
echo "Login-window agent log: /Library/Logs/KMacVNC-prelogin.log"
echo "The menu-bar app now opens by itself at login (launchd agent $SLABEL) and becomes the"
echo "agent for your session. Remove KMacVNC from Login Items if you added it there."
