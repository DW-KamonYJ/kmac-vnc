#!/usr/bin/env bash
# Create a STABLE self-signed code-signing identity "KMacVNC-Dev" in your login keychain, so
# macOS remembers the Screen Recording / Accessibility grant across rebuilds. Run once.
#
# If this script's openssl path doesn't produce a usable identity on your macOS, use the GUI
# instead (it's the Apple-documented way, ~5 clicks):
#   Keychain Access ▸ menu Keychain Access ▸ Certificate Assistant ▸ Create a Certificate…
#     Name: KMacVNC-Dev
#     Identity Type: Self-Signed Root
#     Certificate Type: Code Signing
#     (check "Let me override defaults" is NOT required) ▸ Create.
# Then run: ./Scripts/build-app.sh
set -euo pipefail
NAME="KMacVNC-Dev"

if security find-identity -p codesigning 2>/dev/null | grep -q "\"$NAME\""; then
    echo "Signing identity '$NAME' already exists. You're set — run ./Scripts/build-app.sh"
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cfg" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = $NAME
[v3]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
EOF

echo "==> generating self-signed code-signing certificate '$NAME'"
# Use macOS's bundled LibreSSL explicitly: a Homebrew OpenSSL 3 earlier in PATH writes .p12
# files with algorithms that `security import` rejects.
OPENSSL=/usr/bin/openssl
"$OPENSSL" req -x509 -newkey rsa:2048 -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
    -days 3650 -nodes -config "$TMP/cfg" >/dev/null \
    || { echo "ERROR: openssl req failed (see message above)"; exit 1; }
"$OPENSSL" pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
    -out "$TMP/id.p12" -passout pass:kmacvnc >/dev/null \
    || { echo "ERROR: openssl pkcs12 failed (see message above)"; exit 1; }

echo "==> importing into login keychain (may ask for your login password)"
security import "$TMP/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
    -P kmacvnc -T /usr/bin/codesign \
    || { echo "ERROR: security import failed — create it via Keychain Access instead (see top of this script)."; exit 1; }

echo
if security find-identity -p codesigning | grep -q "\"$NAME\""; then
    echo "OK — '$NAME' is ready. Now run:  ./Scripts/build-app.sh"
    echo "After building, grant Screen Recording to /Applications/KMacVNC.app and relaunch ONCE;"
    echo "the grant will then persist across future rebuilds."
else
    echo "The identity was imported but codesign may not list it yet. If ./Scripts/build-app.sh"
    echo "still reports 'no stable signing identity', create it via Keychain Access GUI instead"
    echo "(see the comment block at the top of this script)."
fi
