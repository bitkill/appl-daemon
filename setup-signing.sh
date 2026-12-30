#!/bin/bash
# Creates a self-signed code-signing certificate named "appl-daemon Dev" in the
# login keychain, so make-app.sh can sign the app with the same identity on
# every build. macOS then keeps the app's Automation, Reminders, Calendar and
# Full Disk Access grants across rebuilds. Safe to run again: it does nothing
# if the certificate already exists.
set -euo pipefail

NAME="appl-daemon Dev"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning | grep -q "\"$NAME\""; then
    echo "Certificate \"$NAME\" already exists and is trusted for code signing."
    exit 0
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
PASS=$(openssl rand -hex 16)

echo "Creating a self-signed code-signing certificate..."
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$WORK/key.pem" -out "$WORK/cert.pem" -subj "/CN=$NAME" \
    -addext "basicConstraints=critical,CA:false" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=critical,codeSigning" 2>/dev/null

# macOS's keychain reads only older PKCS#12 ciphers, so choose them explicitly.
openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
    -out "$WORK/identity.p12" -name "$NAME" -passout "pass:$PASS" \
    -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1

echo "Importing into the login keychain..."
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign >/dev/null

echo "Trusting it for code signing (macOS will ask for your login password)..."
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$WORK/cert.pem"

if security find-identity -v -p codesigning | grep -q "\"$NAME\""; then
    echo "Done. Signing identity \"$NAME\" is ready."
else
    echo "The certificate was imported but is not listed as a valid signing identity." >&2
    echo "Open Keychain Access, find \"$NAME\", and set Trust > Code Signing to Always Trust." >&2
    exit 1
fi
