#!/usr/bin/env bash
# Build KMacVNC.app from the SwiftPM target. Run on macOS 13+ with the Xcode command-line tools.
#
#   ./Scripts/build-app.sh [--debug] [--team TEAMID] [--sign "IDENTITY"]
#
# IMPORTANT ABOUT PERMISSIONS:
# macOS ties Screen Recording / Accessibility grants to the app's *code signature*. Ad-hoc
# signing (`codesign --sign -`) produces a NEW identity on every build, so macOS forgets the
# grant each time and re-prompts, and ScreenCaptureKit then delivers black frames. To make the
# grant stick across rebuilds, sign with a STABLE identity. This script picks a valid certificate
# for TEAM_ID (default CB455L56N7, HKAI Limited) automatically; --team / --sign override that.
# A self-signed identity from ./Scripts/create-signing-cert.sh can be used with --sign KMacVNC-Dev.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=release
SIGN_ID=""
SIGN_NAME=""
TEAM_ID=CB455L56N7   # HKAI Limited
while [[ $# -gt 0 ]]; do
    case "$1" in
        --debug) CONFIG=debug ;;
        --sign) SIGN_ID="$2"; shift ;;
        --team) TEAM_ID="$2"; shift ;;
        *) echo "unknown option $1"; exit 1 ;;
    esac
    shift
done

# Auto-detect a signing identity for $TEAM_ID if none was given. The team is read from each
# certificate's OU field (the ID in parentheses in the name is the *certificate* ID, not the team).
# Expired certificates are skipped. Preference: Developer ID Application (outside-App-Store
# distribution) > Apple Development > Apple Distribution.
# A renewed certificate keeps its predecessor's name, so look certificates up by SHA-1 (the hash
# find-identity prints), never by name — by name you may get the expired twin.
cert_pem()     { security find-certificate -a -Z -p -c "$2" 2>/dev/null | awk -v h="$1" '/^SHA-1 hash:/{m=($3==h)} m&&/BEGIN/,m&&/END/'; }
cert_team()    { cert_pem "$1" "$2" | openssl x509 -noout -subject 2>/dev/null | sed -n 's/.*OU *= *\([A-Z0-9]*\).*/\1/p'; }
cert_valid()   { cert_pem "$1" "$2" | openssl x509 -noout -checkend 0 >/dev/null 2>&1; }
if [[ -z "$SIGN_ID" ]]; then
    # "<SHA-1> <name>" per identity.
    IDENTITIES=$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/^ *[0-9]*) \([0-9A-F]*\) "\(.*\)"/\1 \2/p')
    for pattern in "Developer ID Application" "Apple Development" "Apple Distribution"; do
        while read -r hash name; do
            [[ "$name" == "$pattern"* ]] || continue
            [[ "$(cert_team "$hash" "$name")" == "$TEAM_ID" ]] || continue
            if ! cert_valid "$hash" "$name"; then echo "==> skipping expired certificate: $name"; continue; fi
            SIGN_ID="$hash"; SIGN_NAME="$name"; break 2
        done <<< "$IDENTITIES"
    done
    if [[ -z "$SIGN_ID" ]]; then
        echo "ERROR: no valid code-signing certificate for team $TEAM_ID in the keychain."
        echo "       Create one in Xcode › Settings › Accounts › Manage Certificates (Apple Development"
        echo "       or Developer ID Application), or pass --sign \"IDENTITY\" / --team TEAMID."
        exit 1
    fi
fi

echo "==> swift build ($CONFIG)"
swift build -c "$CONFIG" --product KMacVNC

BIN="$(swift build -c "$CONFIG" --product KMacVNC --show-bin-path)/KMacVNC"
APP="build/KMacVNC.app"
echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/KMacVNC"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[[ -f Resources/AppIcon.icns ]] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"

echo "==> signing with: ${SIGN_NAME:-$SIGN_ID}"
# Pin the designated requirement to bundle id + team (OU) instead of the default, which names the
# exact certificate (CN). TCC grants are keyed on this requirement, so they now survive switching
# between this team's certificates (Distribution → Development → Developer ID, renewals).
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist")
if [[ -n "$SIGN_NAME" ]]; then SIGN_TEAM=$(cert_team "$SIGN_ID" "$SIGN_NAME")
else SIGN_TEAM=$(security find-certificate -c "$SIGN_ID" -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null | sed -n 's/.*OU *= *\([A-Z0-9]*\).*/\1/p'); fi
REQ=""
if [[ -n "$SIGN_TEAM" ]]; then
    REQ="designated => identifier \"$BUNDLE_ID\" and anchor apple generic and certificate leaf[subject.OU] = \"$SIGN_TEAM\""
fi
codesign --force --deep --sign "$SIGN_ID" ${REQ:+-r="$REQ"} "$APP"

# Refuse to ship a signature made with an expired certificate (however it was chosen, --sign
# included): codesign accepts it, but TCC then never honours the Screen Recording grant — the app
# re-asks for permission on every launch and captures black frames.
CERTS=$(mktemp -d)
(cd "$CERTS" && codesign -d --extract-certificates "$OLDPWD/$APP" 2>/dev/null)
if ! openssl x509 -inform DER -in "$CERTS/codesign0" -noout -checkend 0 >/dev/null 2>&1; then
    echo "ERROR: $APP was signed with an EXPIRED certificate ($SIGN_ID)."
    echo "       Renew it in Xcode › Settings › Accounts › Manage Certificates, then rebuild."
    rm -rf "$CERTS"; exit 1
fi
rm -rf "$CERTS"
echo "    team: $(codesign -dv "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p')  bundle id: $(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist")"

echo "==> done: $APP"
echo "    Install:  cp -R \"$APP\" /Applications/"
echo "    Then grant Screen Recording + Accessibility to /Applications/KMacVNC.app and relaunch."
