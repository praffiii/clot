#!/bin/sh
# Makes a free certificate called "clot" in your login keychain, for tools/bundle.sh to sign with. Run it once.
# macOS ties the Screen Recording permission to the signature. Without a certificate, every build asks again.
# No program may use the key without asking: whoever signs with it can pass for clot and record the screen. So choose
# Allow when a build asks, not Always Allow.
# The key never leaves this Mac. To undo it, delete "clot" in Keychain Access.
set -eu
keychain=${1:-$(security login-keychain | tr -d ' "')}
if security find-certificate -c clot "$keychain" >/dev/null 2>&1; then echo "The certificate is already there."; exit; fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/config" <<CONFIG
[req]
distinguished_name = name
x509_extensions = signing
prompt = no
[name]
CN = clot
[signing]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CONFIG
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$tmp/config" -keyout "$tmp/key" -out "$tmp/cert" 2>/dev/null
/usr/bin/openssl pkcs12 -export -name clot -inkey "$tmp/key" -in "$tmp/cert" -passout pass:clot -out "$tmp/clot.p12"
security import "$tmp/clot.p12" -k "$keychain" -P clot -T ""
