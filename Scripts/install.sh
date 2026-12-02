#!/usr/bin/env bash
# One command to build, install and start KMacVNC:
#   build/KMacVNC.app → /Applications → daemon + login-window agent + session agent, all running.
#
#   ./Scripts/install.sh               build, install, start
#   ./Scripts/install.sh --no-build    install the existing build/KMacVNC.app
#   ./Scripts/install.sh --uninstall   stop and remove the services (the app stays in /Applications)
#
# Asks for your sudo password (system services). Run as your normal user, not with sudo.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $EUID -ne 0 ]] || { echo "Run as your normal user (it calls sudo itself)."; exit 1; }

case "${1:-}" in
    --uninstall) exec ./Scripts/install-prelogin.sh --uninstall ;;
    --no-build) ;;
    "") ./Scripts/build-app.sh ;;
    *) echo "unknown option $1"; exit 1 ;;
esac

echo "==> installing /Applications/KMacVNC.app"
pkill -x -U "$(id -u)" KMacVNC 2>/dev/null || true   # the menu-bar app; the daemon is restarted below
/bin/rm -rf /Applications/KMacVNC.app
cp -R build/KMacVNC.app /Applications/
codesign --verify --deep --strict /Applications/KMacVNC.app

# Writes the password file and installs + (re)starts the daemon and both agents.
./Scripts/install-prelogin.sh

echo "==> checking"
sleep 3
ok=1
pgrep -f "KMacVNC.app/Contents/MacOS/KMacVNC --daemon" >/dev/null && echo "    daemon         running" || { echo "    daemon         NOT running — see /Library/Logs/KMacVNC-daemon.log"; ok=0; }
pgrep -x -U "$(id -u)" KMacVNC >/dev/null && echo "    session agent  running" || { echo "    session agent  NOT running — see ~/Library/Logs/KMacVNC.log"; ok=0; }
echo "    login-window agent starts by itself whenever the login screen is shown"
[[ $ok == 1 ]] && echo "Done." || exit 1
