#!/usr/bin/env bash
# Install (or reinstall) the KMacVNC LaunchAgent for the current user.
set -euo pipefail
cd "$(dirname "$0")/.."

PLIST="$HOME/Library/LaunchAgents/com.hkai.kmacvnc.plist"
mkdir -p "$HOME/Library/LaunchAgents"
cp Resources/com.hkai.kmacvnc.plist "$PLIST"

# Unload a previous copy if present, then load.
launchctl bootout "gui/$(id -u)/com.hkai.kmacvnc" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
launchctl enable "gui/$(id -u)/com.hkai.kmacvnc"
echo "Loaded. Check status with: launchctl print gui/$(id -u)/com.hkai.kmacvnc"
echo "Logs: /tmp/kmacvnc.out.log  /tmp/kmacvnc.err.log"
