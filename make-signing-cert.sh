#!/bin/bash
# One-time: create a local self-signed code-signing certificate named "BreakTime Local".
#
# Why: macOS ties the Screen Recording grant to the app's code signature. Ad-hoc
# signatures change on every rebuild, so the grant resets each time. Signing with a
# stable certificate (even a self-signed one) keeps the grant across rebuilds.
#
# This touches your login keychain and trust settings, so run it yourself.
# macOS will show one or two password prompts (keychain import / trust).
set -euo pipefail
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
cd "$TMP"

openssl req -x509 -newkey rsa:2048 -keyout key.pem -out cert.pem -days 3650 -nodes \
    -subj "/CN=BreakTime Local" \
    -addext "extendedKeyUsage=codeSigning" -addext "keyUsage=digitalSignature"

# OpenSSL 3 defaults to AES/SHA-256 PKCS#12, which macOS `security import` can't read
# ("MAC verification failed"). Force the legacy algorithms it understands.
openssl pkcs12 -export -inkey key.pem -in cert.pem -out bt.p12 -passout pass:breaktime -name "BreakTime Local" \
    -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1

security import bt.p12 -k ~/Library/Keychains/login.keychain-db -P breaktime \
    -T /usr/bin/codesign -T /usr/bin/security

# Trust it for code signing (user trust domain — no sudo).
security add-trusted-cert -r trustRoot -p codeSign -k ~/Library/Keychains/login.keychain-db cert.pem

echo
security find-identity -v -p codesigning | grep "BreakTime Local" \
    && echo "OK — rerun ./build.sh; it will sign with this identity from now on." \
    || echo "Identity not visible yet; open Keychain Access, find 'BreakTime Local', set Trust → Code Signing: Always Trust."
